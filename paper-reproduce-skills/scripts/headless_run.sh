#!/usr/bin/env bash
# headless_run.sh — reimplement を人の操作なしで最後まで走らせる (bootstrap.sh --headless)。
#
# entrypoint.sh が CMD 先頭の "headless" を見てこのスクリプトに渡す。残りの引数
# (--model / --effort) はそのままエージェント CLI に渡す。
#
# やること:
#   1. ログインが生きているかを最初に確かめる (切れていれば needs_login で止まる)
#   2. HEADLESS_MODE=check-access か WAIT_ACCESS=1 なら、Phase 1 (解析) だけ先に走らせ、
#      申請が要るものの一覧 (reports/access.md) を出す。WAIT_ACCESS=1 なら、申請が
#      通るまで GPU を使わずに待ってから続きを走らせる
#   3. reimplement を -p モード (codex は exec) で走らせ、レポートができるまで続ける。
#      途中でターンが終わったら同じセッションを再開する (上限あり)。利用上限に
#      達したら解除時刻まで待って再開する。ログイン切れは検出して止まる
#
# 状態は /workspaces/.runs/<repo>/status.json に書く (ホストからは
# $WORKSPACE_DIR/.runs/<repo>/status.json、bootstrap.sh --status で一覧できる)。
#
# 終了コード: 0 完了 (check-access で止める項目なし) / 10 check-access で未承認あり /
#             20 ログインが必要 / 21 再開の上限 / 22 利用上限の待ちの上限 /
#             23 申請待ちの上限 / 2 使い方の誤り

set -uo pipefail

AGENT="${PAPER_REPRODUCER_AGENT:-claude}"
MODE="${HEADLESS_MODE:-run}"
WAIT_ACCESS="${WAIT_ACCESS:-0}"
MAX_RESUMES="${PAPER_REPRODUCER_MAX_RESUMES:-5}"
MAX_LIMIT_WAITS="${PAPER_REPRODUCER_MAX_LIMIT_WAITS:-12}"
LIMIT_WAIT_S="${PAPER_REPRODUCER_LIMIT_WAIT_S:-1800}"
ACCESS_POLL_S="${ACCESS_POLL_S:-300}"
ACCESS_WAIT_MAX_S="${ACCESS_WAIT_MAX_S:-259200}"
SKILLS_DIR="${PAPER_REPRODUCER_SKILLS_DIR:-/paper-reproduce-skills}"
REPO="$(basename "$PWD")"
RUN_DIR="${PAPER_REPRODUCER_RUN_DIR:-/workspaces/.runs/$REPO}"
AGENT_ARGS=("$@")

case "$AGENT" in
  claude) SKILL_COMMAND="/paper-reproduce:reimplement" ;;
  codex)  SKILL_COMMAND="\$paper-reproduce:reimplement" ;;
  *) echo "[headless] unsupported agent: $AGENT" >&2; exit 2 ;;
esac
case "$MODE" in
  run|check-access) ;;
  *) echo "[headless] unsupported HEADLESS_MODE: $MODE (expected: run | check-access)" >&2; exit 2 ;;
esac

mkdir -p "$RUN_DIR"
STATE_FILE="$RUN_DIR/status.json"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SESSION_ID=""
RUNS=0
# ログファイルの通し番号。同じ repo を起動し直しても (check-access の後の本番、
# ログインし直した後の再実行) 前回の agent-N.jsonl を上書きしないよう、続きから数える。
LOG_INDEX="$(find "$RUN_DIR" -maxdepth 1 -name 'agent-*.jsonl' 2>/dev/null \
  | sed -E 's/.*agent-([0-9]+)\.jsonl$/\1/' | sort -n | tail -1)"
LOG_INDEX="${LOG_INDEX:-0}"
RESUMES=0
LIMIT_WAITS=0
RUN_OUT=""
RUN_ERR=""
# reimplement は人に確認しない (NEVER STOP)。-p モードではターンを終えるとプロセスが
# 終わるので、待機でターンを終えないことをスキルに伝える (reimplement の「無人実行」節)。
export PAPER_REPRODUCER_HEADLESS=1

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
say() { printf '[headless %s] %s\n' "$(now)" "$*" | tee -a "$RUN_DIR/runner.log"; }

# status.json を書き換える。$1 = 状態、$2 = 人向けの一言、$3 = 任意の追加 JSON
write_state() {
  local state="$1" message="${2:-}" extra="${3:-}"
  [[ -n "$extra" ]] || extra="{}"
  local report_status=""
  if [[ -f reports/report.json ]]; then
    report_status="$(jq -r '.status // empty' reports/report.json 2>/dev/null || true)"
  fi
  jq -n \
    --arg repo "$REPO" --arg agent "$AGENT" --arg mode "$MODE" \
    --arg state "$state" --arg message "$message" \
    --arg started_at "$STARTED_AT" --arg updated_at "$(now)" \
    --arg session_id "$SESSION_ID" --arg report_status "$report_status" \
    --arg run_dir "$RUN_DIR" --arg workdir "$PWD" \
    --argjson runs "$RUNS" --argjson resumes "$RESUMES" --argjson limit_waits "$LIMIT_WAITS" \
    --argjson extra "$extra" \
    '{repo: $repo, agent: $agent, mode: $mode, state: $state, message: $message,
      started_at: $started_at, updated_at: $updated_at,
      session_id: (if $session_id == "" then null else $session_id end),
      report_status: (if $report_status == "" then null else $report_status end),
      runs: $runs, resumes: $resumes, limit_waits: $limit_waits,
      workdir: $workdir, run_dir: $run_dir} + $extra' \
    > "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
}

report_done() {
  [[ -f reports/report.json && -f reports/report.html ]] || return 1
  jq -e '(.status // "") | length > 0' reports/report.json >/dev/null 2>&1 || return 1
  ! grep -q '{{[A-Z]' reports/report.html
}

phase1_done() {
  [[ -f reports/analysis.json ]] && jq empty reports/analysis.json >/dev/null 2>&1
}

# 直前の実行がエラーで終わっていれば、その文面を取り出す。正常に終わったターンの
# 文面は見ない (Hugging Face の 401 を論じた報告をログイン切れと取り違えないため)。
last_error_text() {
  case "$AGENT" in
    claude)
      jq -r 'select(.type == "result" and .is_error == true)
             | (.result // "") + " " + ((.errors // []) | tostring)
               + " api_error_status=" + ((.api_error_status // "") | tostring)' "$RUN_OUT" 2>/dev/null | tail -1 ;;
    codex)
      jq -r 'select(.type == "error" or .type == "turn.failed")
             | (.message // .error.message // (.error | tostring) // "")' "$RUN_OUT" 2>/dev/null | tail -3 ;;
  esac
  tail -c 2000 "$RUN_ERR" 2>/dev/null || true
}

AUTH_PATTERN='api_error_status=401|run /login|please log ?in|not logged in|login expired|oauth token (has )?expired|authentication_error|invalid api key|invalid x-api-key|401 unauthorized|refresh token (is )?(invalid|expired)|token_expired'
LIMIT_PATTERN='usage limit|hit your limit|limit reached|rate_limit_error|quota exceeded|too many requests'

auth_failed() { last_error_text | grep -Eiq "$AUTH_PATTERN"; }

# 利用上限に当たっていれば、解除までの秒数を出して 0 を返す
limit_wait_seconds() {
  local resets="" status=""
  if [[ "$AGENT" == "claude" && -f "$RUN_OUT" ]]; then
    status="$(jq -r 'select(.type == "rate_limit_event") | .rate_limit_info.status // empty' "$RUN_OUT" 2>/dev/null | tail -1)"
    resets="$(jq -r 'select(.type == "rate_limit_event") | .rate_limit_info.resetsAt // empty' "$RUN_OUT" 2>/dev/null | tail -1)"
  fi
  if [[ -n "$status" && "$status" != "allowed" && "$status" != "allowed_warning" ]] \
     || last_error_text | grep -Eiq "$LIMIT_PATTERN"; then
    local wait="$LIMIT_WAIT_S"
    if [[ "$resets" =~ ^[0-9]+$ ]]; then
      wait=$(( resets - $(date +%s) + 60 ))
      (( wait < 60 )) && wait=60
      (( wait > 21600 )) && wait=21600
    fi
    echo "$wait"
    return 0
  fi
  return 1
}

capture_session_id() {
  local sid=""
  case "$AGENT" in
    claude) sid="$(jq -r 'select(.session_id != null) | .session_id' "$RUN_OUT" 2>/dev/null | head -1)" ;;
    codex)  sid="$(jq -r '.thread_id // .session_id // .payload.id // empty' "$RUN_OUT" 2>/dev/null | head -1)" ;;
  esac
  [[ -n "$sid" ]] && SESSION_ID="$sid"
}

# エージェントを 1 回走らせる。$1 = プロンプト、残り = 追加の環境変数 (KEY=VALUE)
run_agent() {
  local prompt="$1"; shift
  RUNS=$((RUNS + 1))
  LOG_INDEX=$((LOG_INDEX + 1))
  RUN_OUT="$RUN_DIR/agent-$LOG_INDEX.jsonl"
  RUN_ERR="$RUN_DIR/agent-$LOG_INDEX.err"
  local cmd=()
  case "$AGENT" in
    claude)
      cmd=(claude -p "$prompt" --dangerously-skip-permissions --plugin-dir "$SKILLS_DIR"
           --output-format stream-json --verbose ${AGENT_ARGS[@]+"${AGENT_ARGS[@]}"})
      if [[ -n "$SESSION_ID" ]]; then cmd+=(--resume "$SESSION_ID")
      elif (( RUNS > 1 )); then cmd+=(--continue)
      fi
      ;;
    codex)
      local common=(--dangerously-bypass-approvals-and-sandbox -c 'cli_auth_credentials_store="file"'
                    --skip-git-repo-check --json ${AGENT_ARGS[@]+"${AGENT_ARGS[@]}"})
      if [[ -n "$SESSION_ID" ]]; then cmd=(codex exec resume "${common[@]}" "$SESSION_ID" "$prompt")
      elif (( RUNS > 1 )); then cmd=(codex exec resume "${common[@]}" --last "$prompt")
      else cmd=(codex exec "${common[@]}" "$prompt")
      fi
      ;;
  esac
  say "run #$RUNS: ${cmd[0]} ${cmd[1]} (session ${SESSION_ID:-new}); output: $RUN_OUT"
  env "$@" "${cmd[@]}" > "$RUN_OUT" 2> "$RUN_ERR" < /dev/null
  local rc=$?
  capture_session_id
  say "run #$RUNS exited with code $rc"
  return 0
}

# 目標 ($1 = report | phase1) に届くまで走らせ、途中で終わったら再開する
drive() {
  local goal="$1" prompt="$2"; shift 2
  local env_extra=("$@")
  while true; do
    write_state running "agent run #$((RUNS + 1)) toward $goal"
    run_agent "$prompt" ${env_extra[@]+"${env_extra[@]}"}
    case "$goal" in
      report) report_done && return 0 ;;
      phase1) phase1_done && return 0 ;;
    esac
    if auth_failed; then
      write_state needs_login "the agent CLI is not logged in; log in on the host, then rerun the same command (finished work is kept)"
      say "login required — see $RUN_ERR"
      exit 20
    fi
    local wait
    if wait="$(limit_wait_seconds)"; then
      LIMIT_WAITS=$((LIMIT_WAITS + 1))
      if (( LIMIT_WAITS > MAX_LIMIT_WAITS )); then
        write_state failed "usage limit did not clear after $MAX_LIMIT_WAITS waits"
        exit 22
      fi
      local until_ts
      until_ts="$(date -u -d "@$(( $(date +%s) + wait ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "+${wait}s")"
      write_state waiting_usage_limit "usage limit reached; resuming at $until_ts" "{\"resume_at\": \"$until_ts\"}"
      say "usage limit reached; sleeping ${wait}s"
      sleep "$wait"
    else
      RESUMES=$((RESUMES + 1))
      if (( RESUMES > MAX_RESUMES )); then
        write_state failed "the agent stopped $MAX_RESUMES times before reaching $goal; see $RUN_DIR"
        exit 21
      fi
      write_state resuming "the agent stopped before $goal; resuming ($RESUMES/$MAX_RESUMES)"
    fi
    prompt="$(continue_prompt "$goal")"
  done
}

continue_prompt() {
  case "$1" in
    phase1)
      printf '%s' "Continue the $SKILL_COMMAND run in this repository from where it stopped. REIMPLEMENT_STOP_AFTER=phase1 applies: finish Phase 0 and Phase 1 (reports/analysis.json validated, then scripts/check_access.sh run), then stop." ;;
    *)
      printf '%s' "Continue the $SKILL_COMMAND run in this repository from where it stopped. It is not finished: reports/report.json and a finalized reports/report.html do not exist yet. Read reports/attempts.tsv, git log and any saved PID files to see what is done. Do not redo finished phases and do not start a second copy of a job that is still running. Keep going until Phase 4 is complete." ;;
  esac
}

check_access() {
  bash "$SKILLS_DIR/scripts/check_access.sh" --quiet
}

preflight_auth() {
  write_state preflight "checking that the agent CLI is logged in"
  local out rc
  case "$AGENT" in
    claude)
      out="$(claude -p "Reply with OK." --output-format json ${AGENT_ARGS[@]+"${AGENT_ARGS[@]}"} < /dev/null 2>&1)"; rc=$? ;;
    codex)
      out="$(codex login status 2>&1)"; rc=$? ;;
  esac
  if (( rc != 0 )) && grep -Eiq "$AUTH_PATTERN|not logged|logged out" <<<"$out"; then
    printf '%s\n' "$out" > "$RUN_DIR/preflight.err"
    write_state needs_login "the agent CLI is not logged in; log in on the host, then rerun the same command"
    say "login required: $(head -c 300 <<<"$out")"
    exit 20
  fi
  if (( rc != 0 )); then
    printf '%s\n' "$out" > "$RUN_DIR/preflight.err"
    say "WARN: preflight exited $rc (not an auth error); continuing — see $RUN_DIR/preflight.err"
  fi
}

say "repo=$REPO agent=$AGENT mode=$MODE wait_access=$WAIT_ACCESS run_dir=$RUN_DIR"
preflight_auth

FIRST_PROMPT="$SKILL_COMMAND"

if [[ "$MODE" == "check-access" || "$WAIT_ACCESS" == "1" ]]; then
  if ! phase1_done; then
    drive phase1 "$SKILL_COMMAND" REIMPLEMENT_STOP_AFTER=phase1
  fi
  check_access; rc=$?
  cat reports/access.md 2>/dev/null | tee -a "$RUN_DIR/runner.log"
  if [[ "$MODE" == "check-access" ]]; then
    blocking="$(jq -c '.blocking // []' reports/access.json 2>/dev/null || echo '[]')"
    write_state access_checked "access list written to reports/access.md" "{\"blocking\": $blocking}"
    exit "$rc"
  fi
  waited=0
  while (( rc == 10 )); do
    if (( waited >= ACCESS_WAIT_MAX_S )); then
      write_state failed "access requests were not granted within ${ACCESS_WAIT_MAX_S}s; see reports/access.md"
      exit 23
    fi
    blocking="$(jq -c '.blocking // []' reports/access.json 2>/dev/null || echo '[]')"
    write_state waiting_access "waiting for access requests to be granted (see reports/access.md); checking every ${ACCESS_POLL_S}s" "{\"blocking\": $blocking}"
    sleep "$ACCESS_POLL_S"
    waited=$((waited + ACCESS_POLL_S))
    check_access; rc=$?
  done
  say "access requirements satisfied; continuing"
  if [[ -n "$SESSION_ID" ]]; then
    FIRST_PROMPT="Access requests are now granted (reports/access.md). REIMPLEMENT_STOP_AFTER no longer applies: continue the $SKILL_COMMAND run from Phase 2 through Phase 4, reusing reports/analysis.json."
  fi
fi

if report_done; then
  write_state "done" "report already exists; nothing to do (use --fresh to start over)" "{\"report\": \"$PWD/reports/report.html\"}"
  say "report already exists"
  exit 0
fi

drive report "$FIRST_PROMPT"
write_state "done" "reproduction finished" "{\"report\": \"$PWD/reports/report.html\"}"
say "done: status=$(jq -r '.status' reports/report.json) report=$PWD/reports/report.html"
exit 0

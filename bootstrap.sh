#!/usr/bin/env bash
# bootstrap.sh — paper-reproducer の起動スクリプト
#
# 1 個の GitHub URL を渡すと単一モード
# 2 個以上または --repos <file> を渡すと並列バッチモード
#
# 使い方:
#   # 単一モード (1 URL)
#   ./bootstrap.sh <github-url>
#
#   # 並列バッチモード (複数 URL)
#   ./bootstrap.sh <url1> <url2> <url3>
#
#   # 並列バッチモード (ファイルから URL を読み込み)
#   ./bootstrap.sh --repos repos.txt

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOCKERFILE_DIR="$SCRIPT_DIR/paper-reproduce-skills"
WORKSPACE_DIR="${WORKSPACE_DIR:-$HOME/paper-reproduce-workspaces}"
PIXI_CACHE_VOLUME="${PIXI_CACHE_VOLUME:-paper-reproduce-pixi-cache}"
# ライセンス登録が必須で自動 DL できない手動資産 (SMPL/SMAL 系等) の「正本」置き場。
# 既定はプロジェクト内で完結する <repo>/manual-assets (.gitignore 済み: ライセンス
# ファイルを git/イメージに入れないため)。これを正本として常にここで管理する。
# 実際にコンテナへマウントするのはこの正本を複製した非暗号 staging (後段参照);
# 正本が非暗号なら複製は不要でそのままマウントする (registry/ASSETS.md 参照)。
MANUAL_ASSETS_DIR="${MANUAL_ASSETS_DIR:-$SCRIPT_DIR/manual-assets}"
# staging の置き場所。$WORKSPACE_DIR 配下は禁止: /workspaces として rw マウント
# されるため :ro 資産が rw でも見えてしまい、"manual-assets" という名前の repo
# clone とも衝突する。
MANUAL_ASSETS_STAGING="${MANUAL_ASSETS_STAGING:-$HOME/.cache/paper-reproduce/manual-assets}"

REBUILD=0
FRESH=0
REPOS_FILE=""
URLS=()
LIST_ASSETS=0
SERVE_MODE=0
# 無人実行 (--headless): 確認画面を介さず reimplement を最後まで走らせ、状態を
# $WORKSPACE_DIR/.runs/<repo>/status.json に書く (scripts/headless_run.sh)。
HEADLESS=0
HEADLESS_MODE=run
WAIT_ACCESS=0
STATUS_MODE=0
EXEC_REPO=""
EXEC_CMD=()
# 手持ちのデータの置き場。指定すると /samples に読み取り専用でマウントし、
# reimplement Phase 3 Step 3d がそこから入力を選んで学習済みモデルを試す。
SAMPLES_DIR="${PAPER_REPRODUCER_SAMPLES:-}"
REPORT_LANG="${REPORT_LANG:-ja}"
# 再現レベル: inference (既定) = 推論再現まで / full = 学習 + claim 定量評価まで。
# claim の抽出・表示はどちらでも行うが、時間のかかる training / eval は full のみ。
REPRODUCE_LEVEL="${REPRODUCE_LEVEL:-inference}"
# コンテナ内 Claude Code のモデル/effort。host の ~/.claude/settings.json の model
# (現在 fable-5) を継承させず、再現ジョブは Opus に固定する。opus[1m] は 1M context
# の最新 Opus エイリアス (現在 Claude Opus 4.8 に解決)。entrypoint.sh が "$@" 経由で
# claude に転送するため、既存 image のまま (再ビルドなしで) 効く。
REPRODUCE_MODEL="${REPRODUCE_MODEL:-opus[1m]}"
REPRODUCE_EFFORT="${REPRODUCE_EFFORT:-xhigh}"
AGENT="${PAPER_REPRODUCER_AGENT:-claude}"
# WebUI / レポート配信のホスト側ポート希望値 (コンテナ内は 7860 / 8000 固定)。
# 使用中なら空きポートへ自動インクリメント。ホスト側 bind は BIND_ADDR
# (既定 127.0.0.1 = ローカル/SSH トンネル経由のみ。LAN 公開は BIND_ADDR=0.0.0.0)。
WEBUI_PORT="${WEBUI_PORT:-7860}"
REPORT_PORT="${REPORT_PORT:-8000}"
BIND_ADDR="${BIND_ADDR:-127.0.0.1}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] <github-url>...
       $(basename "$0") [options] --repos <file>

Run /reimplement on one or more repositories.
  1 URL   interactive
  2+ URLs parallel batch (GPUs round-robin)

Options:
  --agent <name>     Agent CLI: claude (default) | codex
  --repos <file>     Read URLs from file
  --rebuild          Force Docker image rebuild
  --fresh            Re-clone over existing clones
  --full             Full verification: training + quantitative claim eval
                     (default is inference-level reproduction only)
  --lang <code>      Report output language: ja (default) | en
  --serve            Serve an already-reproduced repo (report + inference WebUI)
                     without Claude Code. Takes one URL or repo name under
                     WORKSPACE_DIR. Ports: report 8000, WebUI 7860 (host side,
                     auto-incremented when busy)
  --list-assets      Show manual-asset registry status (license-gated models) and exit
  --headless         Run unattended in a detached container: no prompts, resumes
                     the session when a turn ends early, waits out usage limits,
                     stops with state needs_login when the CLI is logged out.
                     Progress: --status, or WORKSPACE_DIR/.runs/<repo>/status.json
  --check-access     Analyze the repo (Phase 1 only) and list the weights/data that
                     need a human request or registration (reports/access.md)
  --wait-access      Like --headless, but first check access and wait until
                     gated Hugging Face repos are granted before using the GPU
  --samples <dir>    Your own input data, mounted read-only at /samples. After
                     the paper-default run, the trained model is run on matching
                     samples (qualitative check). Default: PAPER_REPRODUCER_SAMPLES
  --status [repo]    Show unattended runs (all, or one repo) and exit
  --exec <repo> -- <cmd...>
                     Run a command in the reproduced repo with the same image
                     and mounts (e.g. tools/infer_one.py on new inputs)
  -h, --help         Show this help

Environment:
  PAPER_REPRODUCER_AGENT  Same as --agent; overridden by --agent
  CODEX_HOME        Host Codex config/auth dir (default: ~/.codex)
  IMAGE_NAME        Docker image name (default: paper-reproduce-<agent>)
  WORKSPACE_DIR         Host clone dir (default: ~/paper-reproduce-workspaces)
  MANUAL_ASSETS_DIR     License-gated asset dir (default: ./manual-assets, gitignored)
  MANUAL_ASSETS_STAGING Non-FUSE staging copy for Docker mount
                        (default: ~/.cache/paper-reproduce/manual-assets)
  REPORT_LANG           Same as --lang (default: ja); overridden by --lang
  REPRODUCE_LEVEL       inference (default) | full; --full sets full
  REPRODUCE_MODEL       Claude model inside the container (default: opus[1m],
                        currently resolves to Claude Opus 4.8)
  REPRODUCE_EFFORT      Reasoning effort: low|medium|high|xhigh|max (default: xhigh)
  PAPER_REPRODUCER_SAMPLES  Same as --samples
  PAPER_REPRODUCER_MAX_RESUMES  Headless: resumes after an early stop (default: 5)
  PAPER_REPRODUCER_MAX_LIMIT_WAITS  Headless: usage-limit waits (default: 12)
  ACCESS_POLL_S / ACCESS_WAIT_MAX_S  --wait-access: poll interval / max wait in
                        seconds (default: 300 / 259200 = 3 days)
  WEBUI_PORT            Host port for the inference WebUI (default: 7860)
  REPORT_PORT           Host port for the report server (default: 8000)
  BIND_ADDR             Host bind address for published ports (default: 127.0.0.1;
                        use 0.0.0.0 to expose on the LAN)

Examples:
  ./bootstrap.sh https://github.com/user/repo.git
  ./bootstrap.sh --agent codex https://github.com/user/repo.git
  ./bootstrap.sh url1.git url2.git url3.git
  ./bootstrap.sh --repos repos.txt
  ./bootstrap.sh --serve some-paper        # serve report + WebUI, no Claude Code
  ./bootstrap.sh --check-access https://github.com/user/repo.git
  ./bootstrap.sh --wait-access --samples ~/samples https://github.com/user/repo.git
  ./bootstrap.sh --status
  ./bootstrap.sh --exec repo -- pixi run python tools/infer_one.py --input /samples/a.jpg
EOF
}

log() { printf '[bootstrap] %s\n' "$*" >&2; }
die() { printf '[bootstrap] error: %s\n' "$*" >&2; exit 1; }

# --- 引数のパース ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent)
      [[ $# -ge 2 ]] || die "--agent requires an argument (claude|codex)"
      AGENT="$2"; shift 2 ;;
    --agent=*)
      AGENT="${1#*=}"; shift ;;
    --rebuild) REBUILD=1; shift ;;
    --fresh)   FRESH=1; shift ;;
    --full)    REPRODUCE_LEVEL=full; shift ;;
    --repos)
      [[ $# -ge 2 ]] || die "--repos requires a file argument"
      REPOS_FILE="$2"; shift 2 ;;
    --repos=*)
      REPOS_FILE="${1#*=}"; shift ;;
    --lang)
      [[ $# -ge 2 ]] || die "--lang requires an argument (ja|en)"
      REPORT_LANG="$2"; shift 2 ;;
    --lang=*)
      REPORT_LANG="${1#*=}"; shift ;;
    --serve) SERVE_MODE=1; shift ;;
    --list-assets) LIST_ASSETS=1; shift ;;
    --headless) HEADLESS=1; shift ;;
    --check-access) HEADLESS=1; HEADLESS_MODE=check-access; shift ;;
    --wait-access)  HEADLESS=1; WAIT_ACCESS=1; shift ;;
    --samples)
      [[ $# -ge 2 ]] || die "--samples requires a directory"
      SAMPLES_DIR="$2"; shift 2 ;;
    --samples=*)
      SAMPLES_DIR="${1#*=}"; shift ;;
    --status) STATUS_MODE=1; shift ;;
    --exec)
      [[ $# -ge 2 ]] || die "--exec requires a repo name"
      EXEC_REPO="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) die "unknown option: $1 (see --help)" ;;
    *) URLS+=("$1"); shift ;;
  esac
done
if [[ -n "$EXEC_REPO" ]]; then
  EXEC_CMD=("$@")
  [[ ${#EXEC_CMD[@]} -gt 0 ]] || die "--exec needs a command after --  (e.g. --exec repo -- pixi run python tools/infer_one.py ...)"
  [[ ${#URLS[@]} -eq 0 ]] || die "--exec takes a repo name, not URLs"
else
  while [[ $# -gt 0 ]]; do
    URLS+=("$1"); shift
  done
fi
if [[ "$HEADLESS" == "1" && "$SERVE_MODE" == "1" ]]; then
  die "--serve cannot be combined with --headless / --check-access / --wait-access"
fi
if [[ "$HEADLESS_MODE" == "check-access" && "$WAIT_ACCESS" == "1" ]]; then
  die "use either --check-access (list and stop) or --wait-access (list, wait, then run)"
fi

case "$AGENT" in
  claude) AGENT_NAME="Claude Code"; SKILL_COMMAND='/reimplement' ;;
  codex)  AGENT_NAME="Codex"; SKILL_COMMAND="\$paper-reproduce:reimplement" ;;
  *) die "unsupported --agent '$AGENT' (expected: claude | codex)" ;;
esac

IMAGE_NAME="${IMAGE_NAME:-paper-reproduce-$AGENT}"

if [[ -n "$REPOS_FILE" ]]; then
  [[ -f "$REPOS_FILE" ]] || die "repos file not found: $REPOS_FILE"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    URLS+=("$line")
  done < "$REPOS_FILE"
fi

MANUAL_ASSETS_SCRIPT="$DOCKERFILE_DIR/scripts/provision_manual_assets.py"
MANUAL_ASSETS_MANIFEST="$DOCKERFILE_DIR/registry/manifest.json"

# --list-assets: レジストリ状態を表示して終了 (URL 不要)
if [[ "$LIST_ASSETS" == "1" ]]; then
  command -v python3 >/dev/null 2>&1 || die "python3 not found on PATH (required for --list-assets)"
  python3 "$MANUAL_ASSETS_SCRIPT" inventory \
    --root "$MANUAL_ASSETS_DIR" --manifest "$MANUAL_ASSETS_MANIFEST" \
    --lang "${REPORT_LANG:-ja}" --list
  exit 0
fi

# --status: 無人実行の状態を一覧して終了 (URL 不要。repo 名を渡すとその repo だけ)
if [[ "$STATUS_MODE" == "1" ]]; then
  command -v python3 >/dev/null 2>&1 || die "python3 not found on PATH (required for --status)"
  RUNNING_CONTAINERS="$(docker ps --format '{{.Names}}' 2>/dev/null || true)"
  python3 - "$WORKSPACE_DIR/.runs" "$RUNNING_CONTAINERS" ${URLS[@]+"${URLS[@]}"} <<'PY'
import json, pathlib, sys
runs, running, wanted = pathlib.Path(sys.argv[1]), set(sys.argv[2].split()), sys.argv[3:]
wanted = {pathlib.Path(w.rstrip("/")).name.removesuffix(".git") for w in wanted}
files = sorted(runs.glob("*/status.json")) if runs.is_dir() else []
rows = []
for f in files:
    if wanted and f.parent.name not in wanted:
        continue
    try:
        st = json.loads(f.read_text())
    except (OSError, json.JSONDecodeError):
        continue
    state = st.get("state", "?")
    live = {"preflight", "running", "resuming", "waiting_usage_limit", "waiting_access"}
    name = "paper-reproduce-" + st.get("repo", f.parent.name)
    if state in live and not any(n == name or n.startswith(name) for n in running):
        state += " (container gone)"
    rows.append((st.get("repo", f.parent.name), state, st.get("report_status") or "-",
                 st.get("updated_at", "-"), st.get("message", "")))
if not rows:
    print(f"no unattended runs under {runs}")
    sys.exit(0)
for repo, state, report, updated, message in rows:
    print(f"{repo}\t{state}\treport={report}\t{updated}\n    {message}")
    access = runs.parent / repo / "reports" / "access.md"
    if state.startswith(("access_checked", "waiting_access")) and access.is_file():
        print("    " + access.read_text().replace("\n", "\n    ").rstrip())
PY
  exit 0
fi

if [[ ${#URLS[@]} -eq 0 && -z "$EXEC_REPO" ]]; then
  usage >&2
  exit 2
fi

case "$REPORT_LANG" in
  ja|en) ;;
  *) die "unsupported --lang '$REPORT_LANG' (expected: ja | en)" ;;
esac
log "report language: $REPORT_LANG"

case "$REPRODUCE_LEVEL" in
  inference|full) ;;
  *) die "unsupported REPRODUCE_LEVEL '$REPRODUCE_LEVEL' (expected: inference | full)" ;;
esac
log "reproduce level: $REPRODUCE_LEVEL"

if [[ "$AGENT" == "claude" ]]; then
  case "$REPRODUCE_EFFORT" in
    low|medium|high|xhigh|max) ;;
    *) die "unsupported REPRODUCE_EFFORT '$REPRODUCE_EFFORT' (expected: low | medium | high | xhigh | max)" ;;
  esac
  log "claude model: $REPRODUCE_MODEL (effort: $REPRODUCE_EFFORT)"
fi

# --- 事前チェック（共通）---
command -v git     >/dev/null 2>&1 || die "git not found on PATH"
command -v docker  >/dev/null 2>&1 || die "docker not found on PATH"
command -v python3 >/dev/null 2>&1 || die "python3 not found on PATH (required for batch summary)"
[[ -f "$DOCKERFILE_DIR/Dockerfile" ]] || die "Dockerfile not found at $DOCKERFILE_DIR"

# --- Docker イメージのビルド（共通）---
# host UID/GID を build-arg で渡す。bind-mount した ~/.claude(.json) を
# コンテナ内の claude user が読めるようにするため。
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"
IMAGE_UID_LABEL=""
IMAGE_AGENT_LABEL=""
IMAGE_SKILLS_LABEL=""
# スキル・scripts・entrypoint はイメージに COPY されるので、編集しても再ビルド
# するまでコンテナには届かない。中身のチェックサムをラベルに持たせ、変わったら
# 自動で再ビルドする (--rebuild を忘れて古いスキルで走るのを防ぐ)。
SKILLS_HASH="$(cd "$DOCKERFILE_DIR" && find . -type f ! -path './tests/*' ! -name '*.pyc' ! -name '.DS_Store' \
  | LC_ALL=C sort | while IFS= read -r f; do cksum "$f"; done | cksum | awk '{print $1}')"
if docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
  IMAGE_UID_LABEL="$(docker image inspect "$IMAGE_NAME" \
    --format '{{ index .Config.Labels "host.uid" }}{{":"}}{{ index .Config.Labels "host.gid" }}' 2>/dev/null || true)"
  IMAGE_AGENT_LABEL="$(docker image inspect "$IMAGE_NAME" \
    --format '{{ index .Config.Labels "paper-reproducer.agent" }}' 2>/dev/null || true)"
  IMAGE_SKILLS_LABEL="$(docker image inspect "$IMAGE_NAME" \
    --format '{{ index .Config.Labels "paper-reproducer.skills-hash" }}' 2>/dev/null || true)"
fi
NEED_BUILD=0
if [[ "$REBUILD" == "1" ]]; then NEED_BUILD=1
elif ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then NEED_BUILD=1
elif [[ "$IMAGE_UID_LABEL" != "${HOST_UID}:${HOST_GID}" ]]; then
  log "image was built with UID/GID '$IMAGE_UID_LABEL', host is '${HOST_UID}:${HOST_GID}' — rebuilding"
  NEED_BUILD=1
elif [[ "$IMAGE_AGENT_LABEL" != "$AGENT" ]]; then
  log "image agent '$IMAGE_AGENT_LABEL' does not match '$AGENT' — rebuilding"
  NEED_BUILD=1
elif [[ "$IMAGE_SKILLS_LABEL" != "$SKILLS_HASH" ]]; then
  log "skills/scripts changed since the image was built — rebuilding"
  NEED_BUILD=1
fi
if [[ "$NEED_BUILD" == "1" ]]; then
  log "building image: $IMAGE_NAME (UID=$HOST_UID GID=$HOST_GID)"
  # CLAUDE_CODE_BUILD で install.sh layer の cache を破棄し最新の Claude Code を
  # 取り直す (opus[1m] を扱える ≥2.1.144 を確実に入れるため。Dockerfile 参照)。
  # 自動ビルドは日単位 (日次で十分な鮮度)、明示的な --rebuild は秒単位で必ず破棄
  # (日単位だと同日 2 回目の --rebuild が cache hit して更新されない)。
  if [[ "$REBUILD" == "1" ]]; then
    CLAUDE_CODE_BUILD="$(date +%Y%m%d%H%M%S)"
  else
    CLAUDE_CODE_BUILD="$(date +%Y%m%d)"
  fi
  docker build \
    --build-arg "AGENT=$AGENT" \
    --build-arg "USER_UID=${HOST_UID}" \
    --build-arg "USER_GID=${HOST_GID}" \
    --build-arg "CLAUDE_CODE_BUILD=$CLAUDE_CODE_BUILD" \
    --label "host.uid=${HOST_UID}" \
    --label "host.gid=${HOST_GID}" \
    --label "paper-reproducer.skills-hash=${SKILLS_HASH}" \
    -t "$IMAGE_NAME" "$DOCKERFILE_DIR"
else
  log "image $IMAGE_NAME already present (use --rebuild to force)"
fi

# --- GPU 検出 + 枚数カウント ---
# 単一モードは GPU_FLAGS=(--gpus all) のまま使う。
# 並列バッチは外部プロセス未使用の GPU だけを選び、--gpus "device=N" + flock で
# 1 GPU 1 コンテナの排他を保証する (silent な CUDA OOM → CPU fallback を防ぐ)。
GPU_FLAGS=()
NUM_GPUS=0
FREE_GPUS=()
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
  GPU_FLAGS=(--gpus all)
  # nvidia-smi -L の行数が GPU 枚数
  NUM_GPUS=$(nvidia-smi -L 2>/dev/null | grep -c '^GPU ' || true)
  [[ -z "$NUM_GPUS" ]] && NUM_GPUS=0
  # 500MB 未満を「空き」と判定（CUDA context init で 100-300MB 取られるのは正常範囲）
  for ((i=0; i<NUM_GPUS; i++)); do
    used=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits -i "$i" 2>/dev/null | tr -d ' ')
    if [[ -n "$used" && "$used" -lt 500 ]]; then
      FREE_GPUS+=("$i")
    fi
  done
  log "GPU detected (total=$NUM_GPUS, free=${#FREE_GPUS[@]}: ${FREE_GPUS[*]:-none})"
  if (( NUM_GPUS > 0 && ${#FREE_GPUS[@]} == 0 )); then
    log "WARNING: all $NUM_GPUS GPU(s) busy externally; batch mode will run CPU-only"
  fi
else
  log "no GPU detected; running CPU-only"
fi

# 並列バッチ用 GPU ロック ディレクトリ
LOCK_DIR="${LOCK_DIR:-/tmp/paper-reproduce-locks}"
mkdir -p "$LOCK_DIR"

# 選んだ CLI の設定・認証だけを渡す。ディレクトリを RW で mount することで
# OAuth refresh の atomic rename と次回起動時の再利用を可能にする。
AGENT_MOUNTS=()
AGENT_ENV=(-e "PAPER_REPRODUCER_AGENT=$AGENT")
case "$AGENT" in
  claude)
    AGENT_CONFIG_DIR="$HOME/.claude"
    mkdir -p "$AGENT_CONFIG_DIR"
    AGENT_MOUNTS=(-v "$AGENT_CONFIG_DIR:/home/claude/.claude")
    if [[ -f "$HOME/.claude.json" ]]; then
      AGENT_MOUNTS+=(-v "$HOME/.claude.json:/home/claude/.claude.json")
    fi
    if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
      AGENT_ENV+=(-e ANTHROPIC_API_KEY)
    fi
    ;;
  codex)
    AGENT_CONFIG_DIR="${CODEX_HOME:-$HOME/.codex}"
    mkdir -p "$AGENT_CONFIG_DIR"
    AGENT_CONFIG_DIR="$(cd "$AGENT_CONFIG_DIR" && pwd)"
    AGENT_MOUNTS=(-v "$AGENT_CONFIG_DIR:/home/claude/.codex")
    AGENT_ENV+=(-e CODEX_HOME=/home/claude/.codex)
    if [[ ! -f "$AGENT_CONFIG_DIR/auth.json" ]]; then
      log 'Codex auth.json not found; sign in using Device Code in the container, or run on the host: codex -c cli_auth_credentials_store=\"file\" login'
    fi
    ;;
esac

# --- 手法が使う言語モデルの API キー ---
# 論文の手法が LLM / VLM を API で呼ぶとき、Claude API で試すためのキー。エージェント自身の
# 認証 (ANTHROPIC_API_KEY) とは別の名前で渡し、エージェントの課金を API に切り替えない。
# ~/.config/paper-reproducer/anthropic-api-key (権限 600) か環境変数 METHOD_ANTHROPIC_API_KEY から読む。
METHOD_KEY_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/paper-reproducer/anthropic-api-key"
if [[ -z "${METHOD_ANTHROPIC_API_KEY:-}" && -r "$METHOD_KEY_FILE" ]]; then
  METHOD_ANTHROPIC_API_KEY="$(tr -d '[:space:]' < "$METHOD_KEY_FILE")"
fi
if [[ -n "${METHOD_ANTHROPIC_API_KEY:-}" ]]; then
  export METHOD_ANTHROPIC_API_KEY
  AGENT_ENV+=(-e METHOD_ANTHROPIC_API_KEY)
  log "Claude API key for methods found — propagating to container as METHOD_ANTHROPIC_API_KEY"
fi

# --- ポート公開 (レポート 8000 / WebUI 7860、コンテナ内固定) ---
# ホスト側ポートは希望値から空きへ自動インクリメント (並行 bootstrap で docker run
# を落とさないため)。バッチ生成時はまだ誰も bind していないので、生成済み割当も
# ASSIGNED_PORTS で重複チェックする。pick_free_port は PICKED_PORT に結果を返す
# (subshell だと ASSIGNED_PORTS の更新が失われるため command substitution にしない)。
ASSIGNED_PORTS=()
port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
port_assigned() {
  local q
  for q in "${ASSIGNED_PORTS[@]:-}"; do [[ "$q" == "$1" ]] && return 0; done
  return 1
}
pick_free_port() {
  local p="$1"
  local _i
  for _i in $(seq 0 49); do
    if ! port_in_use "$p" && ! port_assigned "$p"; then
      ASSIGNED_PORTS+=("$p")
      PICKED_PORT="$p"
      return 0
    fi
    p=$((p + 1))
  done
  die "no free port found starting at $1"
}
tunnel_hint() {  # $1 = webui host port, $2 = report host port
  log "remote host? tunnel with: ssh -L $1:localhost:$1 -L $2:localhost:$2 $(hostname -s)"
}

# --- gh 認証トークンの伝播 ---
# コンテナには ~/.config/gh をマウントしないので、host で認証済みの gh から
# トークンを取り出して GH_TOKEN env で渡す。これが無いと experiment-loop /
# Phase 4 の Issue・PR 検索 (scripts/search_github_issues.sh) が gh 未認証扱いで
# スキップされる ("gh/jq が無く...スキップ" の片割れ; gh/jq 本体は Dockerfile で導入済)。
# 値はコマンドラインに出さず env 名のみ渡す (ANTHROPIC_API_KEY と同じ流儀)。
# host に gh が無い / 未認証なら何も渡さず、従来どおり graceful skip にフォールバックする。
GH_TOKEN_FLAGS=()
if command -v gh >/dev/null 2>&1; then
  GH_AUTH_TOKEN="$(gh auth token 2>/dev/null || true)"
  if [[ -n "$GH_AUTH_TOKEN" ]]; then
    export GH_TOKEN="$GH_AUTH_TOKEN"
    GH_TOKEN_FLAGS=(-e GH_TOKEN)
    log "gh auth token detected — propagating to container as GH_TOKEN"
  else
    log "gh present but not authenticated — container Issue search will skip (run: gh auth login)"
  fi
fi

# --- HuggingFace 認証 / キャッシュの伝播 ---
# 一部の gated モデル (facebook 製等) は申請済みアカウントのトークンが無いと
# DL できない。host の HF 認証とモデルキャッシュをコンテナに引き継ぐ:
#   (1) host の HF cache dir を mount → token ファイル + hub/xet キャッシュを共有。
#       gated モデルの host 既 DL 分を再利用でき、再 DL を避けられる。
#       コンテナの claude user は host UID に揃えてあるので読み書きできる。
#   (2) env / token ファイルから HF_TOKEN を解決し env でも渡す
#       (token をファイル化せず env だけで持つケースの保険; 値はコマンドライン
#        に出さず env 名のみ渡す = GH_TOKEN と同じ流儀)。
# host に HF 認証もキャッシュも無ければ何も渡さず、従来どおり public DL のみで進む。
HF_HOME_DIR="${HF_HOME:-$HOME/.cache/huggingface}"
HF_CACHE_MOUNT=()
if [[ -d "$HF_HOME_DIR" ]]; then
  HF_CACHE_MOUNT=(-v "$HF_HOME_DIR:/home/claude/.cache/huggingface")
  log "mounting HuggingFace cache: $HF_HOME_DIR (token + model cache shared)"
fi
HF_TOKEN_FLAGS=()
HF_AUTH_TOKEN="${HF_TOKEN:-${HUGGING_FACE_HUB_TOKEN:-}}"
if [[ -z "$HF_AUTH_TOKEN" ]]; then
  for _hf_tok_file in "$HF_HOME_DIR/token" "$HOME/.huggingface/token"; do
    if [[ -f "$_hf_tok_file" ]]; then
      HF_AUTH_TOKEN="$(tr -d '[:space:]' < "$_hf_tok_file")"
      [[ -n "$HF_AUTH_TOKEN" ]] && break
    fi
  done
fi
if [[ -n "$HF_AUTH_TOKEN" ]]; then
  export HF_TOKEN="$HF_AUTH_TOKEN"
  HF_TOKEN_FLAGS=(-e HF_TOKEN)
  log "HuggingFace token detected — propagating to container as HF_TOKEN"
elif [[ ${#HF_CACHE_MOUNT[@]} -eq 0 ]]; then
  log "no HuggingFace auth/cache on host — gated models may be unavailable (run: huggingface-cli login)"
fi

# --- 手動 provisioning 資産レジストリのマウント + 初回案内 ---
# SMPL/SMAL 系のようにライセンス登録が必須で自動 DL できない資産は、ユーザーが
# 一度だけ手作業で正本 ($MANUAL_ASSETS_DIR) に置けば、コンテナ内の /reimplement が
# repo の期待パスへ自動配置する。ここでは (1) 正本を非暗号 staging へ複製して
# read-only マウントし、(2) 未作成/欠落があれば取得 URL 付きの案内を出す
# (graceful、未配置でも続行)。bootstrap 時点では対象 repo 未解析なので案内は
# repo 非依存の一般ヒント; repo 固有の必須判定はコンテナ内 Phase 3 が行う。
#
# なぜ複製してマウントするか: Docker daemon は root で動くが、user_id=<uid> かつ
# allow_other 無しの FUSE (gocryptfs 等) は root が辿れず、そこを bind-mount すると
# "mkdir <mountpoint>: file exists" で起動失敗する。repo が ~/Documents (gocryptfs)
# 配下だと正本 $SCRIPT_DIR/manual-assets が必ずこれに当たる。そこで正本が FUSE 上の
# ときだけ $MANUAL_ASSETS_STAGING へ rsync 複製し、その複製をマウントする。
#
# 複製は background で行い docker run をブロックしない (資産更新直後は数十 GB の
# 転送になり得るため)。同期完了は staging 直下の .sync-complete マーカーで通知し、
# コンテナ内の manual-asset-provisioner が Phase 3 Step 1.0 (起動から数十分後) で
# マーカーを待つ。マーカーは起動時に必ず消し、flock 排他の同期ジョブだけが再作成
# する (並行 bootstrap の rsync --delete 競合と stale マーカーの両方を防ぐ)。
MANUAL_ASSETS_MOUNT=()
MANUAL_ASSETS_ENV=()
MANUAL_ASSETS_MOUNT_SRC="$MANUAL_ASSETS_DIR"
if [[ -d "$MANUAL_ASSETS_DIR" ]]; then
  _assets_fstype=""
  if command -v findmnt >/dev/null 2>&1; then
    _assets_fstype="$(findmnt -no FSTYPE --target "$MANUAL_ASSETS_DIR" 2>/dev/null || true)"
  else
    log "WARNING: findmnt not found — FUSE 判定不可のため正本を直接マウントする (gocryptfs 上なら docker run が失敗する)"
  fi
  if [[ "$_assets_fstype" == fuse* ]]; then
    command -v rsync >/dev/null 2>&1 || die "rsync not found; required to stage manual-assets off $_assets_fstype"
    command -v flock >/dev/null 2>&1 || die "flock not found (util-linux); required to stage manual-assets"
    MANUAL_ASSETS_MOUNT_SRC="$MANUAL_ASSETS_STAGING"
    mkdir -p "$MANUAL_ASSETS_MOUNT_SRC"
    _sync_marker="$MANUAL_ASSETS_MOUNT_SRC/.sync-complete"
    _sync_lock="$LOCK_DIR/manual-assets-staging.lock"
    rm -f "$_sync_marker"
    log "manual-assets 正本が $_assets_fstype 上 (Docker が bind-mount 不可) → $MANUAL_ASSETS_MOUNT_SRC へ background 同期 (完了 = .sync-complete)"
    (
      flock -x 9
      # 変更なし (dry-run 空) なら転送せず即マーカー。--partial で中断済み転送を再開可能に。
      if [[ -n "$(rsync -a --delete --dry-run --out-format='%n' "$MANUAL_ASSETS_DIR/" "$MANUAL_ASSETS_MOUNT_SRC/" | head -1)" ]]; then
        rsync -a --delete --partial "$MANUAL_ASSETS_DIR/" "$MANUAL_ASSETS_MOUNT_SRC/"
      fi
      date -u +%Y-%m-%dT%H:%M:%SZ > "$_sync_marker"
    ) 9>"$_sync_lock" >"$MANUAL_ASSETS_MOUNT_SRC/.sync.log" 2>&1 &
    disown
    MANUAL_ASSETS_ENV=(-e "MANUAL_ASSETS_READY_MARKER=/manual-assets/.sync-complete")
    # 旧 staging (v0.1.6 以前は $WORKSPACE_DIR/manual-assets) が残っていたら案内
    if [[ -d "$WORKSPACE_DIR/manual-assets" ]]; then
      log "NOTE: 旧 staging $WORKSPACE_DIR/manual-assets が残っています (現在は未使用)。容量回収: rm -rf '$WORKSPACE_DIR/manual-assets'"
    fi
  fi
  MANUAL_ASSETS_MOUNT=(-v "$MANUAL_ASSETS_MOUNT_SRC:/manual-assets:ro")
fi
if [[ -f "$MANUAL_ASSETS_SCRIPT" ]]; then
  # 完備なら 1 行、未作成/一部欠落なら取得 URL 付きの構造化ブロックを出す。
  # 案内は正本 ($MANUAL_ASSETS_DIR) を基準に出す (ユーザーが資産を置く場所)。
  python3 "$MANUAL_ASSETS_SCRIPT" inventory \
    --root "$MANUAL_ASSETS_DIR" --manifest "$MANUAL_ASSETS_MANIFEST" \
    --lang "$REPORT_LANG" 2>/dev/null \
    | while IFS= read -r _line; do log "$_line"; done || true
fi

# --- 手持ちのデータ (/samples, 読み取り専用) ---
# reimplement Phase 3 Step 3d が、論文既定の実行の後にここから入力を選んで試す。
# gocryptfs など FUSE 上のディレクトリは Docker (root) から bind-mount できないので、
# 起動前に分かりやすく止める。
SAMPLES_MOUNT=()
if [[ -n "$SAMPLES_DIR" ]]; then
  [[ -d "$SAMPLES_DIR" ]] || die "samples directory not found: $SAMPLES_DIR"
  SAMPLES_DIR="$(cd "$SAMPLES_DIR" && pwd)"
  if command -v findmnt >/dev/null 2>&1; then
    _samples_fstype="$(findmnt -no FSTYPE --target "$SAMPLES_DIR" 2>/dev/null || true)"
    if [[ "$_samples_fstype" == fuse* ]]; then
      die "samples directory is on $_samples_fstype, which Docker cannot mount; copy it to a non-encrypted path (e.g. under $WORKSPACE_DIR/..)"
    fi
  fi
  SAMPLES_MOUNT=(-v "$SAMPLES_DIR:/samples:ro" -e "SAMPLES_DIR=/samples")
  log "mounting samples: $SAMPLES_DIR → /samples (read-only)"
fi

# --- 無人実行の設定 (scripts/headless_run.sh が読む) ---
HEADLESS_ENV=()
if [[ "$HEADLESS" == "1" ]]; then
  HEADLESS_ENV=(-e "HEADLESS_MODE=$HEADLESS_MODE" -e "WAIT_ACCESS=$WAIT_ACCESS")
  for _var in PAPER_REPRODUCER_MAX_RESUMES PAPER_REPRODUCER_MAX_LIMIT_WAITS \
              PAPER_REPRODUCER_LIMIT_WAIT_S ACCESS_POLL_S ACCESS_WAIT_MAX_S; do
    if [[ -n "${!_var:-}" ]]; then HEADLESS_ENV+=(-e "$_var"); fi
  done
fi
container_name() {  # Docker のコンテナ名に使える文字だけにする
  printf 'paper-reproduce-%s' "$1" | LC_ALL=C tr -c 'a-zA-Z0-9_.-' '-'
}

# --- コンテナ内 claude への CLI 引数 (single / batch 共通) ---
# image 名の後ろに置くと docker の CMD になり、entrypoint.sh の "$@" が claude に
# 転送する。CLI 引数は mount された settings.json の model 設定より優先される。
AGENT_ARGS=()
if [[ "$AGENT" == "claude" ]]; then
  AGENT_ARGS=(--model "$REPRODUCE_MODEL" --effort "$REPRODUCE_EFFORT")
fi

# --- TERM/COLORTERM 伝播 ---
# 未設定だと Docker が TERM=dumb を渡し、Claude Code の Ink TUI が描画されない。
TERM_ENV=(-e "TERM=${TERM:-xterm-256color}")
if [[ -n "${COLORTERM:-}" ]]; then
  TERM_ENV+=(-e "COLORTERM=${COLORTERM}")
fi

# --- 選択した CLI の設定ディレクトリ配下の symlink 解決用マウント ---
# dotter 等で settings.json / config.toml / skills が外部 dir への
# symlink になっている場合、マウントしただけだとコンテナ内で切れている。
# 同一パスに read-only でマウントすれば symlink がそのまま辿れる。
SYMLINK_MOUNTS=()
if [[ -d "$AGENT_CONFIG_DIR" ]]; then
  _seen=()
  while IFS= read -r -d '' link; do
    target="$(readlink -f "$link" 2>/dev/null || true)"
    [[ -z "$target" ]] && continue
    [[ "$AGENT" != "claude" || "$target" != "$HOME/.claude.json" ]] || continue
    while [[ "$target" != "/" && "$target" != "$HOME" ]]; do
      parent="$(dirname "$target")"
      [[ "$parent" == "$HOME" || "$parent" == "/" ]] && break
      target="$parent"
    done
    [[ -e "$target" ]] || continue
    _duplicate=0
    for _mounted in ${_seen[@]+"${_seen[@]}"}; do
      [[ "$_mounted" != "$target" ]] || _duplicate=1
    done
    [[ "$_duplicate" == "0" ]] || continue
    _seen+=("$target")
    SYMLINK_MOUNTS+=(-v "$target:$target:ro")
  done < <(find "$AGENT_CONFIG_DIR" -maxdepth 4 -type l -print0 2>/dev/null)
fi

# --- ヘルパー: 1 repo の clone（ホスト側）---
clone_one() {
  local url="$1"
  local name dir
  name="$(basename "${url%/}" .git)"
  [[ -n "$name" ]] || die "could not derive repo name from URL: $url"
  dir="$WORKSPACE_DIR/$name"

  if [[ "$FRESH" == "1" && -e "$dir" ]]; then
    log "[$name] --fresh: removing existing clone"
    rm -rf "$dir"
  fi

  if [[ -d "$dir/.git" ]]; then
    log "[$name] already cloned (pass --fresh to re-clone)"
  else
    mkdir -p "$WORKSPACE_DIR"
    log "[$name] cloning $url"
    # --recurse-submodules は意図的に指定しない。/reimplement Phase 2 の
    # divide-and-conquer 戦略で submodule を 1 つずつ追加するため。
    git clone "$url" "$dir"
  fi

  printf '%s\n' "$name"
}

# Bash 3.2 + nounset treats an empty array as unset; optional arrays below use the + guard.
# ==========================================================================
if [[ "$SERVE_MODE" == "1" ]]; then
  # ---------- serve モード ----------
  # 再現済み repo のレポート + 生成済み推論 WebUI を Claude Code 抜きで配信する。
  # コンテナは scripts/serve.sh を main process としてフォアグラウンド実行
  # (Ctrl+C で停止。常設するなら tmux / nohup で包む)。
  [[ ${#URLS[@]} -eq 1 ]] || die "--serve takes exactly one repository (URL or repo name under $WORKSPACE_DIR)"
  if [[ -d "$WORKSPACE_DIR/${URLS[0]}" ]]; then
    REPO_NAME="${URLS[0]}"
  else
    REPO_NAME="$(clone_one "${URLS[0]}")"
  fi
  [[ -d "$WORKSPACE_DIR/$REPO_NAME/reports" ]] \
    || die "no reports/ in $WORKSPACE_DIR/$REPO_NAME — reproduce it first (./bootstrap.sh <url> then /reimplement)"

  pick_free_port "$WEBUI_PORT";  WEBUI_HOST_PORT="$PICKED_PORT"
  pick_free_port "$REPORT_PORT"; REPORT_HOST_PORT="$PICKED_PORT"
  log "serving $REPO_NAME (bind: $BIND_ADDR)"
  log "report: http://localhost:${REPORT_HOST_PORT}/report.html"
  log "webui:  http://localhost:${WEBUI_HOST_PORT}/ (only if reports/webui/ was generated)"
  tunnel_hint "$WEBUI_HOST_PORT" "$REPORT_HOST_PORT"

  TTY_FLAGS=(-i)
  [[ -t 0 ]] && TTY_FLAGS=(-it)
  exec docker run --rm "${TTY_FLAGS[@]}" \
    -v "$WORKSPACE_DIR:/workspaces" \
    -p "${BIND_ADDR}:${WEBUI_HOST_PORT}:7860" \
    -p "${BIND_ADDR}:${REPORT_HOST_PORT}:8000" \
    -e "WEBUI_HOST_PORT=${WEBUI_HOST_PORT}" \
    -e "REPORT_HOST_PORT=${REPORT_HOST_PORT}" \
    ${HF_TOKEN_FLAGS[@]+"${HF_TOKEN_FLAGS[@]}"} \
    ${HF_CACHE_MOUNT[@]+"${HF_CACHE_MOUNT[@]}"} \
    -v "$PIXI_CACHE_VOLUME:/home/claude/.cache/rattler" \
    -w "/workspaces/$REPO_NAME" \
    --shm-size=8g \
    ${GPU_FLAGS[@]+"${GPU_FLAGS[@]}"} \
    "$IMAGE_NAME" \
    serve
fi

if [[ -n "$EXEC_REPO" ]]; then
  # ---------- exec モード ----------
  # 再現済み repo で任意のコマンドを、再現と同じイメージ・マウント (HF キャッシュ、
  # pixi キャッシュ、手動資産、/samples、GPU) で流す。エージェントは起動しない。
  REPO_NAME="$(basename "${EXEC_REPO%/}" .git)"
  [[ -d "$WORKSPACE_DIR/$REPO_NAME" ]] || die "no such repo under $WORKSPACE_DIR: $REPO_NAME"
  TTY_FLAGS=(-i)
  [[ -t 0 && -t 1 ]] && TTY_FLAGS=(-it)
  exec docker run --rm "${TTY_FLAGS[@]}" --init \
    -v "$WORKSPACE_DIR:/workspaces" \
    "${TERM_ENV[@]}" \
    ${HF_TOKEN_FLAGS[@]+"${HF_TOKEN_FLAGS[@]}"} \
    ${HF_CACHE_MOUNT[@]+"${HF_CACHE_MOUNT[@]}"} \
    ${MANUAL_ASSETS_MOUNT[@]+"${MANUAL_ASSETS_MOUNT[@]}"} \
    ${SAMPLES_MOUNT[@]+"${SAMPLES_MOUNT[@]}"} \
    -v "$PIXI_CACHE_VOLUME:/home/claude/.cache/rattler" \
    -w "/workspaces/$REPO_NAME" \
    --shm-size=8g \
    ${GPU_FLAGS[@]+"${GPU_FLAGS[@]}"} \
    "$IMAGE_NAME" \
    exec "${EXEC_CMD[@]}"
fi

if [[ ${#URLS[@]} -eq 1 ]]; then
  # ---------- 単一モード ----------
  REPO_NAME="$(clone_one "${URLS[0]}")"

  pick_free_port "$WEBUI_PORT";  WEBUI_HOST_PORT="$PICKED_PORT"
  pick_free_port "$REPORT_PORT"; REPORT_HOST_PORT="$PICKED_PORT"

  # --init: コンテナの PID 1 (claude) は孤児プロセスを回収しないため、終了した学習が
  # ゾンビとして残り、kill -0 による待機が永遠に終わらなくなる。tini に回収させる。
  RUN_ARGS=(--rm --init
    -v "$WORKSPACE_DIR:/workspaces"
    "${AGENT_MOUNTS[@]}"
    "${AGENT_ENV[@]}"
    ${SYMLINK_MOUNTS[@]+"${SYMLINK_MOUNTS[@]}"}
    "${TERM_ENV[@]}"
    ${GH_TOKEN_FLAGS[@]+"${GH_TOKEN_FLAGS[@]}"}
    ${HF_TOKEN_FLAGS[@]+"${HF_TOKEN_FLAGS[@]}"}
    ${HF_CACHE_MOUNT[@]+"${HF_CACHE_MOUNT[@]}"}
    ${MANUAL_ASSETS_MOUNT[@]+"${MANUAL_ASSETS_MOUNT[@]}"}
    ${MANUAL_ASSETS_ENV[@]+"${MANUAL_ASSETS_ENV[@]}"}
    ${SAMPLES_MOUNT[@]+"${SAMPLES_MOUNT[@]}"}
    ${HEADLESS_ENV[@]+"${HEADLESS_ENV[@]}"}
    -e "REPORT_LANG=$REPORT_LANG"
    -e "REPRODUCE_LEVEL=$REPRODUCE_LEVEL"
    -p "${BIND_ADDR}:${WEBUI_HOST_PORT}:7860"
    -p "${BIND_ADDR}:${REPORT_HOST_PORT}:8000"
    -e "WEBUI_HOST_PORT=${WEBUI_HOST_PORT}"
    -e "REPORT_HOST_PORT=${REPORT_HOST_PORT}"
    -v "$PIXI_CACHE_VOLUME:/home/claude/.cache/rattler"
    -w "/workspaces/$REPO_NAME"
    --shm-size=8g
    ${GPU_FLAGS[@]+"${GPU_FLAGS[@]}"})

  if [[ "$HEADLESS" == "1" ]]; then
    # 無人実行: detach して起動し、すぐ戻る。状態は status.json と --status で見る。
    CONTAINER="$(container_name "$REPO_NAME")"
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
      die "$CONTAINER is already running (see: ./bootstrap.sh --status $REPO_NAME)"
    fi
    RUN_DIR_HOST="$WORKSPACE_DIR/.runs/$REPO_NAME"
    docker run -d --name "$CONTAINER" "${RUN_ARGS[@]}" \
      "$IMAGE_NAME" headless ${AGENT_ARGS[@]+"${AGENT_ARGS[@]}"} >/dev/null \
      || die "docker run failed"
    log "started $CONTAINER (mode: $HEADLESS_MODE, wait-access: $WAIT_ACCESS)"
    log "status:  ./bootstrap.sh --status $REPO_NAME   ($RUN_DIR_HOST/status.json)"
    log "logs:    docker logs -f $CONTAINER   (agent output: $RUN_DIR_HOST/agent-*.jsonl)"
    log "stop:    docker stop $CONTAINER"
    if [[ "$HEADLESS_MODE" == "check-access" && -t 1 ]]; then
      # 申請の一覧は待って見たいことが多いので、端末なら終わるまで追う (Ctrl+C で追うのをやめるだけ)
      log "following until the access list is ready (Ctrl+C stops following, not the run)"
      docker logs -f "$CONTAINER" 2>&1 || true
    fi
    exit 0
  fi

  log "starting interactive container at /workspaces/$REPO_NAME"
  log "inside $AGENT_NAME, run: $SKILL_COMMAND"
  log "after /reimplement: report http://localhost:${REPORT_HOST_PORT}/report.html | webui http://localhost:${WEBUI_HOST_PORT}/"
  tunnel_hint "$WEBUI_HOST_PORT" "$REPORT_HOST_PORT"

  exec docker run -it "${RUN_ARGS[@]}" \
    "$IMAGE_NAME" \
    ${AGENT_ARGS[@]+"${AGENT_ARGS[@]}"}
fi

# ---------- 並列バッチモード (tmux) ----------
command -v tmux  >/dev/null 2>&1 || die "tmux not found on PATH (required for batch mode)"
command -v flock >/dev/null 2>&1 || die "flock not found on PATH (util-linux; required for batch GPU lock)"

SESSION_NAME="paper-reproduce-$(date +%H%M%S)"

# 全 repo を clone
REPO_NAMES=()
for url in "${URLS[@]}"; do
  name="$(clone_one "$url")"
  REPO_NAMES+=("$name")
done

# repo ごとのホスト側ポートを親シェルで事前割当 (write_batch_script は
# command substitution = subshell で走り ASSIGNED_PORTS を更新できないため)
WEBUI_HOST_PORTS=()
REPORT_HOST_PORTS=()
for i in $(seq 0 $(( ${#REPO_NAMES[@]} - 1 ))); do
  pick_free_port "$WEBUI_PORT";  WEBUI_HOST_PORTS+=("$PICKED_PORT")
  pick_free_port "$REPORT_PORT"; REPORT_HOST_PORTS+=("$PICKED_PORT")
  log "[${REPO_NAMES[i]}] report http://localhost:${REPORT_HOST_PORTS[i]}/report.html | webui http://localhost:${WEBUI_HOST_PORTS[i]}/"
done

# tmux に渡すコマンドを echo で 1 本の文字列に潰すと配列の quoting が失われ、
# スペース / グロブ / $ を含むパスで -v 引数が壊れる。repo ごとに %q で quoting を
# 保存したラッパースクリプトを生成し、tmux にはそのパスだけを渡す。
# スクリプトは mktemp -d 配下 (session 終了後は /tmp 掃除に任せる)。
BATCH_CMD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/paper-reproduce-batch.XXXXXX")"

write_batch_script() {
  local idx="$1"
  local name="${REPO_NAMES[idx]}"
  local script="$BATCH_CMD_DIR/run-$idx-$name.sh"

  # 並列バッチは --gpus "device=N" で 1 GPU だけをコンテナに公開し、
  # flock でそのスロットを 1 ジョブに排他。重複起動時は flock が後続を直列化する。
  # FREE_GPUS が空 (CPU-only or 全 GPU 占有中) のときは GPU 関連フラグを付けない。
  local gpu_args=()
  local prefix=()
  if (( ${#FREE_GPUS[@]} > 0 )); then
    local gpu_idx="${FREE_GPUS[$(( idx % ${#FREE_GPUS[@]} ))]}"
    gpu_args=(--gpus "device=$gpu_idx")
    prefix=(flock -x "$LOCK_DIR/gpu-$gpu_idx.lock")
  fi

  # ホスト側ポートは親シェルが事前割当した配列を参照する (この関数は
  # command substitution = subshell で走るため、ここで pick_free_port を
  # 呼ぶと ASSIGNED_PORTS の更新が失われ全 repo が同一ポートになる)
  local webui_host_port="${WEBUI_HOST_PORTS[idx]}"
  local report_host_port="${REPORT_HOST_PORTS[idx]}"

  # 無人実行では端末を割り当てず、コンテナ名を付け、CMD 先頭に headless を渡す。
  # docker run は前景で走らせたままにする (flock が GPU スロットを握り続けるため)。
  local mode_args=(-it)
  local agent_cmd=()
  if [[ "$HEADLESS" == "1" ]]; then
    mode_args=(--name "$(container_name "$name")")
    agent_cmd=(headless)
  fi

  local cmd=(${prefix[@]+"${prefix[@]}"} docker run --rm "${mode_args[@]}" --init
    -p "${BIND_ADDR}:${webui_host_port}:7860"
    -p "${BIND_ADDR}:${report_host_port}:8000"
    -e "WEBUI_HOST_PORT=${webui_host_port}"
    -e "REPORT_HOST_PORT=${report_host_port}"
    -v "$WORKSPACE_DIR:/workspaces"
    "${AGENT_MOUNTS[@]}"
    "${AGENT_ENV[@]}"
    ${SYMLINK_MOUNTS[@]+"${SYMLINK_MOUNTS[@]}"}
    "${TERM_ENV[@]}"
    ${GH_TOKEN_FLAGS[@]+"${GH_TOKEN_FLAGS[@]}"}
    ${HF_TOKEN_FLAGS[@]+"${HF_TOKEN_FLAGS[@]}"}
    ${HF_CACHE_MOUNT[@]+"${HF_CACHE_MOUNT[@]}"}
    ${MANUAL_ASSETS_MOUNT[@]+"${MANUAL_ASSETS_MOUNT[@]}"}
    ${MANUAL_ASSETS_ENV[@]+"${MANUAL_ASSETS_ENV[@]}"}
    ${SAMPLES_MOUNT[@]+"${SAMPLES_MOUNT[@]}"}
    ${HEADLESS_ENV[@]+"${HEADLESS_ENV[@]}"}
    -e "REPORT_LANG=$REPORT_LANG"
    -e "REPRODUCE_LEVEL=$REPRODUCE_LEVEL"
    -v "$PIXI_CACHE_VOLUME:/home/claude/.cache/rattler"
    -w "/workspaces/$name"
    --shm-size=8g
    ${gpu_args[@]+"${gpu_args[@]}"}
    "$IMAGE_NAME"
    ${agent_cmd[@]+"${agent_cmd[@]}"}
    ${AGENT_ARGS[@]+"${AGENT_ARGS[@]}"})

  {
    printf '#!/usr/bin/env bash\nexec'
    printf ' %q' "${cmd[@]}"
    printf '\n'
  } > "$script"
  chmod +x "$script"
  printf '%s\n' "$script"
}

# 最初の repo で tmux セッションを作成
log "creating tmux session: $SESSION_NAME"
tmux new-session -d -s "$SESSION_NAME" -n "${REPO_NAMES[0]}" \
  "$(write_batch_script 0)"

# 残りの repo を tmux ウィンドウとして追加
for i in $(seq 1 $(( ${#REPO_NAMES[@]} - 1 ))); do
  tmux new-window -t "$SESSION_NAME" -n "${REPO_NAMES[i]}" \
    "$(write_batch_script "$i")"
done

log "launched ${#REPO_NAMES[@]} containers in tmux session: $SESSION_NAME"
if [[ "$HEADLESS" == "1" ]]; then
  # 無人実行では attach しない。各ジョブは GPU ごとの flock で順番に走る。
  log "unattended (mode: $HEADLESS_MODE, wait-access: $WAIT_ACCESS); status: ./bootstrap.sh --status"
  log "watch a window: tmux attach -t $SESSION_NAME"
  exit 0
fi
log "inside each $AGENT_NAME, run: $SKILL_COMMAND"
log "tmux cheat sheet:"
log "  Ctrl+b → n  next window"
log "  Ctrl+b → p  previous window"
log "  Ctrl+b → 0  jump to window 0"
log "  Ctrl+b → d  detach (containers keep running)"

# tmux にアタッチ
if [[ -n "${TMUX:-}" ]]; then
  exec tmux switch-client -t "$SESSION_NAME"
else
  exec tmux attach -t "$SESSION_NAME"
fi

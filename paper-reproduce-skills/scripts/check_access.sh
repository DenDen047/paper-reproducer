#!/usr/bin/env bash
# check_access.sh — 人手の申請・登録が要る資産を、GPU を使う前に洗い出す。
#
# analysis.json の access_requirements[] (repo-analyzer Step 7.8) と manual_assets[]
# (Step 7.7) を読み、機械で確かめられるものは確かめる:
#   - Hugging Face の申請制 repo: 手元のトークンで実際にファイルを取れるか。
#     取れなくても、重みがマウントした HF キャッシュにあれば present とする
#   - 手動資産 (SMPL 系など): /manual-assets に置いてあるか
# 登録フォームやメールでの申請のように確かめようがないものは manual_check として
# 一覧に残す。結果は reports/access.json (機械用) と reports/access.md (人用) に書く。
#
# 使い方:
#   check_access.sh [--analysis reports/analysis.json] [--out-dir reports] [--quiet]
#
# 終了コード:
#   0  先へ進むのを止める項目は無い
#   10 申請が通っていない Hugging Face repo がある (needed_for が inference / custom、
#      REPRODUCE_LEVEL=full なら claims も含む)。--wait-access はこの間だけ待つ
#   2  入力が読めない
#
# 手動資産の欠けは止める理由にしない。正本を置き直してもコンテナに見えるのは
# 次の起動からなので、待っても解決しないため (一覧には「要配置」として出す)。

set -uo pipefail

ANALYSIS="reports/analysis.json"
OUT_DIR="reports"
QUIET=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --analysis) ANALYSIS="$2"; shift 2 ;;
    --out-dir)  OUT_DIR="$2"; shift 2 ;;
    --quiet)    QUIET=1; shift ;;
    *) echo "check_access: unknown argument: $1" >&2; exit 2 ;;
  esac
done

command -v jq   >/dev/null 2>&1 || { echo "check_access: jq not found" >&2; exit 2; }
command -v curl >/dev/null 2>&1 || { echo "check_access: curl not found" >&2; exit 2; }
[[ -f "$ANALYSIS" ]] || { echo "check_access: $ANALYSIS not found" >&2; exit 2; }
jq empty "$ANALYSIS" 2>/dev/null || { echo "check_access: $ANALYSIS is not valid JSON" >&2; exit 2; }

HF_ENDPOINT="${HF_ENDPOINT:-https://huggingface.co}"
MANUAL_ASSETS_ROOT="${MANUAL_ASSETS_ROOT:-/manual-assets}"
LEVEL="${REPRODUCE_LEVEL:-inference}"
LANG_CODE="${REPORT_LANG:-ja}"
AUTH=()
if [[ -n "${HF_TOKEN:-}" ]]; then
  AUTH=(-H "Authorization: Bearer $HF_TOKEN")
fi

# Hugging Face の repo を 1 件確かめ、granted / not_granted / not_found / unknown を返す。
# 申請制の repo でもファイル一覧は誰でも見えるので、一覧から 1 ファイル選んで HEAD する。
# 認証なしは 401、申請が通っていないトークンは 403、通っていれば 200 か転送 (302/307)。
hf_status() {
  local repo="$1" type="$2" api prefix code meta file
  case "$type" in
    dataset) api="$HF_ENDPOINT/api/datasets/$repo"; prefix="$HF_ENDPOINT/datasets/$repo" ;;
    space)   api="$HF_ENDPOINT/api/spaces/$repo";   prefix="$HF_ENDPOINT/spaces/$repo" ;;
    *)       api="$HF_ENDPOINT/api/models/$repo";   prefix="$HF_ENDPOINT/$repo" ;;
  esac
  meta="$(curl -s -m 20 ${AUTH[@]+"${AUTH[@]}"} -w '\n%{http_code}' "$api" 2>/dev/null)"
  code="${meta##*$'\n'}"
  meta="${meta%$'\n'*}"
  case "$code" in
    200) ;;
    401|404) echo "not_found"; return ;;  # 存在しない repo も HF は 401 を返す
    *) echo "unknown"; return ;;
  esac
  # .gitattributes は申請制でも取れることがあるので避け、config 類を優先する
  file="$(printf '%s' "$meta" | jq -r '
    [.siblings[]?.rfilename] as $f
    | ([$f[] | select(test("(^|/)config\\.json$|\\.safetensors$|\\.bin$|\\.pt$|\\.ckpt$|\\.pth$"))] + [$f[] | select(. != ".gitattributes")] + $f)
    | first // empty' 2>/dev/null)"
  if [[ -z "$file" ]]; then
    echo "unknown"; return
  fi
  code="$(curl -s -m 20 -o /dev/null -I ${AUTH[@]+"${AUTH[@]}"} -w '%{http_code}' "$prefix/resolve/main/$file" 2>/dev/null)"
  case "$code" in
    200|302|303|307|308) echo "granted" ;;
    401|403) echo "not_granted" ;;
    404) echo "unknown" ;;
    *) echo "unknown" ;;
  esac
}

# 重みが HF キャッシュにあれば、その snapshot のフォルダを返す (無ければ空)。
# 設定ファイルだけが残ったキャッシュは数えない。-L なので切れたリンクも数えない。
hf_cached() {
  local snapshots="${HF_HUB_CACHE:-${HF_HOME:-$HOME/.cache/huggingface}/hub}/models--${1//\//--}/snapshots" dir
  for dir in "$snapshots"/*/; do
    if [[ -n "$(find -L "$dir" -type f \( -name '*.safetensors' -o -name '*.bin' -o -name '*.pt' -o -name '*.pth' \
                -o -name '*.ckpt' \) -print 2>/dev/null | head -n 1)" ]]; then
      printf '%s' "${dir%/}"; return
    fi
  done
}

# 結果を 1 件ずつ JSON Lines で集める
RESULTS="$(mktemp)"
trap 'rm -f "$RESULTS"' EXIT

count="$(jq '(.access_requirements // []) | length' "$ANALYSIS")"
for ((i = 0; i < count; i++)); do
  item="$(jq -c ".access_requirements[$i]" "$ANALYSIS")"
  repo="$(jq -r '.hf_repo // empty' <<<"$item")"
  type="$(jq -r '.hf_repo_type // "model"' <<<"$item")"
  local_path=""
  if [[ -n "$repo" ]]; then
    status="$(hf_status "$repo" "$type")"
    check="hf_api"
    if [[ "$status" == "not_granted" && "$type" == "model" ]]; then
      local_path="$(hf_cached "$repo")"
      [[ -z "$local_path" ]] || { status="present"; check="hf_cache"; }
    fi
  else
    status="manual_check"
    check="none"
  fi
  jq -c --arg status "$status" --arg check "$check" --arg path "$local_path" \
    '. + {status: $status, check: $check} + (if $path == "" then {} else {local_path: $path} end)' <<<"$item" >> "$RESULTS"
done

# 手動資産 (manual_assets[]) はレジストリに置いてあるかを見る
count="$(jq '(.manual_assets // []) | length' "$ANALYSIS")"
for ((i = 0; i < count; i++)); do
  item="$(jq -c ".manual_assets[$i]" "$ANALYSIS")"
  cand="$(jq -r '.registry_candidate // empty' <<<"$item")"
  if [[ -z "$cand" ]]; then
    status="manual_check"
  elif [[ -e "$MANUAL_ASSETS_ROOT/$cand" ]]; then
    status="present"
  else
    status="missing"
  fi
  jq -c --arg status "$status" '{
      name: .display_name,
      kind: "manual_asset",
      url: (.source_url // null),
      hf_repo: null,
      hf_repo_type: null,
      needed_for: (if ((.required_for_claims // []) | length) > 0 then "claims" else "inference" end),
      how_to: ("place it in manual-assets/" + (.registry_candidate // "?") + " on the host"),
      status: $status,
      check: "registry"
    }' <<<"$item" >> "$RESULTS"
done

mkdir -p "$OUT_DIR"
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
jq -s --arg now "$NOW" --arg level "$LEVEL" '
  def blocking: (.status == "not_granted")
    and (.needed_for == "inference" or .needed_for == "custom"
         or ($level == "full" and .needed_for == "claims"));
  {
    checked_at: $now,
    reproduce_level: $level,
    items: .,
    blocking: [.[] | select(blocking) | .name],
    action_needed: [.[] | select(.status == "not_granted" or .status == "missing"
                                  or .status == "manual_check" or .status == "not_found") | .name]
  }' "$RESULTS" > "$OUT_DIR/access.json"

# 人が読む一覧。申請が要るものを先に、確認済みのものを後に並べる
jq -r --arg lang "$LANG_CODE" '
  def status_text:
    if $lang == "en" then
      {not_granted: "NOT GRANTED — request access", missing: "MISSING — place the file",
       manual_check: "CHECK — cannot be verified automatically", not_found: "NOT FOUND — check the repo id",
       unknown: "UNKNOWN — probe failed", granted: "granted", present: "present"}[.status]
    else
      {not_granted: "未承認 — 申請が必要", missing: "未配置 — ファイルを置く",
       manual_check: "要確認 — 自動では確かめられない", not_found: "見つからない — repo 名を確認",
       unknown: "不明 — 確認に失敗", granted: "承認済み", present: "配置済み"}[.status]
    end;
  def order: {not_granted: 0, missing: 1, manual_check: 2, not_found: 3, unknown: 4, granted: 5, present: 6}[.status];
  (if $lang == "en" then "# Access requirements" else "# 申請・登録が必要なもの" end),
  "",
  (if (.items | length) == 0 then
     (if $lang == "en" then "Nothing to request." else "申請や登録が必要なものはありません。" end)
   else
     (.items | sort_by(order)[] |
       "- [\(status_text)] \(.name) (\(.needed_for))"
       + (if .url then "\n  - \(.url)" else "" end)
       + (if .hf_repo then "\n  - hf: \(.hf_repo)" else "" end)
       + (if .local_path then "\n  - local: \(.local_path)" else "" end)
       + (if .how_to and (.status != "granted" and .status != "present") then "\n  - \(.how_to)" else "" end))
   end)
' "$OUT_DIR/access.json" > "$OUT_DIR/access.md"

[[ "$QUIET" == "1" ]] || cat "$OUT_DIR/access.md"

if [[ "$(jq '.blocking | length' "$OUT_DIR/access.json")" -gt 0 ]]; then
  exit 10
fi
exit 0

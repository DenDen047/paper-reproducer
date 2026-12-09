#!/usr/bin/env bash
# Docker は named volume のマウント親ディレクトリを root 所有で作るため、
# claude ユーザーが .cache 配下に書けなくなる。起動時にその所有権を戻す保険
set -e

case "${PAPER_REPRODUCER_AGENT:-claude}" in
  claude|codex) ;;
  *) echo "[entrypoint] unsupported agent: $PAPER_REPRODUCER_AGENT (expected: claude | codex)" >&2; exit 1 ;;
esac

for d in /home/claude/.cache /home/claude/.cache/rattler; do
  if [[ -d "$d" ]] && [[ "$(stat -c %U "$d" 2>/dev/null)" != "claude" ]]; then
    sudo chown claude:claude "$d" 2>/dev/null || true
  fi
done

# open3d 0.19+ は libc 2.31 以上必須
libc_ver=$(ldd --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1)
if [[ -n "$libc_ver" ]] && [[ "$(printf '%s\n2.31\n' "$libc_ver" | sort -V | head -1)" == "$libc_ver" ]] && [[ "$libc_ver" != "2.31" ]]; then
  echo "[entrypoint] WARN: libc $libc_ver < 2.31 — open3d 0.19+ may fail to install" >&2
fi

# serve モード: bootstrap.sh --serve が CMD 先頭に "serve" を渡す。Claude Code を
# 起動せず、レポートサーバ + 生成済み WebUI の配信だけを行う (scripts/serve.sh)。
if [[ "${1:-}" == "serve" ]]; then
  shift
  exec bash /paper-reproduce-skills/scripts/serve.sh "$@"
fi

# 無人実行: bootstrap.sh --headless / --check-access が CMD 先頭に "headless" を渡す。
# reimplement を -p モード (codex は exec) で最後まで走らせる (scripts/headless_run.sh)。
if [[ "${1:-}" == "headless" ]]; then
  shift
  exec bash /paper-reproduce-skills/scripts/headless_run.sh "$@"
fi

# 任意コマンド: bootstrap.sh --exec <repo> -- <cmd> が CMD 先頭に "exec" を渡す。
# 再現と同じイメージ・マウントで、手持ちのデータの推論などを流すため。
if [[ "${1:-}" == "exec" ]]; then
  shift
  [[ $# -gt 0 ]] || { echo "[entrypoint] exec needs a command" >&2; exit 2; }
  exec "$@"
fi

# モデル/effort は bootstrap.sh が docker run の CMD 引数 (--model / --effort) として
# 渡し、下の "$@" が claude に転送する (既定: opus[1m] × xhigh。opus[1m] は 1M context
# の最新 Opus エイリアスで、現在は Claude Opus 4.8 に解決される)。CLI 引数は mount
# された host settings.json の model 設定より優先されるため、host 既定 (fable-5 等)
# は継承しない。古い Claude Code (<2.1.144) + サブスク(OAuth)認証では
# "400 role 'system' is not supported on this model" を返すため、image 内の
# claude が新しいことが前提 (Dockerfile の CLAUDE_CODE_BUILD cache-bust で担保)。
case "${PAPER_REPRODUCER_AGENT:-claude}" in
  claude)
    exec claude \
      --dangerously-skip-permissions \
      --plugin-dir /paper-reproduce-skills \
      "$@"
    ;;
  codex)
    # Docker を実行境界とする (Claude と同じ運用)。モデル・effort は host 設定を継承。
    # host の keyring は Linux container から見えないため共有 auth.json を使う。
    exec codex \
      --dangerously-bypass-approvals-and-sandbox \
      -c 'cli_auth_credentials_store="file"' \
      "$@"
    ;;
esac

#!/usr/bin/env bash
# =============================================================================
# scripts/clean-secret-history.sh — 从 git 历史中彻底移除 .env 等凭据文件
# =============================================================================
# 背景：2026-07-19 .env 曾被提交到 origin（见 docs/CHANGELOG.md）。
#       仅 git rm 无法删除历史中的副本，必须改写历史并 force-push。
#
# 用法：
#   bash scripts/clean-secret-history.sh                 # 默认 dry-run，只列出受影响的 commit
#   bash scripts/clean-secret-history.sh --apply         # 改写历史并（确认后）force-push
#   bash scripts/clean-secret-history.sh --apply --replace-text ~/secrets.txt
#                                                        # 额外把历史文件内容里的明文密码替换掉
#
# 参数：
#   --apply              真正执行改写；不加则只读
#   --remote NAME        远程名，默认 origin
#   --path-glob GLOB     追加要移除的路径（可重复），默认已含 *.env
#   --replace-text FILE  git-filter-repo 的替换规则文件（每行 `明文==>***REMOVED***`）
#                        该文件含真实密码，必须放在仓库之外，用完即删
#
# 安全设计：
#   - 不改动当前工作区：在临时目录的 mirror 克隆里改写
#   - 改写前生成 bundle 备份（回滚锚点），存于 ~/.agent-insight-backups/
#   - force-push 前必须手动输入仓库名确认
#   - *.env.example 模板不会被移除（不以 .env 结尾）
#
# 回滚：
#   git clone <bundle 路径> restored && cd restored
#   git push --force --all <远程 URL> && git push --force --tags <远程 URL>
#
# 依赖：git-filter-repo（brew install git-filter-repo / pip install git-filter-repo）
# =============================================================================

set -euo pipefail

RED='\033[0;31m'
YEL='\033[1;33m'
GRN='\033[0;32m'
NC='\033[0m'

info() { printf '%b[clean-history]%b %s\n' "$GRN" "$NC" "$*"; }
warn() { printf '%b[clean-history]%b %s\n' "$YEL" "$NC" "$*" >&2; }
die()  { printf '%b[clean-history]%b %s\n' "$RED" "$NC" "$*" >&2; exit 1; }

APPLY=false
REMOTE=origin
REPLACE_TEXT=""
PATH_GLOBS=('*.env')

while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=true ;;
    --remote) REMOTE="${2:?--remote 需要参数}"; shift ;;
    --path-glob) PATH_GLOBS+=("${2:?--path-glob 需要参数}"); shift ;;
    --replace-text) REPLACE_TEXT="${2:?--replace-text 需要参数}"; shift ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    *) die "未知参数：$1（--help 查看用法）" ;;
  esac
  shift
done

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || die "请在 git 仓库内执行"
cd "$REPO_ROOT"

REMOTE_URL=$(git remote get-url "$REMOTE" 2>/dev/null) || die "找不到远程 $REMOTE"
REPO_NAME=$(basename -s .git "$REMOTE_URL")

# -----------------------------------------------------------------------------
# 1. 扫描：列出历史中出现过目标文件的 commit
# -----------------------------------------------------------------------------
PATHSPECS=()
for g in "${PATH_GLOBS[@]}"; do
  PATHSPECS+=(":(glob)**/$g")
done

info "远程：$REMOTE ($REMOTE_URL)"
info "移除规则：${PATH_GLOBS[*]}"
git fetch --quiet "$REMOTE" '+refs/heads/*:refs/remotes/'"$REMOTE"'/*' --tags

HITS=$(git log --all --format='%h %ad %s' --date=short --name-only -- "${PATHSPECS[@]}" || true)
if [ -z "$HITS" ]; then
  info "✓ 历史中未发现匹配文件，无需清理"
  exit 0
fi

warn "以下 commit 含有待移除文件："
printf '%s\n' "$HITS" >&2

if [ "$APPLY" != "true" ]; then
  info "dry-run 结束。确认无误后执行：bash scripts/clean-secret-history.sh --apply"
  exit 0
fi

# -----------------------------------------------------------------------------
# 2. 前置检查
# -----------------------------------------------------------------------------
command -v git-filter-repo >/dev/null 2>&1 \
  || die "缺少 git-filter-repo：brew install git-filter-repo 或 pip install git-filter-repo"

if [ -n "$REPLACE_TEXT" ]; then
  [ -f "$REPLACE_TEXT" ] || die "替换规则文件不存在：$REPLACE_TEXT"
  REPLACE_TEXT=$(cd "$(dirname "$REPLACE_TEXT")" && pwd)/$(basename "$REPLACE_TEXT")
  case "$REPLACE_TEXT" in
    "$REPO_ROOT"/*) die "替换规则文件含明文密码，不能放在仓库内：$REPLACE_TEXT" ;;
  esac
fi

# -----------------------------------------------------------------------------
# 3. mirror 克隆 + bundle 备份（回滚锚点）
# -----------------------------------------------------------------------------
TS=$(date +%Y%m%d%H%M%S)
BACKUP_DIR="$HOME/.agent-insight-backups"
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/clean-history-XXXXXX")
MIRROR="$WORK_DIR/$REPO_NAME.git"
BUNDLE="$BACKUP_DIR/$REPO_NAME-before-clean-$TS.bundle"

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

info "mirror 克隆到 $MIRROR"
git clone --quiet --mirror "$REMOTE_URL" "$MIRROR"

info "生成回滚 bundle：$BUNDLE"
git -C "$MIRROR" bundle create "$BUNDLE" --branches --tags
chmod 600 "$BUNDLE"

# -----------------------------------------------------------------------------
# 4. 改写历史
# -----------------------------------------------------------------------------
FILTER_ARGS=(--force --invert-paths)
for g in "${PATH_GLOBS[@]}"; do
  FILTER_ARGS+=(--path-glob "$g")
done
if [ -n "$REPLACE_TEXT" ]; then
  FILTER_ARGS+=(--replace-text "$REPLACE_TEXT")
fi

info "执行 git filter-repo ${FILTER_ARGS[*]}"
git -C "$MIRROR" filter-repo "${FILTER_ARGS[@]}"

LEFT=$(git -C "$MIRROR" log --all --format='%h' -- "${PATHSPECS[@]}" || true)
[ -z "$LEFT" ] || die "改写后仍有残留 commit：$LEFT（未推送，mirror 保留在 $MIRROR）"
info "✓ 改写完成，mirror 中已无匹配文件"

# -----------------------------------------------------------------------------
# 5. 确认后 force-push（只推 heads/tags；GitHub 的 refs/pull/* 只读）
# -----------------------------------------------------------------------------
warn "即将对 $REMOTE_URL 执行 force-push（所有分支 + tag）。"
warn "推送后所有协作者必须重新 clone，旧 clone 不能再 push。"
printf '输入仓库名 %s 以确认：' "$REPO_NAME" >&2
read -r CONFIRM
if [ "$CONFIRM" != "$REPO_NAME" ]; then
  warn "未确认，已取消推送。改写结果保留在 $MIRROR，备份在 $BUNDLE"
  exit 1
fi

git -C "$MIRROR" remote add "$REMOTE" "$REMOTE_URL" 2>/dev/null \
  || git -C "$MIRROR" remote set-url "$REMOTE" "$REMOTE_URL"
git -C "$MIRROR" push --force --all "$REMOTE"
git -C "$MIRROR" push --force --tags "$REMOTE"

info "✓ force-push 完成"
info "回滚锚点：$BUNDLE"
cat >&2 <<EOF

后续必做：
  1. 轮换已泄露的凭据（只删历史不够，必须改密码）
  2. 通知协作者删除旧 clone 后重新 git clone
  3. 若仓库公开过，联系 GitHub Support 清理缓存视图 / fork 中的副本
  4. 本地仓库同步：git fetch $REMOTE && git reset --hard $REMOTE/<分支>（会丢弃本地未推送提交）
EOF

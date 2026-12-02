#!/bin/bash
# 仅本仓库尚无 Release（404）时视为空；其他查询错误重试后停止
set -euo pipefail
: "${GH_REPO:?缺少本仓库名称}"

latest_tag() {
  local result attempt
  for attempt in 1 2 3; do
    if result=$(gh api "repos/$1/releases/latest" --jq .tag_name 2>&1); then
      printf '%s\n' "$result"
      return 0
    fi
    if [[ "$1" = "$GH_REPO" && "$result" == *'(HTTP 404)'* ]]; then
      return 0
    fi
    printf '%s\n' "$result" >&2
    if [ "$attempt" -lt 3 ]; then sleep 2; fi
  done
  return 1
}

UPSTREAM=$(latest_tag wushuo894/ani-rss)
MINE=$(latest_tag "$GH_REPO")
echo "上游最新: $UPSTREAM 本仓库最新: ${MINE:-无}"
if [ "$UPSTREAM" = "$MINE" ]; then
  echo "已是最新版本 $MINE 无需构建"
  echo "SKIP=true" >> "$GITHUB_ENV"
else
  echo "version=$UPSTREAM" >> "$GITHUB_ENV"
  echo "version=$UPSTREAM" >> "$GITHUB_OUTPUT"
fi

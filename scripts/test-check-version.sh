#!/bin/bash
# 模拟 API 响应，确认只有本仓库 404 可以继续构建
set -euo pipefail
SCRIPT="$(cd "$(dirname "$0")" && pwd)/check-version.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf -- "$TEST_ROOT"' EXIT
export GH_REPO=example/ani-rss-patch

gh() {
  echo "$2" >> "$CALL_LOG"
  if [ "$2" = repos/wushuo894/ani-rss/releases/latest ]; then
    if [ "$API_CASE" = upstream404 ]; then
      echo 'gh: Not Found (HTTP 404)' >&2
      return 1
    fi
    if [ "$API_CASE" = transient ] && [ "$(wc -l < "$CALL_LOG")" -eq 1 ]; then
      echo 'network timeout' >&2
      return 1
    fi
    echo v1.2.3
    return 0
  fi
  case "$API_CASE" in
    missing) echo 'gh: Not Found (HTTP 404)' >&2; return 1 ;;
    forbidden) echo 'gh: Forbidden (HTTP 403)' >&2; return 1 ;;
    rate-limit) echo 'gh: Too Many Requests (HTTP 429)' >&2; return 1 ;;
    same|transient) echo v1.2.3 ;;
    *) echo v1.2.2 ;;
  esac
}
sleep() { :; }
export -f gh sleep

for API_CASE in newer missing same transient forbidden rate-limit upstream404; do
  export API_CASE CALL_LOG="$TEST_ROOT/$API_CASE.calls"
  export GITHUB_ENV="$TEST_ROOT/$API_CASE.env" GITHUB_OUTPUT="$TEST_ROOT/$API_CASE.output"
  touch "$GITHUB_ENV" "$GITHUB_OUTPUT"
  if bash "$SCRIPT" > "$TEST_ROOT/$API_CASE.log" 2>&1; then
    case "$API_CASE" in
      newer|missing) grep -qx 'version=v1.2.3' "$GITHUB_OUTPUT" ;;
      same|transient) grep -qx 'SKIP=true' "$GITHUB_ENV"; [ ! -s "$GITHUB_OUTPUT" ] ;;
      *) echo "错误被忽略: $API_CASE" >&2; exit 1 ;;
    esac
  else
    case "$API_CASE" in
      forbidden|rate-limit) [ "$(wc -l < "$CALL_LOG")" -eq 4 ] ;;
      upstream404) [ "$(wc -l < "$CALL_LOG")" -eq 3 ] ;;
      *) cat "$TEST_ROOT/$API_CASE.log" >&2; exit 1 ;;
    esac
    [ ! -s "$GITHUB_ENV" ] && [ ! -s "$GITHUB_OUTPUT" ]
  fi
done
[ "$(wc -l < "$TEST_ROOT/missing.calls")" -eq 2 ]
[ "$(wc -l < "$TEST_ROOT/transient.calls")" -eq 3 ]
echo '通过：新版本、无 Release、版本相同、网络重试、403、429、上游 404'

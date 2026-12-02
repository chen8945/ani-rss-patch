#!/bin/bash
# 使用临时 Git 远端及模拟发布服务验证失败边界，不访问真实仓库或镜像仓库
set -euo pipefail
SCRIPT="$(cd "$(dirname "$0")" && pwd)/publish.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf -- "$TEST_ROOT"' EXIT
export GH_REPO=example/ani-rss-patch IMAGE=ghcr.io/example/ani-rss
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
# 隔离用户的签名、钩子等设置，确保测试只操作临时仓库
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export UPSTREAM=v1.2.3 FAIL_AT=""

gh() {
  echo "gh $*" >> "$TEST_STATE/trace"
  case "$1 $2" in
    'api repos/wushuo894/ani-rss/releases/latest') echo "$UPSTREAM" ;;
    'api repos/example/ani-rss-patch/releases/tags/v1.2.3')
      if [ "$FAIL_AT" = lookup ]; then
        echo 'gh: Forbidden (HTTP 403)' >&2
        return 1
      fi
      if [ -f "$TEST_STATE/published" ]; then echo false
      else
        echo 'gh: Not Found (HTTP 404)' >&2
        return 1
      fi ;;
    *) echo "未预期的 gh 调用: $*" >&2; return 1 ;;
  esac
}
skopeo() {
  [[ " $* " == *' --all '* && " $* " == *' --preserve-digests '* ]]
  local count=0
  [ ! -f "$TEST_STATE/copies" ] || count=$(cat "$TEST_STATE/copies")
  count=$((count + 1))
  echo "$count" > "$TEST_STATE/copies"
  echo "skopeo $*" >> "$TEST_STATE/trace"
  [ "$FAIL_AT" != "copy$count" ] || return 1
  while [ $# -gt 0 ]; do
    if [ "$1" = --digestfile ]; then
      printf 'sha256:%064d\n' "$count" > "$2"
      return 0
    fi
    shift
  done
  return 1
}
docker() {
  [[ "$*" == 'buildx imagetools create --prefer-index=false --tag '* ]]
  [ "$(cat "$TEST_STATE/copies")" = 2 ]
  local count=0
  [ ! -f "$TEST_STATE/tags" ] || count=$(cat "$TEST_STATE/tags")
  count=$((count + 1))
  echo "$count" > "$TEST_STATE/tags"
  echo "docker $*" >> "$TEST_STATE/trace"
  [ "$FAIL_AT" != "tag$count" ]
}
export -f gh skopeo docker

# bundle 与工作流一致，包含补丁提交、版本标签和独立的上游 main 引用
git init -q -b main "$TEST_ROOT/source"
cd "$TEST_ROOT/source"
git commit -q --allow-empty -m upstream
UPSTREAM_SHA=$(git rev-parse HEAD)
git update-ref refs/remotes/upstream/main "$UPSTREAM_SHA"
git checkout -q -b patch
git commit -q --allow-empty -m patch
PATCH_SHA=$(git rev-parse HEAD)
git tag v1.2.3
mkdir "$TEST_ROOT/artifacts"
git bundle create "$TEST_ROOT/artifacts/source.bundle" \
  refs/heads/patch refs/tags/v1.2.3 refs/remotes/upstream/main
for file in ani-rss.jar UPDATE.md temurin.tar openj9.tar; do
  echo fixture > "$TEST_ROOT/artifacts/$file"
done
(cd "$TEST_ROOT/artifacts" && sha256sum ani-rss.jar UPDATE.md source.bundle temurin.tar openj9.tar > SHA256SUMS)

fixture() {
  export TEST_STATE="$TEST_ROOT/$1"
  mkdir "$TEST_STATE"
  export GITHUB_OUTPUT="$TEST_STATE/step-output"
  touch "$GITHUB_OUTPUT"
  git init -q --bare "$TEST_STATE/remote.git"
  git init -q -b main "$TEST_STATE/client"
  cd "$TEST_STATE/client"
  git commit -q --allow-empty -m old
  OLD_SHA=$(git rev-parse HEAD)
  git tag v1.2.3
  git remote add origin "$TEST_STATE/remote.git"
  git push -q origin main:ani-rss main:patch refs/tags/v1.2.3
  cp -r "$TEST_ROOT/artifacts" "$TEST_STATE/artifacts"
}
run_publish() { bash "$SCRIPT" v1.2.3 "$TEST_STATE/artifacts" > "$TEST_STATE/output" 2>&1; }
expect_failure() {
  if run_publish; then echo "预期失败却成功: $TEST_STATE" >&2; exit 1; fi
  [ ! -s "$GITHUB_OUTPUT" ]
}

fixture corrupt
echo corrupt >> "$TEST_STATE/artifacts/ani-rss.jar"
expect_failure
[ ! -f "$TEST_STATE/trace" ]
[ "$(git --git-dir="$TEST_STATE/remote.git" rev-parse refs/tags/v1.2.3)" = "$OLD_SHA" ]

fixture outdated
UPSTREAM=v1.2.4
expect_failure
[ "$(git --git-dir="$TEST_STATE/remote.git" rev-parse refs/tags/v1.2.3)" = "$OLD_SHA" ]
UPSTREAM=v1.2.3

fixture forbidden
FAIL_AT=lookup
expect_failure
[ "$(git --git-dir="$TEST_STATE/remote.git" rev-parse refs/tags/v1.2.3)" = "$OLD_SHA" ]
FAIL_AT=""

fixture atomic
printf '#!/bin/bash\n[ "$1" != refs/heads/patch ]\n' > "$TEST_STATE/remote.git/hooks/update"
chmod +x "$TEST_STATE/remote.git/hooks/update"
expect_failure
for ref in refs/heads/ani-rss refs/heads/patch refs/tags/v1.2.3; do
  [ "$(git --git-dir="$TEST_STATE/remote.git" rev-parse "$ref")" = "$OLD_SHA" ]
done

# 镜像上传或标签更新失败均不放行 Release Action；随后能复用原产物重试
for point in copy1 copy2 tag1 tag2; do
  fixture "$point"
  FAIL_AT="$point"
  expect_failure
  FAIL_AT=""
  rm -f "$TEST_STATE/copies" "$TEST_STATE/tags"
  run_publish
  grep -qx 'release=true' "$GITHUB_OUTPUT"
  [ "$(cat "$TEST_STATE/copies")" = 2 ]
  [ "$(cat "$TEST_STATE/tags")" = 2 ]
  mapfile -t targets < <(sed -n 's/.* docker:\/\///p' "$TEST_STATE/trace" | tail -n 2)
  [ "${targets[*]}" = "$IMAGE:v1.2.3 $IMAGE:v1.2.3-openj9" ]
  for pair in 'temurin latest' 'openj9 openj9'; do
    read -r variant tag <<< "$pair"
    digest=$(cat "$TEST_STATE/artifacts/$variant.digest")
    grep -Fqx "docker buildx imagetools create --prefer-index=false --tag $IMAGE:$tag $IMAGE@$digest" "$TEST_STATE/trace"
  done
  [ "$(git --git-dir="$TEST_STATE/remote.git" rev-parse refs/heads/ani-rss)" = "$UPSTREAM_SHA" ]
  [ "$(git --git-dir="$TEST_STATE/remote.git" rev-parse refs/heads/patch)" = "$PATCH_SHA" ]
  [ "$(git --git-dir="$TEST_STATE/remote.git" rev-parse refs/tags/v1.2.3)" = "$PATCH_SHA" ]
done

# 已公开版本重跑不再更新 Git 引用、附件或镜像
touch "$TEST_STATE/published"
rm -f "$TEST_STATE/copies" "$TEST_STATE/tags"
: > "$GITHUB_OUTPUT"
run_publish
[ ! -f "$TEST_STATE/copies" ]
[ ! -f "$TEST_STATE/tags" ]
[ ! -s "$GITHUB_OUTPUT" ]
echo '通过：产物完整性、过期运行、查询权限、Git 原子性、两次上传及摘要标签更新、4 个失败点重试、已发布版本跳过'

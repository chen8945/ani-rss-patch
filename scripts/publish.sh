#!/bin/bash
# 只发布 build job 保存的产物，失败后可单独重跑 publish job
set -euo pipefail
VERSION="${1:?用法: publish.sh vX.Y.Z 产物目录}"
RELEASE_DIR="$(cd "${2:?缺少产物目录}" && pwd)"
if [[ $# -ne 2 || ! "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "版本格式必须为 vX.Y.Z，且需要指定产物目录" >&2
  exit 1
fi
: "${GH_REPO:?缺少发布仓库}" "${IMAGE:?缺少镜像仓库}" "${GITHUB_OUTPUT:?缺少步骤输出文件}"

# 所有本地产物必须完整，才允许更新任何远端内容
(cd "$RELEASE_DIR" && sha256sum --check SHA256SUMS)
git fetch --force "$RELEASE_DIR/source.bundle" \
  refs/heads/patch:refs/heads/patch \
  "refs/tags/$VERSION:refs/tags/$VERSION" \
  refs/remotes/upstream/main:refs/remotes/upstream/main

# 过期运行不能回退滚动标签；已公开的版本不再修改
UPSTREAM=$(gh api repos/wushuo894/ani-rss/releases/latest --jq .tag_name)
if [ "$UPSTREAM" != "$VERSION" ]; then
  echo "上游已更新至 $UPSTREAM，请运行新的构建，不发布旧产物 $VERSION" >&2
  exit 1
fi
if RELEASE_STATE=$(gh api "repos/$GH_REPO/releases/tags/$VERSION" --jq .draft 2>&1); then
  if [ "$RELEASE_STATE" = false ]; then
    echo "$VERSION 已发布，无需重复发布"
    exit 0
  fi
elif [[ "$RELEASE_STATE" != *'(HTTP 404)'* ]]; then
  printf '%s\n' "$RELEASE_STATE" >&2
  exit 1
fi

# 镜像分支允许覆盖上游历史；三个 Git 引用全部更新或全部不更新
git push --atomic --force origin \
  "refs/tags/$VERSION:refs/tags/$VERSION" \
  refs/remotes/upstream/main:refs/heads/ani-rss \
  refs/heads/patch:refs/heads/patch

# 每个归档仅上传一次；滚动标签复制远端清单，复用同一多架构摘要
TIMEFORMAT='耗时 %3R 秒'
copy_image() {
  echo "上传镜像 $2"
  time skopeo copy --all --preserve-digests --retry-times 3 \
    --authfile "${DOCKER_CONFIG:-$HOME/.docker}/config.json" \
    --digestfile "$RELEASE_DIR/$1.digest" \
    "oci-archive:$RELEASE_DIR/$1.tar" "docker://$IMAGE:$2"
}
tag_image() {
  echo "更新滚动标签 $2"
  time docker buildx imagetools create --prefer-index=false \
    --tag "$IMAGE:$2" "$IMAGE@$(cat "$RELEASE_DIR/$1.digest")"
}
copy_image temurin "$VERSION"
copy_image openj9 "$VERSION-openj9"
tag_image temurin latest
tag_image openj9 openj9

# 只有全部镜像标签更新成功，后续 Action 才能创建或公开 Release
echo 'release=true' >> "$GITHUB_OUTPUT"

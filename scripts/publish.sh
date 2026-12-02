#!/bin/bash
# 只发布 build job 保存的产物，失败后可单独重跑 publish job
set -euo pipefail
VERSION="${1:?用法: publish.sh vX.Y.Z 产物目录}"
RELEASE_DIR="$(cd "${2:?缺少产物目录}" && pwd)"
if [[ $# -ne 2 || ! "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "版本格式必须为 vX.Y.Z，且需要指定产物目录" >&2
  exit 1
fi
: "${GH_REPO:?缺少发布仓库}" "${IMAGE:?缺少镜像仓库}"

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
RELEASE_STATE=$(gh release list --repo "$GH_REPO" --limit 1000 --json tagName,isDraft \
  --jq ".[] | select(.tagName == \"$VERSION\") | .isDraft")
if [ "$RELEASE_STATE" = false ]; then
  echo "$VERSION 已发布，无需重复发布"
  exit 0
fi

# 镜像分支允许覆盖上游历史；三个 Git 引用全部更新或全部不更新
git push --atomic --force origin \
  "refs/tags/$VERSION:refs/tags/$VERSION" \
  refs/remotes/upstream/main:refs/heads/ani-rss \
  refs/heads/patch:refs/heads/patch

if [ -z "$RELEASE_STATE" ]; then
  gh release create "$VERSION" --repo "$GH_REPO" --verify-tag --draft \
    --title "$VERSION" --notes-file "$RELEASE_DIR/UPDATE.md"
else
  gh release edit "$VERSION" --repo "$GH_REPO" \
    --title "$VERSION" --notes-file "$RELEASE_DIR/UPDATE.md"
fi
gh release upload "$VERSION" "$RELEASE_DIR/ani-rss.jar" --repo "$GH_REPO" --clobber

# 先上传两个版本镜像，再更新滚动标签，始终保留全部架构和摘要
copy_image() {
  skopeo copy --all --preserve-digests --retry-times 3 \
    --authfile "${DOCKER_CONFIG:-$HOME/.docker}/config.json" \
    "oci-archive:$RELEASE_DIR/$1.tar" "docker://$IMAGE:$2"
}
copy_image temurin "$VERSION"
copy_image openj9 "$VERSION-openj9"
copy_image temurin latest
copy_image openj9 openj9

# 正式 Release 是完成标志，必须在所有镜像标签更新后公开
gh release edit "$VERSION" --repo "$GH_REPO" --draft=false --latest

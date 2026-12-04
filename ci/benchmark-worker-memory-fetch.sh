#!/bin/sh
# Benchmark only: fetch one test repository (depth 1) into a bare repository, as branch "bench".
# Uses the runner's installed Git (the benchmark builds have no https helper).
set -e
case "$1" in
node) url=https://github.com/nodejs/node.git ref=refs/tags/v26.10.0 ;;
sdk) url=https://github.com/git-for-windows/git-sdk-64.git ref=refs/heads/main ;;
gltf) url=https://github.com/KhronosGroup/glTF-Sample-Assets.git ref=refs/heads/main ;;
*) echo "unknown repo $1" >&2; exit 1 ;;
esac
git init -q --bare "$2"
git -C "$2" fetch -q --depth 1 "$url" "$ref:refs/heads/bench"
git -C "$2" count-objects -vH
echo "files: $(git -C "$2" ls-tree -r --name-only bench | wc -l)"

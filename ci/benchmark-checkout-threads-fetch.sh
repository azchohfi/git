#!/bin/sh
# Benchmark only: prepare one test repository (bare, branch "bench").
# Real repositories are fetched with depth 1 using the runner's installed Git
# (the benchmark builds have no https helper). "flatN" is a synthetic
# repository with N small files in one directory, like the fixture of the
# git-for-windows#6469 benchmark.
set -e
case "$1" in
node) url=https://github.com/nodejs/node.git ref=refs/tags/v26.10.0 ;;
sdk) url=https://github.com/git-for-windows/git-sdk-64.git ref=refs/heads/main ;;
gltf) url=https://github.com/KhronosGroup/glTF-Sample-Assets.git ref=refs/heads/main ;;
flat*)
	n=${1#flat}
	tmp="$2.src"
	git init -q "$tmp"
	mkdir "$tmp/dir"
	i=1
	while [ $i -le $n ]; do
		printf 'file %d\nsome content to make it a realistic small file\n%0512d\n' $i $i >"$tmp/dir/file$i.txt"
		i=$((i + 1))
	done
	git -C "$tmp" add -A
	git -C "$tmp" -c user.name=b -c user.email=b@b commit -q -m flat
	git clone -q --bare "$tmp" "$2"
	git -C "$2" branch -f bench HEAD
	git -C "$2" repack -adq
	echo "files: $(git -C "$2" ls-tree -r --name-only bench | wc -l)"
	exit 0 ;;
*) echo "unknown repo $1" >&2; exit 1 ;;
esac
git init -q --bare "$2"
git -C "$2" fetch -q --depth 1 "$url" "$ref:refs/tags/bench"
git -C "$2" count-objects -vH
echo "files: $(git -C "$2" ls-tree -r --name-only bench | wc -l)"

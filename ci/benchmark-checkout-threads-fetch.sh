#!/bin/sh
# Benchmark only: prepare one test repository (bare). The revision to check
# out is "bench", and for nodeswitch the revision to switch from is
# "bench-from". Real repositories are fetched with depth 1 using the
# runner's installed Git (the benchmark builds have no https helper).
#
# Synthetic layouts, all 2,000 files with the same contents and names:
#   flatN       N files in one directory
#   spread2000  2,000 files in 8 directories of 250
#   deep2000    2,000 directories with one file each
set -e

synthetic () {
	tmp="$2.src"
	git init -q "$tmp"
	i=1
	while [ $i -le $3 ]; do
		case "$1" in
		flat) dir=dir ;;
		spread) dir=dir$((i % 8)) ;;
		deep) dir=dir$i ;;
		esac
		mkdir -p "$tmp/$dir"
		printf 'file %d\nsome content to make it a realistic small file\n%0512d\n' $i $i >"$tmp/$dir/file$i.txt"
		i=$((i + 1))
	done
	git -C "$tmp" add -A
	git -C "$tmp" -c user.name=b -c user.email=b@b commit -q -m "$1"
	git clone -q --bare "$tmp" "$2"
	git -C "$2" branch -f bench HEAD
	git -C "$2" repack -adq
	echo "files: $(git -C "$2" ls-tree -r --name-only bench | wc -l)"
}

case "$1" in
node) url=https://github.com/nodejs/node.git ref=refs/tags/v26.10.0 ;;
nodeswitch)
	git init -q --bare "$2"
	git -C "$2" fetch -q --depth 1 https://github.com/nodejs/node.git \
		refs/tags/v24.0.0:refs/tags/bench-from refs/tags/v26.0.0:refs/tags/bench
	echo "changed files: $(git -C "$2" diff --name-only bench-from bench | wc -l)"
	exit 0 ;;
sdk) url=https://github.com/git-for-windows/git-sdk-64.git ref=refs/heads/main ;;
gltf) url=https://github.com/KhronosGroup/glTF-Sample-Assets.git ref=refs/heads/main ;;
flat*) synthetic flat "$2" "${1#flat}"; exit 0 ;;
spread2000) synthetic spread "$2" 2000; exit 0 ;;
deep2000) synthetic deep "$2" 2000; exit 0 ;;
*) echo "unknown repo $1" >&2; exit 1 ;;
esac
git init -q --bare "$2"
git -C "$2" fetch -q --depth 1 "$url" "$ref:refs/tags/bench"
git -C "$2" count-objects -vH
echo "files: $(git -C "$2" ls-tree -r --name-only bench | wc -l)"

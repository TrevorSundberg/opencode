#!/usr/bin/env bash
# merge-node-cli.sh <in-node dir> <in-cli dir>: merges verified build-node-* tarballs and archives
# into in-cli/build-npm and in-cli/build-archives using an explicit per-target allowlist, failing
# closed on missing files, unexpected files, symlinks, or destination collisions.
. "$(dirname "$0")/lib.sh"

in_node=${1:?Usage: merge-node-cli.sh <in-node dir> <in-cli dir>}
in_cli=${2:?Usage: merge-node-cli.sh <in-node dir> <in-cli dir>}
[[ "${OPENCODE_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || die "Invalid OPENCODE_VERSION: ${OPENCODE_VERSION:-}"

copy_strict() {
  local src=$1 dst=$2
  [ -f "$src" ] && [ ! -L "$src" ] || die "Missing or non-regular Node CLI file: $src"
  [ ! -e "$dst" ] && [ ! -L "$dst" ] || die "Refusing to overwrite existing destination: $dst"
  cp -- "$src" "$dst"
}

assert_exact_dir() {
  local dir=$1 expected_list=$2 found
  [ -d "$dir" ] && [ ! -L "$dir" ] || die "Missing Node CLI directory: $dir"
  found=$(find "$dir" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort)
  expected_list=$(printf '%s\n' "$expected_list" | sed '/^$/d' | LC_ALL=C sort)
  [ "$found" = "$expected_list" ] || die "Unexpected files in $dir: expected=[$expected_list] found=[$found]"
}

for target in linux-arm64 linux-x64 darwin-arm64 windows-arm64 windows-x64; do
  npm_dir="$in_node/build-node-$target/npm"
  arc_dir="$in_node/build-node-$target/archives"
  if [ "$target" = linux-x64 ]; then
    expected_npm=$(printf '%s\n%s' "opencode-cli-node-$target-$OPENCODE_VERSION.tgz" "opencode-cli-node-$OPENCODE_VERSION.tgz")
  else
    expected_npm="opencode-cli-node-$target-$OPENCODE_VERSION.tgz"
  fi
  assert_exact_dir "$npm_dir" "$expected_npm"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    copy_strict "$npm_dir/$name" "$in_cli/build-npm/$name"
  done <<< "$expected_npm"

  case "$target" in
    linux-*) expected_arc="opencode2-node-$target.tar.gz" ;;
    darwin-*|windows-*) expected_arc="opencode2-node-$target.zip" ;;
  esac
  assert_exact_dir "$arc_dir" "$expected_arc"
  copy_strict "$arc_dir/$expected_arc" "$in_cli/build-archives/$expected_arc"
done

#!/usr/bin/env bash
# unpack-windows.sh <npm-windows dir> <work dir>: unpacks Windows CLI npm tarballs into <work dir>/cli/<target>
# for Azure Artifact Signing.
. "$(dirname "$0")/lib.sh"

in=$(posix "$1") work=$(posix "$2")
mkdir -p "$work"
for target in windows-arm64 windows-x64 windows-x64-baseline; do
  tgz="$in/opencode-cli-$target-$OPENCODE_VERSION.tgz"
  validate_cli_tarball "$tgz" "package/bin/opencode.exe"
  mkdir -p "$work/cli/$target"
  tar -xzf "$tgz" -C "$work/cli/$target"
  test -s "$work/cli/$target/package/bin/opencode.exe" || die "Missing opencode.exe for $target"
done

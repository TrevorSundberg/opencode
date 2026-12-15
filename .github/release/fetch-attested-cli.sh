#!/usr/bin/env bash
# fetch-attested-cli.sh <macos|windows> <dest-dir> [--github-output]: resolves the live @opencode/cli@dev
# version from npm, downloads the platform CLI tarballs for the target OS at that exact pinned version,
# verifies SHA-512 dist.integrity, and verifies GitHub build provenance from release.yml on refs/heads/dev.
. "$(dirname "$0")/lib.sh"

os=${1:?Usage: fetch-attested-cli.sh <macos|windows> <dest-dir> [--github-output]}
dest=$(posix "${2:?Usage: fetch-attested-cli.sh <macos|windows> <dest-dir> [--github-output]}")
gh_out=false
[ "${3:-}" != --github-output ] || gh_out=true

case "$os" in
  macos) targets=(darwin-arm64 darwin-x64-baseline) ;;
  windows) targets=(windows-x64-baseline windows-arm64) ;;
  *) die "Unsupported OS '$os' (expected macos or windows)" ;;
esac

npm_registry=${OPENCODE_NPM_REGISTRY_URL:-https://registry.npmjs.org}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$dest"

meta_status=$(fetch_url "$npm_registry/@opencode%2fcli/dev" "$work/root.json")
[ "$meta_status" = 200 ] || die "Could not resolve @opencode/cli@dev from $npm_registry (HTTP $meta_status)"
version=$(jq -er '.version // empty' "$work/root.json" | tr -d '\r') || die "Missing version in @opencode/cli@dev metadata"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || die "Invalid @opencode/cli@dev version: $version"

for target in "${targets[@]}"; do
  pkg="@opencode/cli-$target"
  enc=${pkg/\//%2f}
  t_meta="$work/$target.json"
  t_status=$(fetch_url "$npm_registry/$enc/$version" "$t_meta")
  [ "$t_status" = 200 ] || die "Could not resolve $pkg@$version from $npm_registry (HTTP $t_status)"
  pkg_ver=$(jq -er '.version // empty' "$t_meta" | tr -d '\r') || die "Missing version in $pkg@$version metadata"
  [ "$pkg_ver" = "$version" ] || die "Mismatched version in $pkg metadata: got $pkg_ver, expected $version"
  tarball_url=$(jq -er '.dist.tarball // empty' "$t_meta" | tr -d '\r') || die "Missing dist.tarball for $pkg@$version"
  integrity=$(jq -er '.dist.integrity // empty' "$t_meta" | tr -d '\r') || die "Missing dist.integrity for $pkg@$version"
  case "$tarball_url" in
    "$npm_registry"/*|https://registry.npmjs.org/*) ;;
    *) die "Unexpected tarball URL for $pkg@$version: $tarball_url" ;;
  esac
  [[ "$integrity" =~ ^sha512-[A-Za-z0-9+/=]+$ ]] || die "Invalid or missing sha512 dist.integrity for $pkg@$version: $integrity"

  tgz="$dest/opencode-cli-$target-$version.tgz"
  dl_status=$(fetch_url "$tarball_url" "$tgz")
  [ "$dl_status" = 200 ] && [ -s "$tgz" ] || die "Failed to download $pkg@$version tarball (HTTP $dl_status)"

  actual_integrity="sha512-$(openssl dgst -sha512 -binary "$tgz" | base64 | tr -d '\r\n')"
  [ "$actual_integrity" = "$integrity" ] ||
    die "SHA-512 integrity mismatch for $pkg@$version (got $actual_integrity, expected $integrity)"

  gh attestation verify "$tgz" \
    --repo anomalyco/opencode \
    --signer-workflow anomalyco/opencode/.github/workflows/release.yml \
    --source-ref refs/heads/dev > /dev/null ||
    die "Attestation verification failed for $pkg@$version"
  echo "verified attested CLI $pkg@$version" >&2
done

if [ "$gh_out" = true ]; then
  echo "version=$version" >> "$GITHUB_OUTPUT"
fi
echo "version=$version"

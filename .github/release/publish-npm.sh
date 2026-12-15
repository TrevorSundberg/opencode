#!/usr/bin/env bash
# publish-npm.sh <build-npm dir> <signed dir>...: publishes every release tarball to npm with OPENCODE_NPM_TAG.
# Names, the version and the package set come from this script, never from the tarballs: each tarball's
# raw gzip/tar stream and package.json are strictly validated as data and must match. macOS and Windows CLI
# packages must come from a signed dir.
. "$(dirname "$0")/lib.sh"

npm_dir=$1
shift
expected=$(npm_expected_packages "$OPENCODE_CHANNEL")

# Validates a canonical npm .tgz directly at the raw gzip + 512-byte tar stream layer (immune to GNU tar vs
# node-tar/pacote parser differentials) and writes the single verified package/package.json bytes to stdout.
read_verified_package_json() {
  local file=$1
  python3 - "$file" <<'PY' || die "Strict npm tarball validation failed: $file"
import sys
import unicodedata
import zlib

ZERO_BLOCK = b"\x00" * 512
MAX_TAR_BYTES = 1024 * 1024 * 1024
BAD_UNICODE_CATS = frozenset({"Cc", "Cf", "Cs", "Co", "Cn"})
tgz_path = sys.argv[1]


def fail(msg):
    sys.stderr.write(f"::error::{msg}\n")
    sys.exit(1)


def fold(p):
    return unicodedata.normalize("NFD", p).casefold()


def parse_octal(field, label):
    s = field.rstrip(b"\x00 ").lstrip(b" ")
    if not s:
        return 0
    if not all(48 <= b <= 55 for b in s):
        fail(f"Non-octal tar {label} in {tgz_path}: {field!r}")
    return int(s, 8)


def verify_checksum(block):
    chk_raw = block[148:156].rstrip(b"\x00 ").lstrip(b" ")
    if not chk_raw or not all(48 <= b <= 55 for b in chk_raw):
        fail(f"Invalid tar checksum field in {tgz_path}")
    expected_chk = int(chk_raw, 8)
    unsigned_sum = sum(block[:148]) + 8 * 32 + sum(block[156:])
    signed_sum = (
        sum(b if b < 128 else b - 256 for b in block[:148])
        + 8 * 32
        + sum(b if b < 128 else b - 256 for b in block[156:])
    )
    if expected_chk != unsigned_sum and expected_chk != signed_sum:
        fail(f"Tar header checksum mismatch in {tgz_path}")


with open(tgz_path, "rb") as f:
    raw_gz = f.read()
if not raw_gz:
    fail(f"Empty tarball: {tgz_path}")

d = zlib.decompressobj(16 + zlib.MAX_WBITS)
try:
    raw_tar = d.decompress(raw_gz, MAX_TAR_BYTES + 1)
    if d.unconsumed_tail or len(raw_tar) > MAX_TAR_BYTES:
        fail(f"Tarball exceeds maximum uncompressed size in {tgz_path}")
    raw_tar += d.flush()
except zlib.error as exc:
    fail(f"Corrupt gzip stream in {tgz_path}: {exc}")
if not d.eof or d.unused_data != b"":
    fail(f"Non-single-member gzip or trailing bytes in {tgz_path}")
if len(raw_tar) < 1024 or (len(raw_tar) % 512) != 0:
    fail(f"Invalid tar stream length in {tgz_path}")

n = len(raw_tar)
offset = 0
saw_eof = False
seen_folded = {}
dir_folded = {}
pkg_json_bytes = None

while offset < n:
    block = raw_tar[offset : offset + 512]
    if block == ZERO_BLOCK:
        rem = raw_tar[offset:]
        if rem != b"\x00" * len(rem) or len(rem) < 1024:
            fail(f"Invalid tar EOF trailer or trailing data after zero block in {tgz_path}")
        saw_eof = True
        break

    verify_checksum(block)
    typeflag = block[156:157]
    if typeflag not in (b"0", b"5"):
        fail(f"Disallowed tar typeflag {typeflag!r} in {tgz_path} (expected canonical 0/5 only)")
    is_dir = typeflag == b"5"
    size = parse_octal(block[124:136], "size")
    if is_dir and size != 0:
        fail(f"Directory entry has non-zero size in {tgz_path}")

    name_b = block[0:100].split(b"\x00", 1)[0]
    magic = block[257:263]
    prefix_b = block[345:500].split(b"\x00", 1)[0] if magic in (b"ustar\x00", b"ustar ") else b""
    try:
        name_s = name_b.decode("utf-8", "strict")
        prefix_s = prefix_b.decode("utf-8", "strict")
    except UnicodeDecodeError:
        fail(f"Non-UTF-8 tar path in {tgz_path}")
    raw_path = f"{prefix_s}/{name_s}" if prefix_s else name_s

    offset += 512
    padded = ((size + 511) // 512) * 512
    if offset + padded > n:
        fail(f"Truncated tar member data in {tgz_path}")
    data = raw_tar[offset : offset + size]
    if raw_tar[offset + size : offset + padded] != b"\x00" * (padded - size):
        fail(f"Non-zero tar block padding in {tgz_path}")
    offset += padded

    if not raw_path or "\x00" in raw_path or "\\" in raw_path or raw_path.startswith("/"):
        fail(f"Unsafe tar path in {tgz_path}: {raw_path!r}")
    for ch in raw_path:
        if unicodedata.category(ch) in BAD_UNICODE_CATS:
            fail(f"Disallowed Unicode character in {tgz_path}: {raw_path!r}")
    if is_dir:
        if raw_path.endswith("//"):
            fail(f"Unsafe trailing slashes in {tgz_path}: {raw_path!r}")
        norm = raw_path[:-1] if raw_path.endswith("/") else raw_path
    else:
        if raw_path.endswith("/"):
            fail(f"Regular file ends with slash in {tgz_path}: {raw_path!r}")
        norm = raw_path
    parts = norm.split("/")
    if any(p in ("", ".", "..") for p in parts) or parts[0] != "package":
        fail(f"Unsafe tar path outside package/ in {tgz_path}: {raw_path!r}")

    folded = fold(norm)
    if folded in seen_folded:
        fail(f"Duplicate or case/NFD-colliding tar entry in {tgz_path}: {norm!r}")
    seen_folded[folded] = (is_dir, norm)
    if is_dir:
        dir_folded[folded] = norm
    elif norm == "package/package.json":
        pkg_json_bytes = data

if not saw_eof:
    fail(f"Missing tar EOF zero blocks in {tgz_path}")

for is_dir, norm in seen_folded.values():
    parts = norm.split("/")
    for i in range(1, len(parts)):
        anc = "/".join(parts[:i])
        anc_f = fold(anc)
        if anc_f in seen_folded and not seen_folded[anc_f][0]:
            fail(f"Tar entry '{norm}' is nested under regular file in {tgz_path}")
        if anc_f in dir_folded and dir_folded[anc_f] != anc:
            fail(f"Case/NFD-colliding parent directory '{anc}' in {tgz_path}")
        dir_folded[anc_f] = anc

if pkg_json_bytes is None:
    fail(f"Missing regular package/package.json in {tgz_path}")

sys.stdout.buffer.write(pkg_json_bytes)
PY
}

shopt -s nullglob
if ! dry_run; then
  pids=()
  for dir in "$npm_dir" "$@"; do
    for file in "$dir"/*.tgz; do
      gh attestation verify "$file" --repo anomalyco/opencode --signer-workflow anomalyco/opencode/.github/workflows/release.yml > /dev/null &
      pids+=("$!")
      if [ "${#pids[@]}" -ge 8 ]; then
        for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || die "Attestation verification failed"; done
        pids=()
      fi
    done
  done
  for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || die "Attestation verification failed"; done
fi
files=()
for dir in "$@"; do files+=("$dir"/*.tgz); done
files+=("$npm_dir"/*.tgz)
list=$(mktemp) || die "Failed to create temporary file"
for file in ${files[@]+"${files[@]}"}; do
  manifest_tsv=$(read_verified_package_json "$file" |
    jq -ser 'if length != 1 then error("expected single package.json") else .[0] |
      [.name, .version, ((.publishConfig // {}) | keys - ["access"] | length > 0),
       ((.scripts // {}) | (has("preinstall") or has("install") or has("postinstall")))] | @tsv end' | tr -d '\r') ||
    die "Failed to parse single package/package.json from $file"
  IFS=$'\t' read -r name version config install <<< "$manifest_tsv"
  # shellcheck disable=SC2086 # $expected is a word list
  printf '%s\n' $expected | grep -qxF -- "$name" || die "Unexpected package $name in $file"
  # The signed copy of a macOS or Windows CLI package replaces the unsigned one from the build.
  if cut -f1 "$list" | grep -qxF -- "$name"; then continue; fi
  case "$name:$file" in
    @opencode/cli-darwin-*:"$npm_dir"/* | @opencode/cli-windows-*:"$npm_dir"/*) die "$name is not signed" ;;
  esac
  [ "$version" = "$OPENCODE_VERSION" ] || die "$name has version $version, expected $OPENCODE_VERSION"
  [ "$config" = false ] || die "$name sets publishConfig beyond access"
  [ "$install" = false ] || [ "$name" = @opencode/cli ] || [ "$name" = @opencode/cli-node ] || die "$name has an install script"
  printf '%s\t%s\n' "$name" "$file" >> "$list"
done
for name in $expected; do cut -f1 "$list" | grep -qxF -- "$name" || die "Missing package $name"; done

# The CLI wrappers resolve their platform packages from postinstall, so they publish last.
packages=$(mktemp) || die "Failed to create temporary file"
wrappers=$(mktemp) || die "Failed to create temporary file"
grep -vP '^@opencode/cli(-node)?\t' "$list" > "$packages" || true
grep -P '^@opencode/cli(-node)?\t' "$list" > "$wrappers" || true
expected_non_wrappers=0
for name in $expected; do
  case "$name" in
    @opencode/cli|@opencode/cli-node) ;;
    *) expected_non_wrappers=$((expected_non_wrappers + 1)) ;;
  esac
done
[ "$expected_non_wrappers" -gt 0 ] || die "Expected at least one non-wrapper package"
while IFS=$'\t' read -r name file; do
  printf '%s\t%s\t%s\n' "$(size "$file")" "$name" "$file"
done < "$packages" | LC_ALL=C sort -rn -k1,1 | cut -f2- > "$packages.sorted"
mv "$packages.sorted" "$packages"
cat "$packages" "$wrappers"

# A clean directory and config, so nothing from an artifact can redirect the registry.
printf 'registry=https://registry.npmjs.org/\n' > "$RUNNER_TEMP/npmrc"
export NPM_CONFIG_USERCONFIG="$RUNNER_TEMP/npmrc"
cd "$(mktemp -d)"
flags=(--tag "$OPENCODE_NPM_TAG" --access public --ignore-scripts)
if dry_run; then flags+=(--dry-run); else flags+=(--provenance); fi

publish_one() {
  local name=$1 file=$2 work local_integrity remote_integrity
  work=$(mktemp -d) || die "Failed to create temporary directory for $name"
  local_integrity="sha512-$(openssl dgst -sha512 -binary "$file" | base64 | tr -d '\r\n')"
  (
    trap 'rm -rf "$work"' EXIT
    cd "$work"
    if ! dry_run && npm view --prefer-online "$name@$OPENCODE_VERSION" version > /dev/null 2>&1; then
      remote_integrity=$(npm view --prefer-online "$name@$OPENCODE_VERSION" dist.integrity 2>/dev/null | tr -d ' \t\r\n')
      [ -n "$remote_integrity" ] && [ "$remote_integrity" = "$local_integrity" ] ||
        die "$name@$OPENCODE_VERSION is already published with mismatched integrity (remote=${remote_integrity:-missing}, local=$local_integrity)"
      echo "already published $name@$OPENCODE_VERSION (integrity verified)"
      exit 0
    fi
    npm publish "$file" --cache "$work/cache" ${flags[@]+"${flags[@]}"}
  )
}

publish() {
  local -a pids=()
  local failed=false name file pid
  while IFS=$'\t' read -r name file; do
    [ -n "$name" ] || continue
    publish_one "$name" "$file" &
    pids+=("$!")
    if [ "${#pids[@]}" -ge 5 ]; then
      for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || failed=true; done
      pids=()
      [ "$failed" = false ] || die "npm publish failed"
    fi
  done < "$1"
  for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || failed=true; done
  [ "$failed" = false ] || die "npm publish failed"
}

# npm publish returns while the registry is still processing the version: a large platform tarball can take ten
# minutes to become available, and versions appear out of publish order. A wrapper published in that window makes
# its postinstall fail with ETARGET, and rolling the dist-tag back does not repair an install that already failed,
# so wait for every other package to resolve at this version before publishing the wrappers.
wait_for_registry() {
  if dry_run; then return; fi
  local -a pending=() next_pending=() pids=()
  local name _file attempt idx pid ok_dir
  while IFS=$'\t' read -r name _file; do
    [ -n "$name" ] && pending+=("$name")
  done < "$1"
  [ "${#pending[@]}" -gt 0 ] || die "Expected at least one non-wrapper package in $1"
  [ "${#pending[@]}" -eq "$expected_non_wrappers" ] || die "Expected $expected_non_wrappers non-wrapper package(s) in $1, found ${#pending[@]}"
  ok_dir=$(mktemp -d) || die "Failed to create temporary directory for registry polling"
  trap 'rm -rf "$ok_dir"' RETURN
  for attempt in $(seq 1 180); do
    rm -f "$ok_dir"/*
    pids=()
    for idx in "${!pending[@]}"; do
      name=${pending[$idx]}
      (
        if [ "$(npm view --prefer-online "$name@$OPENCODE_VERSION" version 2>/dev/null | tr -d ' \t\r\n')" = "$OPENCODE_VERSION" ]; then
          : > "$ok_dir/$idx"
        fi
      ) &
      pids+=("$!")
      if [ "${#pids[@]}" -ge 8 ]; then
        for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || true; done
        pids=()
      fi
    done
    for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || true; done
    next_pending=()
    for idx in "${!pending[@]}"; do
      if [ ! -f "$ok_dir/$idx" ]; then
        next_pending+=("${pending[$idx]}")
      fi
    done
    pending=(${next_pending[@]+"${next_pending[@]}"})
    if [ "${#pending[@]}" -eq 0 ]; then
      return 0
    fi
    if [ "$attempt" = 180 ]; then
      die "${pending[0]}@$OPENCODE_VERSION did not appear in the registry (${#pending[@]} remaining)"
    fi
    echo "waiting for ${#pending[@]} package(s): ${pending[0]}@$OPENCODE_VERSION"
    sleep 10
  done
}

publish "$packages"
wait_for_registry "$packages"
publish "$wrappers"

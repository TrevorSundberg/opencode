#!/usr/bin/env bash
# publish-github-release.sh <dir>...: attaches the CLI archives and desktop builds in the given artifact dirs, plus
# a SHA256SUMS, to the v<version> GitHub release with OPENCODE_RELEASE_NOTES. Immutable releases lock assets once
# published, so they go to a draft first. Re-running against an already-published immutable release verifies every
# staged asset filename, exact byte size, and byte-for-byte SHA256SUMS parity against the published release.
. "$(dirname "$0")/lib.sh"

assets=$(mktemp -d)
trap 'rm -rf "$assets" "$assets.md" "$assets.err" "$assets.remote"' EXIT
for dir in "$@"; do
  find "$dir" -maxdepth 1 -type f \( -name 'opencode-*.zip' -o -name 'opencode-*.tar.gz' -o -name 'opencode-desktop-*' \) \
    ! -name '*.tgz' ! -name '*.app.tar' ! -name '*.tar.zst' ! -name '*.ocpatch' -exec cp {} "$assets/" \;
done
(export LC_ALL=C; cd "$assets" && sha256 -- * > SHA256SUMS && cat SHA256SUMS)
printf '%s\n' "${OPENCODE_RELEASE_NOTES:-}" > "$assets.md"
if dry_run; then exit 0; fi

tag="v$OPENCODE_VERSION"
# Stable releases become GitHub's Latest release; pr builds never do.
latest=false
if [ "$OPENCODE_CHANNEL" = latest ]; then latest=true; fi

view_rc=0
release_json=$(gh release view "$tag" --json isDraft,assets 2>"$assets.err") || view_rc=$?
if [ "$view_rc" = 0 ]; then
  is_draft=$(jq -er 'if (.isDraft | type) == "boolean" then (.isDraft | tostring) else error("missing isDraft") end' <<< "$release_json" | tr -d '\r') ||
    die "Could not parse release state for $tag"
  if [ "$is_draft" = false ]; then
    expected=$(
      shopt -s nullglob
      for f in "$assets"/*; do
        [ -f "$f" ] || continue
        jq -n --arg name "$(basename "$f")" --argjson size "$(size "$f")" '{name: $name, size: $size}'
      done | jq -cs '.'
    )
    mismatch=$(jq -r --argjson expected "$expected" '
      if (.assets | type) != "array" then "malformed .assets"
      elif (.assets | all(type == "object" and (.name | type) == "string" and (.size | type) == "number") | not) then "malformed .assets entry"
      elif ($expected | length) <= 1 then "no staged release assets"
      elif ($expected | map(.name) | index("SHA256SUMS")) == null then "missing local SHA256SUMS"
      elif (.assets | map(.name) | index("SHA256SUMS")) == null then "missing remote SHA256SUMS"
      else
        (.assets | map({key: .name, value: .size}) | from_entries) as $remote
        | [ $expected[] | . as $e |
            if ($remote | has($e.name) | not) then "missing:\($e.name)"
            elif $remote[$e.name] != $e.size then "size:\($e.name)(remote=\($remote[$e.name]),local=\($e.size))"
            else empty end
          ] | join(", ")
      end
    ' <<< "$release_json" | tr -d '\r') || die "Could not verify assets on published release $tag"
    [ -z "$mismatch" ] || die "Published immutable GitHub release $tag does not match staged assets: $mismatch"
    remote_dir="$assets.remote"
    mkdir -p "$remote_dir"
    gh release download "$tag" --pattern SHA256SUMS --dir "$remote_dir" ||
      die "Could not download published SHA256SUMS for $tag"
    [ -f "$remote_dir/SHA256SUMS" ] && cmp -s "$assets/SHA256SUMS" "$remote_dir/SHA256SUMS" ||
      die "Published SHA256SUMS for $tag does not match staged assets"
    echo "already published immutable GitHub release $tag (all assets and SHA256SUMS verified)"
    exit 0
  fi
else
  view_err=$(cat "$assets.err" 2>/dev/null || true)
  if (shopt -s nocasematch; [[ "$view_err $release_json" == *"release not found"* || "$view_err $release_json" == *"http 404"* ]]); then
    gh release create "$tag" --draft --verify-tag --latest=false --title "$tag" --notes-file "$assets.md"
  else
    die "Could not inspect GitHub release $tag (exit $view_rc): ${view_err:-$release_json}"
  fi
fi
gh release upload "$tag" "$assets"/* --clobber
gh release edit "$tag" --draft=false --latest="$latest"

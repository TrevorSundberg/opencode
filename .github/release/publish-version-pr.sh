#!/usr/bin/env bash
# publish-version-pr.sh <sha>: opens the pull request that brings the release commit (versions and changelog) back to dev.
# Pushing to dev is blocked by rulesets, so this never merges.
. "$(dirname "$0")/lib.sh"

sha=${1:-}
[ -n "$sha" ] || die "Missing release commit SHA"
branch="release-v$OPENCODE_VERSION"
err_file=$(mktemp)
trap 'rm -f "$err_file"' EXIT

ref_rc=0
ref_json=$(gh api "repos/$GH_REPO/git/ref/heads/$branch" 2>"$err_file") || ref_rc=$?
if [ "$ref_rc" = 0 ]; then
  got_sha=$(jq -er '.object.sha | select(type == "string" and length > 0)' <<< "$ref_json" | tr -d '\r') ||
    die "Could not parse SHA for existing branch $branch"
  [ "$got_sha" = "$sha" ] || die "Branch $branch already exists at $got_sha (expected $sha)"
else
  ref_err=$(cat "$err_file" 2>/dev/null || true)
  if (shopt -s nocasematch; [[ "$ref_err $ref_json" == *"http 404"* ]]) ||
    jq -e '.status == "404" or .status == 404' <<< "$ref_json" > /dev/null 2>&1; then
    gh api "repos/$GH_REPO/git/refs" -f "ref=refs/heads/$branch" -f "sha=$sha" > /dev/null
  else
    die "Could not inspect branch $branch (exit $ref_rc): ${ref_err:-$ref_json}"
  fi
fi

existing=$(gh api "repos/$GH_REPO/pulls?state=all&base=dev&head=${GH_REPO%%/*}:$branch" \
  --jq '[.[] | select(.state == "open" or .merged_at != null)] | length' | tr -d '\r')
case "$existing" in
  ''|*[!0123456789]*) die "Unexpected response listing version PRs for $branch: $existing" ;;
esac
if [ "$existing" -ge 1 ]; then
  echo "already exists: open or merged version PR for $branch"
  exit 0
fi
body="Brings the versions and changelog of the published \`v$OPENCODE_VERSION\` release back to \`dev\`. The \`v$OPENCODE_VERSION\` tag points at this commit."
gh pr create --repo "$GH_REPO" --base dev --head "$branch" --title "chore(release): v$OPENCODE_VERSION" --body "$body"

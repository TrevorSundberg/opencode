#!/usr/bin/env bash
# plan-release.sh: decides version, channel, target and npm dist-tag from the event, ref and dispatch inputs
# (INPUT_BUMP, INPUT_VERSION, INPUT_STAGING_PERCENTAGE, INPUT_DRY_RUN, INPUT_TARGET) only, and writes them to $GITHUB_OUTPUT.
# Nothing here reads repository files.
#
#   schedule or dispatch on dev                        -> dev      0.0.0-dev-<run>   npm tag dev, target all|cli|desktop
#   dispatch on dev with bump/version + release_notes  -> latest   x.y.z             npm tag latest, desktop, releasers only (target=all)
#   dispatch on dev with version + staging_percentage  -> latest   x.y.z             set_staging=true (no builds; updates rollout on live latest row)
#   pull_request or dispatch with dry_run=true         -> pr       0.0.0-pr-<run>    target all|cli|desktop, dry run (no release env)
#
# Stable releases are limited to the GitHub logins listed in lib.sh:check_releaser (case-insensitive).
. "$(dirname "$0")/lib.sh"

raw_bump=${INPUT_BUMP:-}
raw_bump=${raw_bump//[[:space:]]/}
[ "$raw_bump" != none ] || raw_bump=""
case "$raw_bump" in
  "" | major | minor | patch) ;;
  *) die "Invalid bump: $raw_bump (expected none, major, minor, or patch)" ;;
esac

raw_target=${INPUT_TARGET:-all}
raw_target=${raw_target//[[:space:]]/}
[ -n "$raw_target" ] || raw_target=all
case "$raw_target" in
  all | cli | desktop) ;;
  *) die "Invalid target: $raw_target (expected all, cli, or desktop)" ;;
esac

raw_staging=${INPUT_STAGING_PERCENTAGE:-}
raw_staging=${raw_staging//[[:space:]]/}
staging_percentage=${raw_staging:-100}
[[ "$staging_percentage" =~ ^([0-9]|[1-9][0-9]|100)$ ]] ||
  die "Invalid staging_percentage: $staging_percentage (expected integer 0..100)"
raw_notes=${INPUT_RELEASE_NOTES:-}
npm_registry=${OPENCODE_NPM_REGISTRY_URL:-https://registry.npmjs.org}

# Staging dial: dispatch on dev with version + staging_percentage and empty bump/release_notes.
# Validates only dispatch intent, releaser permissions, and value formats here; live feed verification runs under the publish lock.
if [ "$GITHUB_EVENT_NAME" = workflow_dispatch ] && [ "$GITHUB_REF" = refs/heads/dev ] &&
  [ "${INPUT_DRY_RUN:-false}" != true ] && [ -n "${INPUT_VERSION:-}" ] && [ -n "$raw_staging" ] &&
  [ -z "$raw_bump" ] && [ -z "${raw_notes//[[:space:]]/}" ]; then
  check_releaser
  [ "$raw_target" = all ] || die "target=$raw_target cannot be combined with set-staging"
  version=$INPUT_VERSION
  if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || [[ "$version" == 0.0.0-* ]]; then
    die "Invalid release version: $version"
  fi
  {
    echo "version=$version"
    echo "channel=latest"
    echo "npm_tag=latest"
    echo "target=all"
    echo "dry_run=false"
    echo "cli=false"
    echo "desktop=false"
    echo "node=false"
    echo "release=false"
    echo "staging_percentage=$staging_percentage"
    echo "set_staging=true"
  } | tee -a "$GITHUB_OUTPUT"
  exit 0
fi

versioned=false
if [ -n "$raw_bump" ] || [ -n "${INPUT_VERSION:-}" ]; then versioned=true; fi
if [ "$GITHUB_EVENT_NAME" = workflow_dispatch ] && [ "${INPUT_DRY_RUN:-false}" = true ]; then
  channel="pr"
else
  case "$GITHUB_EVENT_NAME:$GITHUB_REF:$versioned" in
    schedule:refs/heads/dev:false | workflow_dispatch:refs/heads/dev:false) channel="dev" ;;
    workflow_dispatch:refs/heads/dev:true) channel="latest" ;;
    pull_request:*:false) channel="pr" ;;
    *) die "$GITHUB_EVENT_NAME on $GITHUB_REF cannot publish (versioned: $versioned)" ;;
  esac
fi

if [ "$channel" != latest ] && [ "$staging_percentage" != 100 ]; then
  die "staging_percentage is only supported on latest releases"
fi

if [ "$channel" = latest ]; then
  [ "$raw_target" = all ] || die "Stable releases require target=all (got $raw_target)"
  [ -n "${raw_notes//[[:space:]]/}" ] || die "Stable releases need release notes; generate them with ./script/release.ts --print"
  check_releaser
fi

if [ "$channel" = latest ] && [ -n "${INPUT_VERSION:-}" ]; then
  version=$INPUT_VERSION
elif [ "$channel" = latest ]; then
  current=$(curl -fsS "$npm_registry/-/package/@opencode%2fcli/dist-tags" | jq -r .latest | tr -d '\r')
  [[ "$current" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || die "Unexpected latest version: $current"
  major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} patch=${BASH_REMATCH[3]}
  case "$raw_bump" in
    major) version="$((major + 1)).0.0" ;;
    minor) version="$major.$((minor + 1)).0" ;;
    *) version="$major.$minor.$((patch + 1))" ;;
  esac
  if [ "$major" -lt 2 ]; then version=2.0.0; fi
else
  version="0.0.0-$channel-$GITHUB_RUN_NUMBER"
  if [ "$GITHUB_RUN_ATTEMPT" != 1 ]; then version="$version.$GITHUB_RUN_ATTEMPT"; fi
fi

if [ "$channel" = latest ]; then
  if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || [[ "$version" == 0.0.0-* ]]; then
    die "Invalid release version: $version"
  fi
  expected_pkgs=$(npm_expected_packages latest)
  pids=()
  failed=false
  for pkg in $expected_pkgs; do
    (
      enc=${pkg/\//%2f}
      status=$(fetch_url "$npm_registry/$enc/$version" /dev/null)
      [ "$status" != 200 ] || die "$pkg@$version is already published"
      [ "$status" = 404 ] || die "Could not check $pkg@$version on $npm_registry (HTTP $status)"
    ) &
    pids+=("$!")
    if [ "${#pids[@]}" -ge 8 ]; then
      for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || failed=true; done
      pids=()
      [ "$failed" = false ] || exit 1
    fi
  done
  for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || failed=true; done
  [ "$failed" = false ] || exit 1
fi

# What each channel + target builds and publishes.
case "$channel:$raw_target" in
  latest:all)  npm_tag=latest cli=true  desktop=true  node=false release=true ;;
  dev:all)     npm_tag=dev    cli=true  desktop=true  node=true  release=false ;;
  dev:cli)     npm_tag=dev    cli=true  desktop=false node=true  release=false ;;
  dev:desktop) npm_tag=dev    cli=false desktop=true  node=false release=false ;;
  pr:all)      npm_tag=pr     cli=true  desktop=true  node=true  release=true ;;
  pr:cli)      npm_tag=pr     cli=true  desktop=false node=true  release=false ;;
  pr:desktop)  npm_tag=pr     cli=false desktop=true  node=false release=false ;;
  *) die "Unsupported channel/target: $channel:$raw_target" ;;
esac
dry_run=false
if [ "$channel" = pr ]; then dry_run=true; fi

{
  echo "version=$version"
  echo "channel=$channel"
  echo "npm_tag=$npm_tag"
  echo "target=$raw_target"
  echo "dry_run=$dry_run"
  echo "cli=$cli"
  echo "desktop=$desktop"
  echo "node=$node"
  echo "release=$release"
  echo "staging_percentage=$staging_percentage"
  echo "set_staging=false"
} | tee -a "$GITHUB_OUTPUT"

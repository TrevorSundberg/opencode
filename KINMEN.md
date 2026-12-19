# Kinmen's OpenCode

This fork is Kinmen Cloud's own OpenCode. Fixes and changes that Kinmen needs go here, in OpenCode itself.

- Branch `kinmen/1.19` starts at upstream `v1.19.6`, the version Kinmen OpenCode (npm `kinmen-opencode`) runs.
- A tag `kinmen-<OpenCode version>-<build>`, for example `kinmen-1.19.6-1`, is built by the `opencode-release` job on Kinmen's Jenkins (kinmen-cloud `agents/builds/README.md`, "Fork releases"). It builds the Linux x64 and Windows x64 binaries and publishes them as a release of that tag. No GitHub workflow runs here.
- Each release asset is one gzipped binary. `SHA256SUMS` lists each unpacked binary's checksum.
- kinmen-opencode pins the tag and checksums in `agents/cli/release.json` (kinmen-cloud). It checks a download against them before it runs it.
- Other platforms keep the published `opencode-ai` package.
- Upstream's own workflows were removed: they publish upstream's packages, deploy upstream's site and manage upstream's issues.

## Changes from upstream

- `kinmen-1.19.6-2`: the sidebar footer, also shown beside the prompt, splits the session's folder at the last `/` or `\`. Upstream split only at `/`, so on Windows it showed `/C:\…`, and it showed the home folder as `/~` everywhere.

# Releasing

The version is written in one place: `Apptor.sdkVersion` in `Sources/ApptorPush/Version.swift`. The SDK sends it as `sdkVersion`, `ApptorPush.podspec` reads it, and the release workflow refuses a tag that does not match it.

## Cut a release

1. On `main`, set `sdkVersion` in `Sources/ApptorPush/Version.swift` to the new version (semver, e.g. `0.2.0`).
2. In `CHANGELOG.md`, turn `## <version> (unreleased)` into `## <version> (YYYY-MM-DD)`. The workflow fails while the heading still says "unreleased".
3. Run the tests (`./scripts/test.sh` and the `xcodebuild test` command in CI), commit, and merge to `main`.
4. Tag the merge commit and push the tag:
   ```sh
   git tag v0.2.0 && git push origin v0.2.0
   ```
5. `.github/workflows/release.yml` then checks the tag against `sdkVersion` and the CHANGELOG, runs `swift test` and the iOS simulator tests, creates the GitHub Release with the CHANGELOG section as its notes (0.x versions are marked pre-release), and pushes the podspec to CocoaPods trunk if `COCOAPODS_TRUNK_TOKEN` is set.

To re-run a release for an existing tag, dispatch the workflow manually with that tag. Never move or delete a published tag: SwiftPM caches resolved revisions, so consumers would see two different commits under one version. Ship a new patch version instead.

## Secrets

| Secret | Needed for | Notes |
|--------|------------|-------|
| `GITHUB_TOKEN` | the GitHub Release | Provided by Actions (`contents: write`). |
| `COCOAPODS_TRUNK_TOKEN` | `pod trunk push` | Optional; without it the CocoaPods step is skipped. Get it with `pod trunk register <email> 'Apptor'` on a machine, then copy the token from `~/.netrc` (`trunk.cocoapods.org`). The first push claims the `ApptorPush` pod name for that account. |

## Before the first release (human decisions)

- **The repository must be public** for SPM consumers to resolve it without GitHub credentials, and for CocoaPods (`pod trunk push` and `pod install` clone the tag anonymously). Making it public is a decision for a person, not this workflow.
- The per-environment URLs in `Sources/ApptorPush/Internal/Endpoints.swift` must be final.
- Check that the `ApptorPush` name is free on CocoaPods trunk before claiming it.

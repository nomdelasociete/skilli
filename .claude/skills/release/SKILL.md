---
name: release
description: Release skil.li to users — Developer ID build, notarization, GitHub release, Sparkle update feed, Homebrew cask. Use when asked to release, publish or ship a new version.
---

# Release skil.li

How a release is built and why: AGENTS.md → Releases. This is the run.

## 1. Ready

- On `main`, clean, equal to `origin/main` (`git status -sb` says `## main...origin/main` and nothing else).
- Everything the release should carry is merged, and its mini self-tests passed when it merged.
- Version: nothing to commit. The run's `bump` raises the newest release tag: `patch` for fixes, `minor` for new features (`script/release/version.sh patch` prints what it will be). `project.yml`'s `MARKETING_VERSION` is only a floor, raised in a pull request to jump (1.0.0). The build number takes care of itself (commit count + 900).

Done when all three hold.

## 2. Publish

The maintainer starts `.woodpecker/release.yml` by hand on https://ci.nomdelasociete.dev: event manual, branch `main`, env `BUMP=patch` or `BUMP=minor`. A `darwin/arm64` agent with Xcode 27.1 must be registered. Woodpecker has no GitHub environment approval, so the run starts at once.

The "Release skil.li" skillie (`script/release/release.skilli`) still calls GitHub `workflow_dispatch` on `release.yml` and the GitHub `release` environment. That workflow file is gone. The skillie does not start this release.

`script/release/ci-secrets.sh` still writes GitHub environment secrets and variables. Woodpecker does not read them. Create these Woodpecker secrets before a release: `DEVELOPER_ID_P12`, `DEVELOPER_ID_P12_PASSWORD`, `NOTARY_API_KEY`, `SPARKLE_ED_PRIVATE_KEY`, `HOMEBREW_TAP_TOKEN`, `SKILLI_KLIPY_KEY`, `GH_TOKEN`, `SKILLI_SPARKLE_PUBLIC_ED_KEY`, `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`.

A critical release (a security fix, a fix users must not stay without), only when the maintainer asks for one: set `CRITICAL=true`. Sparkle then shows it at once to every older build, even with automatic updates on, and it cannot be skipped; later releases stay critical for builds below it.

About 15 minutes: archive, two notarizations, the signed feed, the GitHub release, the cask. Done when the Woodpecker run is green and its log ends with `Published skil.li <version> (<build>)`.

- Secrets missing: create the Woodpecker secrets listed above. `ci-secrets.sh` does not fill them; its header says where each file comes from.
- "The feed already has build N" (before the build, within a minute): nothing new was committed since the last release; commit, then run it again.
- "No Developer ID Application identity": `DEVELOPER_ID_P12` or its password is wrong; the maintainer runs `ci-secrets.sh` again.
- A notarization `Invalid`: the log's submission id, then `xcrun notarytool log <id> --key <.p8> --key-id <id> --issuer <issuer>` on a Mac that has the key, or the keychain profile `dsmn-notary`; fix, commit, run again.
- "Upload failed 3 times": the draft release waits on GitHub, unseen; run it again, it uploads to that draft and publishes it.
- "No Klipy key": `SKILLI_KLIPY_KEY` is missing from the environment, and on a Mac from `SKILLI_KLIPY_KEY_APP` or its `daily` skil.li; the build stops (a release without it finds only GIFs on the Mac, as 0.3.2 did). `ci-secrets.sh … --klipy` asks for it; on a Mac, `SKILLI_KLIPY_KEY_APP=<an earlier release's Skilli.app>`.
- No `darwin/arm64` agent, or Woodpecker unavailable: `./script/release/publish.sh patch` (or `minor`) from a clean main on a Mac still works, every credential from the login keychain (as before 2026-10-19) except the Klipy key, taken from that Mac's own `daily` skil.li; only with the maintainer's go-ahead.

## 3. Check what users get

- `curl -sI https://skil.li/download` → `302` to the new release's `skil.li.dmg`; `curl -sL https://skil.li/appcast.xml` holds `<sparkle:version><build></sparkle:version>`, and `<sparkle:criticalUpdate` exactly when this release or one before it was critical.
- On the Mac mini, under its lock (AGENTS.md → Where tests run): `brew update`, `brew install --cask nomdelasociete/tap/skilli` (or `upgrade`), `spctl -a -vv --type execute /Applications/Skilli.app` says `source=Notarized Developer ID`, the app opens. Then `brew uninstall --cask skilli` and reopen `~/skilli-selftest/Skilli.app`: the mini's test app shares the bundle ID.
- `brew audit --cask --online nomdelasociete/tap/skilli` over SSH: unset `HTTPS_PROXY`/`HTTP_PROXY` for it (the session's proxy adds responses Homebrew counts as redirects).

Done when every check passed on the new build.

## 4. Tell the maintainer

The version and build, the release link (`https://github.com/nomdelasociete/skilli/releases/tag/v<version>-<build>`), and what changed for users. His own Mac runs the development build (no updater): deploy it as usual, separately.

# Releasing

<!-- KEEP IN SYNC: this file is the same in pipecat-ai/pipecat-client-ios and in each pipecat-ai/pipecat-client-ios-* transport; apply fixes to every copy. -->

The Pipecat iOS client, [pipecat-client-ios](https://github.com/pipecat-ai/pipecat-client-ios), and its transports, such as [pipecat-client-ios-daily](https://github.com/pipecat-ai/pipecat-client-ios-daily) and [pipecat-client-ios-small-webrtc](https://github.com/pipecat-ai/pipecat-client-ios-small-webrtc), release with [release-please](https://github.com/googleapis/release-please), as Pipecat's web SDKs do: it keeps a pull request with the next release, and merging it publishes the release. They're distributed with Swift Package Manager, which reads a release from its git tag. They're no longer published to CocoaPods: 1.3.0 is the last version there.

## In short

1. Commits follow [Conventional Commits](https://www.conventionalcommits.org): `feat:` for a feature, `fix:` for a fix, `chore:`, `docs:`, `test:` and others for the rest.
2. Each pull request that changes what apps see adds a line under `# Unreleased` in `CHANGELOG.md`.
3. release-please keeps a pull request titled "chore: release <version>" open, with the next version.
4. Merging it tags the version and publishes its GitHub release, with its changelog entry as the notes.
5. In a transport, a new client release opens a pull request moving the transport to it, within the hour. Merging that brings the client into the transport's release.

Build and test a release on a Mac before merging it: [CI can't](#before-merging-a-release).

## Recording a change

**The commit** says what kind of change it is, which decides the next version:

| Commit | Example | Release |
|---|---|---|
| `feat:` | `feat: add sendDTMF` | minor: 1.4.0 → 1.5.0 |
| `fix:`, `perf:` | `fix: crash while connecting` | patch: 1.4.0 → 1.4.1 |
| `feat!:`, or a `BREAKING CHANGE:` footer | `feat!: remove onLocalAudioLevel` | major: 1.4.0 → 2.0.0 |
| `chore:`, `docs:`, `test:`, `refactor:`, `ci:`, `build:`, `style:` | `docs: explain sendFile` | none by itself |

A pull request needs at least one Conventional Commit, which CI checks. Pull requests merge with merge commits, so release-please reads each commit: give a commit that changes what apps see its type.

**The changelog** says what changed, for app developers. Add a line to the `# Unreleased` entry at the top of `CHANGELOG.md`, under the section it belongs to, creating the entry or the section when missing:

```markdown
# Unreleased

### Added

- Added `sendDTMF(dtmf:)`, which sends DTMF keypresses such as `"123#"`.

### Fixed

- Fixed a crash while connecting.
```

The sections are `### Added`, `### Changed`, `### Deprecated`, `### Removed` and `### Fixed`, in that order. A breaking change is marked ⚠️ and says what an app changes.

CI fails a pull request that changes `Sources/` without changing `CHANGELOG.md`. When a change isn't one apps see, such as a refactor, add the `no-changelog` label to the pull request instead.

## The release pull request

On each push to `main`, the **Release Please** workflow opens or updates the release pull request, from the `release-please--branches--main` branch, labeled `autorelease: pending`:

- release-please chooses the version from the commits since the last release, and sets it in `.release-please-manifest.json`, `version.txt`, the README's `.package(url: ..., from: "<version>")`, between its `x-release-please` comments, and, in the client, `PipecatClient.libraryVersion`, marked `x-release-please-version`.
- Its curate job then dates the `# Unreleased` entry as `# <version> — <date>`, with `scripts/release.py curate`, and makes that entry the pull request's notes, which the GitHub release publishes. Without an `# Unreleased` entry, the notes release-please generated from the commits become the changelog's entry.

release-please rebuilds the pull request from `main` on each run, so don't change its branch: change `main`, and the pull request follows. When there's nothing to release, there's no release pull request.

### Choosing the version

The commits choose it. To release another version, such as a major one without a breaking change, add a commit to `main` with a `Release-As:` footer:

```bash
git commit --allow-empty -m "chore: release 2.0.0" -m "Release-As: 2.0.0"
```

### CI on it

GitHub doesn't run workflows on a pull request a workflow opened, so the curate job starts **CI** on the release branch itself. Its checks show on the pull request. To run them again, run the CI workflow from the Actions tab on the release branch.

## Before merging a release

CI doesn't build or test the packages: it has no macOS runner for these iOS packages, and XCTest hangs on Linux. So build and test a release on a Mac before merging it.

The quickest way is the **`/verify-release`** skill in Claude Code, run in the repository being released. It checks the release pull request out in a temporary worktree, leaving yours alone, builds and tests it, explains a failure, and when everything passes, comments on the pull request with what ran and on which commit, once you agree.

Without Claude, run the same check on the release branch:

```bash
git fetch origin release-please--branches--main && git checkout FETCH_HEAD
python3 scripts/release.py verify
```

`verify` builds the package for an available iPhone simulator and runs its tests, or only builds SmallWebRTC, which has none. It prints the errors, the failed tests and the totals.

### The transports against a client release

A transport first builds against a new client when its Follow Client pull request does, after the client is released. When the client changed the `Transport` protocol, that's too late to fix the client. So verify the client's release pull request with each transport too, before merging it. `/verify-release` does this on its own; by hand, in each transport, on its `main`:

```bash
python3 scripts/release.py verify --client ../pipecat-client-ios   # a checkout of the client's release branch
```

`--client` builds the transport against that client checkout instead of the released one. It changes `Package.swift` for the build, and restores it after.

### With a bot

For a release that changes what the transports do, also connect to a bot with each transport, such as with the Pipecat Playground app.

## Publishing

Merging the release pull request makes release-please, on that push to `main`, tag the merge commit with the version, such as `1.4.0`, and publish its GitHub release, with the version's changelog entry as its notes. Apps then get the version from Swift Package Manager.

## Releasing the transports after the client

Each transport's **Follow Client** workflow runs every hour. When the client has a release newer than the one the transport's `Package.swift` requires, it opens a pull request titled "fix(deps): update PipecatClientIOS to <version>", from a `deps/pipecat-client-ios-<version>` branch. It moves `Package.swift` to the client, pins the client's tag in `Package.resolved`, and adds a line under `# Unreleased`.

A transport keeps the client's major and minor version: when the client is ahead of the transport, the commit has a `Release-As:` footer with the client's version, which the transport's release takes.

| The transport is at | What's merged | Release |
|---|---|---|
| 1.4.0 | A fix | 1.4.1, still on client 1.4.0 |
| 1.4.0 | A feature | 1.5.0 |
| 1.4.1 | Client 1.5.0 | 1.5.0 |
| 1.4.1 | Client 1.5.0 and a fix | 1.5.0, with both |

So releasing the client and its transports is:

1. Verify the client's release pull request, with each transport, and merge it. The client's version is tagged and published.
2. Within the hour, each transport has a Follow Client pull request. To start one sooner, run the transport's Follow Client workflow from its Actions tab.
3. Verify and merge it. The transport's release pull request then has the new client.
4. Verify and merge the transport's release pull request.

A change only to a transport releases on its own, without the client, the same way as any other change.

## The pieces

The same in every repository, kept in sync:

| File | Does |
|---|---|
| `.github/workflows/release-please.yml` | Runs release-please, and curates its release pull request's changelog and notes. |
| `scripts/release.py` | The release helpers: `curate`, `check`, `verify`, and the transports' client updates. Run it with `python3 scripts/release.py --help`. |
| `.claude/skills/verify-release/SKILL.md` | The `/verify-release` skill, which builds and tests a release. |
| `RELEASE.md` | This document. |

And in each repository:

| File | Does |
|---|---|
| `release-please-config.json`, `.release-please-manifest.json`, `version.txt` | release-please's configuration, and the released version. |
| `.github/workflows/follow-client.yml` | In a transport: the pull request moving it to a new client release. |
| `.github/workflows/ci.yml` | On each pull request: a Conventional Commit, `release.py check`, the changelog check, and in the client `rtvi_protocol.py check`. No Swift: the packages are built and tested locally. |
| `.github/dependabot.yml` | Weekly updates of the actions the workflows use, which they pin by commit. |

`release.py` runs on macOS's own `python3`, with no dependencies:

```bash
python3 scripts/release.py check                 # fails when the version differs between files
python3 scripts/release.py notes 1.4.0           # a version's changelog entry
python3 scripts/release.py verify                # on a Mac: build and test for iOS (add --client <path> in a transport)
python3 scripts/release.py client-update         # in a transport: a newer client release, or nothing
```

## Setting up a repository

1. Copy `.github/workflows/release-please.yml`, `scripts/release.py`, `.claude/skills/verify-release/`, `.github/dependabot.yml` and `RELEASE.md` from another of the repositories, and, in a transport, `.github/workflows/follow-client.yml`.
2. Write its `release-please-config.json`, `.release-please-manifest.json` with the released version, `version.txt`, the `x-release-please` comments around the README's version, and its `.github/workflows/ci.yml`.
3. Under **Settings → Actions → General**, turn on **Allow GitHub Actions to create and approve pull requests**.
4. Create the `no-changelog` label. release-please creates its `autorelease:` labels itself.

## When something goes wrong

- **No release pull request:** no commit since the last release is a `feat:`, `fix:` or other type that releases. Add a `Release-As:` commit to release anyway.
- **The release pull request's changelog isn't dated:** the Release Please workflow's curate job failed; its log says why, often `release.py check`. Fix `main`, or run the workflow from the Actions tab.
- **A merged release wasn't published:** the Release Please workflow's release-please step failed on the push of the merge; run the workflow from the Actions tab.
- **A transport didn't get a Follow Client pull request:** the client's release must be tagged and its changelog entry on its `main`. Run the transport's Follow Client workflow from the Actions tab to see why.

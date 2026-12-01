# Releasing

<!-- KEEP IN SYNC: this file is the same in pipecat-ai/pipecat-client-ios and in each pipecat-ai/pipecat-client-ios-* transport; apply fixes to every copy. -->

The Pipecat iOS client, [pipecat-client-ios](https://github.com/pipecat-ai/pipecat-client-ios), and its transports, such as [pipecat-client-ios-daily](https://github.com/pipecat-ai/pipecat-client-ios-daily) and [pipecat-client-ios-small-webrtc](https://github.com/pipecat-ai/pipecat-client-ios-small-webrtc), release the same way: GitHub Actions prepares each release as a pull request, and merging it publishes the release. They're distributed with Swift Package Manager, which reads a release from its git tag. They're no longer published to CocoaPods: 1.3.0 is the last version there.

## In short

1. Each pull request that changes what apps see adds a line under `# Unreleased` in `CHANGELOG.md`.
2. The **Release** workflow keeps a pull request from the `release/next` branch, titled "Preparing <package> for the <version> release.", with those changes as the next version.
3. Merging that pull request tags the version and publishes its GitHub release, with its changelog entry as the notes.
4. In a transport, a new client release opens or updates the transport's release pull request within the hour.

Before merging a release pull request, [build and test it locally](#before-merging-a-release).

## Recording a change

Add a line to the `# Unreleased` entry at the top of `CHANGELOG.md`, under the section it belongs to, creating the entry or the section when missing:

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

On each push to `main`, the Release workflow rebuilds the `release/next` branch from `main` and opens or updates its pull request. It holds the edits a release makes, which `scripts/release.py prepare` does:

- `# Unreleased` becomes `# <version> — <date>`.
- The README's `.package(url: ..., from: "<version>")` takes the version.
- In the client, `PipecatClient.libraryVersion` takes the version.
- In a transport picking up a new client, `Package.swift` depends on it, `Package.resolved` pins its tag's commit, and the entry notes "Updated the `PipecatClientIOS` dependency to [<version>](...)" under `### Changed`.

The pull request's description shows the release notes. The release is dated the day its pull request last changed: a new date alone doesn't update it, so that a verified pull request stays verified.

When there's nothing to release, no `# Unreleased` changes and no newer client, there's no release pull request.

### Its version

`scripts/release.py next` chooses it from the newest released version:

- Any change under Added, Changed, Deprecated or Removed makes a **minor** release: 1.4.0 → 1.5.0.
- Only fixes make a **patch** release: 1.4.0 → 1.4.1.
- In a transport picking up a new client, the release is **at least the client's version**, so a transport keeps the client's major and minor version.

| The transport is at | What's waiting | Release |
|---|---|---|
| 1.4.0 | A fix | 1.4.1, still on client 1.4.0 |
| 1.4.0 | A new feature | 1.5.0 |
| 1.4.1 | Client 1.5.0 | 1.5.0 |
| 1.4.1 | Client 1.5.0 and a fix | 1.5.0, with both |

The workflow never makes a major release on its own.

### Changing it by hand

The workflow rebuilds the pull request on each run, so add the **`release:manual`** label to it first: the workflow then leaves it alone. Then change the branch, such as to release another version:

```bash
git fetch origin && git checkout release/next && git reset --hard origin/main
python3 scripts/release.py prepare 2.0.0            # a transport picking up a client: add --client 2.0.0
git commit -am "Preparing <package> for the 2.0.0 release."
git push -f origin release/next
```

Remove the label to hand the pull request back to the workflow.

### CI on it

GitHub doesn't run workflows on a pull request that a workflow opened, so the Release workflow starts **CI** on the `release/next` branch itself, each time it pushes. Its checks show on the pull request. To run them again, run the CI workflow from the Actions tab on `release/next`.

## Before merging a release

CI doesn't build or test the packages: it has no macOS runner for these iOS packages, and XCTest hangs on Linux. So build and test the release pull request on a Mac before merging it, and tick the checkbox its description has for it.

The quickest way is the **`/verify-release`** skill in Claude Code, run in the repository being released. It checks the open `release/next` pull request out in a temporary worktree, leaving yours alone, builds and tests it, explains a failure, and when everything passes, ticks the checkbox and comments with what ran, once you agree.

Without Claude, run the same check on the release branch:

```bash
git fetch origin && git checkout origin/release/next
python3 scripts/release.py verify
```

`verify` builds the package for an available iPhone simulator and runs its tests, or only builds SmallWebRTC, which has none. It prints the errors, the failed tests and the totals.

### The transports against a client release

A transport's release pull request that picks up a new client is the first to build the transport against it, after the client is released. When the client changed the `Transport` protocol, that's too late to fix the client. So verify the client's release pull request with each transport too, before merging it. `/verify-release` does this on its own; by hand, in each transport, on its `main`:

```bash
python3 scripts/release.py verify --client ../pipecat-client-ios   # a checkout of the client's release branch
```

`--client` builds the transport against that client checkout instead of the released one. It changes `Package.swift` for the build, and restores it after.

### With a bot

For a release that changes what the transports do, also connect to a bot with each transport, such as with the Pipecat Playground app.

## Publishing

When a push to `main` brings a changelog version that has no tag yet, which is what merging the release pull request does, the Release workflow:

1. Checks that the version is the same in the changelog, the README and, in the client, `libraryVersion`.
2. Tags the merge commit with the version, such as `1.4.0`.
3. Publishes the GitHub release, with the version's changelog entry as its notes.

Apps then get the version from Swift Package Manager.

## Releasing the transports after the client

Each transport's Release workflow also runs every hour. When the client has a release newer than the one the transport's `Package.swift` requires, it adds the client to the transport's release pull request, together with any of the transport's own `# Unreleased` changes. So releasing the client and its transports is:

1. Merge the client's release pull request. The client's version is tagged and published.
2. Within the hour, each transport has a release pull request depending on the new client. To start one sooner, run the transport's Release workflow from its Actions tab.
3. Review and merge each. A change a transport needs for the release goes to its `main` first, as a pull request with its changelog line; the release pull request then includes it.

A change only to a transport releases on its own, without the client, the same way as any other change.

## The pieces

The same in every repository, kept in sync:

| File | Does |
|---|---|
| `scripts/release.py` | Chooses, prepares and checks a release. Run it with `python3 scripts/release.py --help`. |
| `.github/workflows/release.yml` | Keeps the release pull request, and tags and publishes each new version. |
| `RELEASE.md` | This document. |
| `.claude/skills/verify-release/SKILL.md` | The `/verify-release` skill, which builds and tests a release pull request. |

And in each repository:

| File | Does |
|---|---|
| `.github/workflows/ci.yml` | On each pull request: `release.py check` and the changelog check, and in the client `rtvi_protocol.py check`. No Swift: the packages are built and tested locally. |
| `.github/dependabot.yml` | Weekly updates of the actions the workflows use, which they pin by commit. |

`release.py` runs on macOS's own `python3`, with no dependencies:

```bash
python3 scripts/release.py next                  # the next release's version, or nothing
python3 scripts/release.py client-update         # in a transport: a newer client release, or nothing
python3 scripts/release.py prepare 1.5.0         # the release's edits, as the release pull request has them
python3 scripts/release.py check                 # fails when the version differs between files
python3 scripts/release.py notes 1.4.0           # a version's release notes
python3 scripts/release.py verify                # on a Mac: build and test for iOS (add --client <path> in a transport)
```

## Setting up a repository

1. Copy `scripts/release.py`, `.github/workflows/release.yml`, `.github/dependabot.yml`, `.claude/skills/verify-release/` and `RELEASE.md` from another of the repositories, and write its `.github/workflows/ci.yml`.
2. Under **Settings → Actions → General**, turn on **Allow GitHub Actions to create and approve pull requests**.
3. Create the `release:manual` and `no-changelog` labels.

## When something goes wrong

- **No release pull request:** there's nothing under `# Unreleased`, or the pull request is labeled `release:manual`. The Release workflow's "Choose the next release" step says which.
- **A merged release wasn't published:** the Release workflow's "Tag and publish a new version" step failed, most likely in `release.py check`. Fix the files on `main`; the next push publishes it, or run the workflow from the Actions tab.
- **A transport didn't pick up a new client:** the client's release must be tagged and its changelog entry on its `main`. Run the transport's Release workflow from the Actions tab to see why.

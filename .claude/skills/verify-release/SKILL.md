---
name: verify-release
description: Build and test a release on this Mac before it merges, as CI can't - release-please's release pull request, or a transport's pull request moving it to a new client; for the client's release, also build each transport against it. Use when asked to verify, check or test a release or its pull request.
---

<!-- KEEP IN SYNC: this skill is the same in pipecat-ai/pipecat-client-ios and in each pipecat-ai/pipecat-client-ios-* transport; apply fixes to every copy. -->

CI has no macOS runner, so it never builds these iOS packages: a release is built and tested on a Mac before it merges. This skill does that for the repository it runs in, and reports on the pull request. `RELEASE.md`'s "Before merging a release" describes the checks; `scripts/release.py verify` runs them.

The repositories: `pipecat-client-ios` (the client) and its transports, `pipecat-client-ios-daily` and `pipecat-client-ios-small-webrtc`, checked out next to each other. `python3 scripts/release.py name` says which one this is; the client is the one with `Sources/PipecatClientIOS/PipecatClientVersion.swift`.

## Arguments

```
/verify-release [PR]
```

- `PR` (optional): the pull request to verify. Without it, the ones waiting: see Step 1.

## Instructions

Never change the developer's own checkout: check every branch out in a worktree in a temporary directory, and remove the worktrees at the end, whatever happened.

### Step 1: Find the pull requests to verify

`gh` must be signed in; if it isn't, ask the developer to run `! gh auth login`.

- **The release pull request**, which release-please keeps open, titled "chore: release <version>":

  ```bash
  gh pr list --label "autorelease: pending" --state open --json number,title,headRefName,headRefOid,url
  ```

- **In a transport, a pull request moving it to a new client**, which the Follow Client workflow opens, titled "fix(deps): update PipecatClientIOS to <version>". Merging it brings the new client into the release, and it's the first build of the transport against it:

  ```bash
  gh pr list --state open --json number,title,headRefName,headRefOid,url --jq '[.[] | select(.headRefName | startswith("deps/pipecat-client-ios-"))]'
  ```

When there's neither, say so and stop. Otherwise say which pull requests and commits you're verifying; with more than one, verify each.

### Step 2: Verify each pull request

```bash
work=$(mktemp -d)
git fetch origin <branch>
git worktree add --detach "$work/<branch>" FETCH_HEAD
cd "$work/<branch>" && python3 scripts/release.py verify
```

`verify` builds the package for the iOS simulator and runs its tests, or only builds it when it has none (SmallWebRTC). It takes a few minutes; run it in the background and wait for it. It prints the errors, the failed tests and the totals, and on a failure where the whole log is.

### Step 3: For the client's release, build each transport against it

Only for the client's release pull request. A transport first builds against a new client when its Follow Client pull request does, after the client is released. Building each transport against the client's release pull request now finds a break, such as a `Transport` requirement a transport doesn't implement, while the client can still be fixed.

For each transport next to this repository (`../pipecat-client-ios-daily`, `../pipecat-client-ios-small-webrtc`; ask for a path when one isn't there):

```bash
git -C ../<transport> fetch origin main
git -C ../<transport> worktree add --detach "$work/<transport>" FETCH_HEAD
cd "$work/<transport>" && python3 scripts/release.py verify --client "$work/<client release branch>"
```

`--client` points the transport's `Package.swift` at the client's release branch for the build, and restores it after. When the transport's `main` has no `scripts/release.py` with `verify` yet, copy the client's into the worktree first.

### Step 4: When something fails

Read the errors `verify` printed, and the log when they don't say enough. Say what broke and why, in terms of the change that broke it: name the file and the change, such as a protocol requirement the client added without a default, or a test that the release's changelog entry explains. Propose a fix, made in a pull request to `main` (for a transport's break, to the client's or the transport's `main`); release-please's pull request then picks it up. Don't change release-please's branch, which it rebuilds, nor the Follow Client branch.

A failure to start the simulator's test runner, which `verify` already retried once, isn't the release's: say so, and suggest running it again.

### Step 5: Report on the pull request

When everything passed, show the developer the comment you'd post on each pull request verified, and post it only once they agree:

```markdown
✅ Verified <commit, short> on macOS <`sw_vers -productVersion`> with <`xcodebuild -version`, first line>:

- <package>: <N tests passed | built for the iOS simulator>
- <for a client release, each transport against it>: <N tests passed | built>
```

```bash
gh pr comment <number> --body-file "$work/comment.md"
```

A comment, not an edit of the description: release-please rewrites its pull request's description on each run. The commit in it shows what was verified: a newer commit on the pull request needs verifying again.

### Step 6: Clean up and remind

```bash
git worktree remove --force "$work/<branch>"                        # for each pull request verified
git -C ../<transport> worktree remove --force "$work/<transport>"   # for each transport built against the client
rm -rf "$work"
```

Then remind the developer of what this can't check: when the release changes what a transport does, connect to a bot with each transport before merging, such as with the Pipecat Playground app.

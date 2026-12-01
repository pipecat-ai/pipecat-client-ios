---
name: verify-release
description: Build and test the open release pull request (`release/next`) on this Mac before it merges, as CI can't; for the client's release, also build each transport against it. Use when asked to verify, check or test a release or its pull request.
---

<!-- KEEP IN SYNC: this skill is the same in pipecat-ai/pipecat-client-ios and in each pipecat-ai/pipecat-client-ios-* transport; apply fixes to every copy. -->

CI has no macOS runner, so it never builds these iOS packages: a release pull request is built and tested on a Mac before it merges. This skill does that for the open `release/next` pull request of the repository it runs in, and reports on the pull request. `RELEASE.md`'s "Before merging a release" describes the checks; `scripts/release.py verify` runs them.

The repositories: `pipecat-client-ios` (the client) and its transports, `pipecat-client-ios-daily` and `pipecat-client-ios-small-webrtc`, checked out next to each other. `python3 scripts/release.py name` says which one this is; the client is the one with `Sources/PipecatClientIOS/PipecatClientVersion.swift`.

## Arguments

```
/verify-release [PR]
```

- `PR` (optional): the pull request to verify. Without it, the repository's open pull request from `release/next`.

## Instructions

Never change the developer's own checkout: check every branch out in a worktree in a temporary directory, and remove the worktrees at the end, whatever happened.

### Step 1: Find the release pull request

```bash
gh pr list --head release/next --state open --json number,title,headRefOid,url
```

`gh` must be signed in; if it isn't, ask the developer to run `! gh auth login`. When there's no open release pull request, say so and stop: there's nothing to release, or it merged already.

Say which pull request and commit you're verifying.

### Step 2: Verify the release

```bash
work=$(mktemp -d)
git fetch origin release/next
git worktree add --detach "$work/release" FETCH_HEAD
cd "$work/release" && python3 scripts/release.py verify
```

`verify` builds the package for the iOS simulator and runs its tests, or only builds it when it has none (SmallWebRTC). It takes a few minutes; run it in the background and wait for it. It prints the errors, the failed tests and the totals, and on a failure where the whole log is.

### Step 3: For the client, build each transport against it

Only for the client's release pull request. A transport depends on the released client, so it first builds against a new client when its own release pull request picks the client up, after the client is released. Building each transport against the client's release pull request now finds a break, such as a `Transport` requirement a transport doesn't implement, while the client can still be fixed.

For each transport next to this repository (`../pipecat-client-ios-daily`, `../pipecat-client-ios-small-webrtc`; ask for a path when one isn't there):

```bash
git -C ../<transport> fetch origin main
git -C ../<transport> worktree add --detach "$work/<transport>" FETCH_HEAD
cd "$work/<transport>" && python3 scripts/release.py verify --client "$work/release"
```

`--client` points the transport's `Package.swift` at the client's release branch for the build, and restores it after. When the transport's `main` has no `scripts/release.py` yet, copy the client's into the worktree first.

### Step 4: When something fails

Read the errors `verify` printed, and the log when they don't say enough. Say what broke and why, in terms of the change that broke it: name the file and the change on the release branch, such as a protocol requirement the client added without a default, or a test that the release's changelog entry explains. Propose a fix, made in a pull request to `main` (for a transport's break, to the client's or the transport's `main`); the release pull request then picks it up. Don't change the release branch, and don't tick the checkbox.

A failure to start the simulator's test runner, which `verify` already retried once, isn't the release's: say so, and suggest running it again.

### Step 5: Report on the pull request

When everything passed, show the developer what you'd post, and post it only once they agree:

1. Tick the description's checkbox:

   ```bash
   gh pr view <number> --json body --jq .body > "$work/body.md"
   # Replace "- [ ] Built and tested for iOS" with "- [x] Built and tested for iOS" in body.md.
   gh pr edit <number> --body-file "$work/body.md"
   ```

2. Comment with what ran:

   ```markdown
   Verified <commit, short> on <macOS and Xcode versions, from `sw_vers -productVersion` and `xcodebuild -version`>:

   - <package>: <N tests passed | built>
   - Each transport against this client (client releases only): <package>: <N tests passed | built>
   ```

The Release workflow rebuilds the pull request's description, unticking the checkbox, only when the branch changes, which then needs verifying again.

### Step 6: Clean up and remind

```bash
git worktree remove --force "$work/release"
git -C ../<transport> worktree remove --force "$work/<transport>"   # for each transport verified
rm -rf "$work"
```

Then remind the developer of what this can't check: when the release changes what a transport does, connect to a bot with each transport before merging, such as with the Pipecat Playground app.

#!/usr/bin/env python3
#
# Copyright (c) 2026, Daily.
#
# SPDX-License-Identifier: BSD-2-Clause
#
# KEEP IN SYNC: this file is the same in pipecat-ai/pipecat-client-ios and in
# each pipecat-ai/pipecat-client-ios-* transport; apply fixes to every copy.
#

"""Prepares and checks a release of the Pipecat iOS client or one of its transports.

The script tells which it's in by `PipecatClientVersion.swift`, which only the
client has. A release's version is the newest dated entry of `CHANGELOG.md`;
the README's `from:` and, in the client, `PipecatClient.libraryVersion` agree
with it. Changes waiting for a release are under `# Unreleased`.

    python3 scripts/release.py next [--client <version>]
        Prints the version the next release takes, or nothing when there's
        nothing to release. Changes under Added, Changed, Deprecated or Removed
        make a minor release, others a patch one. In a transport, `--client`
        is a newer client to depend on: the release is then at least the
        client's version, so transports keep the client's major and minor.
    python3 scripts/release.py client-update
        In a transport, prints the newest released client version when it's
        newer than the one Package.swift requires; otherwise nothing.
    python3 scripts/release.py prepare <version> [--client <version>] [--date <YYYY-MM-DD>]
        Dates the `# Unreleased` entry as the version and sets the version
        everywhere else. In a transport, `--client` moves the PipecatClientIOS
        dependency to that client version, pins it in Package.resolved and
        notes the update in the changelog, creating the entry when there's no
        `# Unreleased` one.
    python3 scripts/release.py check
        Fails when the version isn't the same everywhere.
    python3 scripts/release.py version
        Prints the newest released version.
    python3 scripts/release.py notes [<version>]
        Prints a version's changelog entry, for its GitHub release.
    python3 scripts/release.py name
        Prints the package's name.
    python3 scripts/release.py verify [--client <path>]
        On a Mac, builds the package for the iOS simulator and runs its tests,
        when it has any, as a release needs before it merges: CI doesn't. In a
        transport, `--client` builds it against a pipecat-client-ios checkout,
        such as the client's release pull request, instead of the released
        client; Package.swift is changed for the build and restored after it.

`.github/workflows/release.yml` runs these: it keeps a `release/next` pull
request with the next release, and tags and publishes each version that
reaches `main`.

It runs on the Python that ships with Xcode's command line tools, 3.9.
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHANGELOG = ROOT / "CHANGELOG.md"
README = ROOT / "README.md"
PACKAGE = ROOT / "Package.swift"
CLIENT_VERSION_FILE = ROOT / "Sources" / "PipecatClientIOS" / "PipecatClientVersion.swift"
CLIENT_REPOSITORY = "https://github.com/pipecat-ai/pipecat-client-ios"
SECTIONS = ["Added", "Changed", "Deprecated", "Removed", "Fixed"]
# Sections of an entry that make its release a minor one; any other change makes a patch one.
MINOR_SECTIONS = {"Added", "Changed", "Deprecated", "Removed"}

VERSION = r"\d+\.\d+\.\d+"
# A changelog entry's heading: `# Unreleased`, or `# 1.4.0 — 2026-12-01` (older ones use a hyphen).
ENTRY = re.compile(rf"^# (Unreleased|({VERSION}) [—-] (\d{{4}}-\d{{2}}-\d{{2}}))[ \t]*$", re.MULTILINE)


class ReleaseError(Exception):
    pass


def is_client() -> bool:
    return CLIENT_VERSION_FILE.exists()


def parse(version: str) -> tuple[int, ...]:
    return tuple(int(part) for part in version.split("."))


def bump(version: str, minor: bool) -> str:
    major, minor_number, patch = parse(version)
    return f"{major}.{minor_number + 1}.0" if minor else f"{major}.{minor_number}.{patch + 1}"


def name() -> str:
    match = re.search(r'^\s*name: "([^"]+)"', PACKAGE.read_text(), re.MULTILINE)
    if not match:
        raise ReleaseError("Package.swift has no name")
    return match.group(1)


def repository() -> str:
    """The package's repository, as its README's `.package(url:)` names it."""
    match = re.search(r'\.package\(url: "(https://github\.com/pipecat-ai/[^"]+?)(?:\.git)?"', README.read_text())
    if not match:
        raise ReleaseError("README.md has no `.package(url:)` line")
    return match.group(1)


def entries(text: str) -> list[tuple[str | None, int, int]]:
    """The changelog's entries, newest first: each one's version (None when unreleased), start and end."""
    matches = list(ENTRY.finditer(text))
    return [
        (match.group(2), match.start(), matches[index + 1].start() if index + 1 < len(matches) else len(text))
        for index, match in enumerate(matches)
    ]


def unreleased() -> str | None:
    """The body of the `# Unreleased` entry, when it has any changes."""
    text = CHANGELOG.read_text()
    found = entries(text)
    if not found or found[0][0] is not None:
        return None
    body = text[found[0][1] : found[0][2]].split("\n", 1)[1] if "\n" in text[found[0][1] : found[0][2]] else ""
    return body if re.search(r"^\s*[-*] \S", body, re.MULTILINE) else None


def released_version() -> str:
    for version, _, _ in entries(CHANGELOG.read_text()):
        if version:
            return version
    raise ReleaseError("CHANGELOG.md has no released entry")


def required_client() -> str:
    match = re.search(
        rf'^\s*\.package\(url: "{re.escape(CLIENT_REPOSITORY)}(?:\.git)?", from: "({VERSION})"',
        PACKAGE.read_text(),
        re.MULTILINE,
    )
    if not match:
        raise ReleaseError("Package.swift has no PipecatClientIOS dependency")
    return match.group(1)


def github(path: str) -> object:
    request = urllib.request.Request(f"https://api.github.com/{path}", headers={"Accept": "application/vnd.github+json"})
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.loads(response.read().decode())
    except OSError as error:
        raise ReleaseError(f"Couldn't read https://api.github.com/{path}: {error}") from error


def client_update() -> str | None:
    """The newest client release, by its tags, when it's newer than the one Package.swift requires."""
    if is_client():
        raise ReleaseError("client-update is for a transport")
    owner_and_name = CLIENT_REPOSITORY.replace("https://github.com/", "")
    tags = [tag["name"] for tag in github(f"repos/{owner_and_name}/tags?per_page=100")]
    released = [tag for tag in tags if re.fullmatch(VERSION, tag)]
    if not released:
        return None
    newest = max(released, key=parse)
    return newest if parse(newest) > parse(required_client()) else None


def next_version(client: str | None) -> str | None:
    if client and is_client():
        raise ReleaseError("--client is for a transport")
    body = unreleased()
    if body is None and client is None:
        return None
    sections = set(re.findall(r"^### (\w+)", body or "", re.MULTILINE))
    version = bump(released_version(), minor=bool(sections & MINOR_SECTIONS))
    if client and parse(client) > parse(version):
        version = client
    return version


def notes(version: str) -> str:
    text = CHANGELOG.read_text()
    for entry_version, start, end in entries(text):
        if entry_version == version:
            body = text[start:end].split("\n", 1)[1] if "\n" in text[start:end] else ""
            return body.strip() + "\n"
    raise ReleaseError(f"CHANGELOG.md has no {version} entry")


def anchor(heading: str) -> str:
    """GitHub's anchor of a Markdown heading."""
    slug = re.sub(r"[^\w\- ]", "", heading.strip().lower())
    return slug.replace(" ", "-")


def client_heading(client: str) -> str | None:
    """The client's changelog heading of a version, such as `1.4.0 — 2026-12-01`, from its main branch."""
    url = CLIENT_REPOSITORY.replace("https://github.com", "https://raw.githubusercontent.com") + "/main/CHANGELOG.md"
    try:
        with urllib.request.urlopen(url, timeout=30) as response:
            text = response.read().decode()
    except OSError:
        return None
    match = re.search(rf"^# ({re.escape(client)} [—-] \d{{4}}-\d{{2}}-\d{{2}})", text, re.MULTILINE)
    return match.group(1) if match else None


def replace_once(path: Path, pattern: str, replacement: str, what: str):
    text = path.read_text()
    updated, count = re.subn(pattern, replacement, text, count=1, flags=re.MULTILINE)
    if count != 1:
        raise ReleaseError(f"{what} not found in {path.relative_to(ROOT)}")
    path.write_text(updated)


def add_to_section(entry: str, section: str, line: str) -> str:
    """Adds a line to a section of a changelog entry, creating the section in its place when missing."""
    heading = f"### {section}"
    lines = entry.rstrip("\n").split("\n")
    if heading in lines:
        index = lines.index(heading) + 1
        while index < len(lines) and lines[index].strip() == "":
            index += 1
        lines.insert(index, line)
        return "\n".join(lines) + "\n"
    # Before the first section that comes after it, or at the end.
    later = {f"### {name}" for name in SECTIONS[SECTIONS.index(section) + 1 :]}
    position = next((index for index, text in enumerate(lines) if text in later), None)
    if position is None:
        lines += ["", heading, "", line]
    else:
        lines[position:position] = [heading, "", line, ""]
    return "\n".join(lines) + "\n"


def prepare(version: str, client: str | None, date: str):
    if not re.fullmatch(VERSION, version):
        raise ReleaseError(f"{version} isn't a version such as 1.4.0")
    if client and is_client():
        raise ReleaseError("--client is for a transport")
    if client and not re.fullmatch(VERSION, client):
        raise ReleaseError(f"{client} isn't a version such as 1.4.0")
    previous = released_version()
    if parse(version) <= parse(previous):
        raise ReleaseError(f"{version} isn't newer than the released {previous}")

    text = CHANGELOG.read_text()
    found = entries(text)
    heading = f"# {version} — {date}"
    if found and found[0][0] is None:
        _, start, end = found[0]
        entry = heading + "\n" + text[start:end].split("\n", 1)[1]
    elif client:
        start = end = found[0][1] if found else 0
        entry = heading + "\n"
    else:
        raise ReleaseError("CHANGELOG.md has no `# Unreleased` entry to release")
    if client:
        client_entry = client_heading(client)
        if not client_entry:
            raise ReleaseError(f"pipecat-client-ios's CHANGELOG.md on main has no {client} entry: release it first")
        link = f"{CLIENT_REPOSITORY}/blob/main/CHANGELOG.md#{anchor(client_entry)}"
        entry = add_to_section(entry, "Changed", f"- Updated the `PipecatClientIOS` dependency to [{client}]({link}).")
    CHANGELOG.write_text(text[:start] + entry.rstrip("\n") + "\n\n" + text[end:].lstrip("\n"))

    replace_once(
        README,
        rf'(\.package\(url: "{re.escape(repository())}(?:\.git)?", from: ")({VERSION})(")',
        rf"\g<1>{version}\g<3>",
        "The package's `from:` version",
    )
    if is_client():
        replace_once(
            CLIENT_VERSION_FILE, rf'(libraryVersion = ")({VERSION})(")', rf"\g<1>{version}\g<3>", "libraryVersion"
        )
    if client:
        replace_once(
            PACKAGE,
            rf'^(\s*\.package\(url: "{re.escape(CLIENT_REPOSITORY)}(?:\.git)?", from: ")({VERSION})(")',
            rf"\g<1>{client}\g<3>",
            "The PipecatClientIOS dependency",
        )
        pin_client(client)
    check(quiet=True)
    print(f"Prepared {name()} {version}" + (f" with PipecatClientIOS {client}" if client else ""))


def pin_client(client: str):
    """Pins Package.resolved's PipecatClientIOS to a client version, at its tag's commit.

    It edits the pin rather than resolving the package, which SwiftPM only does
    for these iOS packages on macOS; the client has no dependencies of its own,
    so no other pin changes.
    """
    path = ROOT / "Package.resolved"
    if not path.exists():
        return
    result = subprocess.run(
        ["git", "ls-remote", f"{CLIENT_REPOSITORY}.git", f"refs/tags/{client}", f"refs/tags/{client}^{{}}"],
        capture_output=True,
        text=True,
    )
    refs = dict(reversed(line.split("\t")) for line in result.stdout.splitlines() if "\t" in line)
    # An annotated tag's commit is its peeled ref.
    revision = refs.get(f"refs/tags/{client}^{{}}") or refs.get(f"refs/tags/{client}")
    if result.returncode != 0 or not revision:
        raise ReleaseError(f"No {client} tag in {CLIENT_REPOSITORY}" + (f": {result.stderr.strip()}" if result.stderr.strip() else ""))

    text = path.read_text()
    location = re.search(rf'"{re.escape(CLIENT_REPOSITORY)}(?:\.git)?"', text)
    if not location:
        raise ReleaseError("Package.resolved has no PipecatClientIOS pin")
    # The pin's state follows its location, in both of SwiftPM's formats.
    state = re.compile(r'("revision"\s*:\s*")[0-9a-f]+(".*?"version"\s*:\s*")[^"]*(")', re.DOTALL)
    match = state.search(text, location.end())
    # Nothing closes the pin between its location and its state.
    if not match or "}" in text[location.end() : match.start()]:
        raise ReleaseError("Package.resolved's PipecatClientIOS pin has no revision and version")
    pinned = f"{match.group(1)}{revision}{match.group(2)}{client}{match.group(3)}"
    path.write_text(text[: match.start()] + pinned + text[match.end() :])


def has_tests() -> bool:
    return ".testTarget(" in PACKAGE.read_text()


def simulator() -> str:
    """An available iPhone simulator of the newest iOS, by its id."""
    result = subprocess.run(
        ["xcrun", "simctl", "list", "devices", "available", "--json"], capture_output=True, text=True
    )
    if result.returncode != 0:
        raise ReleaseError(f"Couldn't list the simulators: {result.stderr.strip()}")
    runtimes = json.loads(result.stdout)["devices"]
    newest_first = sorted(
        (runtime for runtime in runtimes if ".iOS-" in runtime),
        key=lambda runtime: [int(part) for part in re.findall(r"\d+", runtime.rsplit("iOS-", 1)[-1])],
        reverse=True,
    )
    for runtime in newest_first:
        for device in runtimes[runtime]:
            if device["name"].startswith("iPhone"):
                return device["udid"]
    raise ReleaseError("No iPhone simulator is available: add one in Xcode")


def xcodebuild(arguments: list[str], log: Path) -> bool:
    """Runs xcodebuild, keeping its output in a log and printing what matters of it. Returns whether it succeeded."""
    with log.open("w") as output:
        result = subprocess.run(["xcodebuild"] + arguments, cwd=ROOT, stdout=output, stderr=subprocess.STDOUT)
    lines = log.read_text(errors="replace").splitlines()
    # The errors and failed tests, then the totals: the last count of tests is all of them.
    problems = [line for line in lines if re.search(r"error:|' failed \(", line)]
    totals = [line for line in lines if re.search(r"Executed \d+ tests?,", line)][-1:]
    outcome = [line for line in lines if re.search(r"\*\* (TEST|BUILD) (SUCCEEDED|FAILED) \*\*", line)]
    for line in dict.fromkeys(problems + totals + outcome):
        print(f"  {line.strip()}")
    return result.returncode == 0


def verify(client: str | None):
    """Builds the package for iOS, and tests it when it has tests, as a release needs before it merges.

    With `client`, a transport is built against that client checkout instead of
    the released client it depends on, by a temporary change of Package.swift
    that's undone afterwards.
    """
    if client and is_client():
        raise ReleaseError("--client is for a transport")
    test = has_tests()
    work = Path(tempfile.mkdtemp(prefix="pipecat-verify-"))
    package_text = PACKAGE.read_text()
    resolved = ROOT / "Package.resolved"
    resolved_text = resolved.read_text() if resolved.exists() else None
    try:
        if client:
            checkout = Path(client).expanduser().resolve()
            if not (checkout / "Sources" / "PipecatClientIOS" / "PipecatClientVersion.swift").exists():
                raise ReleaseError(f"{checkout} isn't a pipecat-client-ios checkout")
            # SwiftPM names a local package after its directory, which the target's `package:` names.
            link = work / "client" / "pipecat-client-ios"
            link.parent.mkdir()
            link.symlink_to(checkout)
            replace_once(
                PACKAGE,
                rf'^(\s*)\.package\(url: "{re.escape(CLIENT_REPOSITORY)}(?:\.git)?", from: "{VERSION}"\)',
                rf'\g<1>.package(path: "{link}")',
                "The PipecatClientIOS dependency",
            )
        action = "test" if test else "build"
        destination = f"id={simulator()}" if test else "generic/platform=iOS Simulator"
        against = f" against the client at {client}" if client else ""
        print(f"{'Testing' if test else 'Building'} {name()} on the iOS simulator{against}…")
        arguments = [action, "-scheme", name(), "-destination", destination, "-derivedDataPath", str(work / "build")]
        log = work / "xcodebuild.log"
        succeeded = xcodebuild(arguments, log)
        # The simulator sometimes fails to start the test runner; a fresh simulator usually does.
        runner_failed = re.search(r"hung before establishing connection|failed to bless", log.read_text(errors="replace"))
        if not succeeded and test and runner_failed:
            print("The simulator didn't start the test runner: restarting the simulators and trying again…")
            subprocess.run(["xcrun", "simctl", "shutdown", "all"], capture_output=True)
            succeeded = xcodebuild(arguments, log)
        if not succeeded:
            kept = Path(tempfile.gettempdir()) / f"pipecat-verify-{name()}.log"
            shutil.copy(log, kept)
            raise ReleaseError(f"{name()} failed to {action}{against}. The whole log is at {kept}")
        print(f"{name()} {'passed its tests' if test else 'built'}{against}.")
    finally:
        PACKAGE.write_text(package_text)
        if resolved_text is None:
            resolved.unlink(missing_ok=True)
        else:
            resolved.write_text(resolved_text)
        shutil.rmtree(work, ignore_errors=True)


def check(quiet: bool = False):
    version = released_version()
    problems = []
    readme = re.search(rf'\.package\(url: "{re.escape(repository())}(?:\.git)?", from: "({VERSION})"', README.read_text())
    if not readme or readme.group(1) != version:
        problems.append(f"README.md's `from:` is {readme.group(1) if readme else 'missing'}")
    if is_client():
        library = re.search(rf'libraryVersion = "({VERSION})"', CLIENT_VERSION_FILE.read_text())
        if not library or library.group(1) != version:
            problems.append(f"libraryVersion is {library.group(1) if library else 'missing'}")
    else:
        required_client()
    for podspec in ROOT.glob("*.podspec"):
        problems.append(f"{podspec.name} is left, though the package isn't published to CocoaPods")
    if problems:
        raise ReleaseError(f"The changelog's newest release is {version}, but " + "; ".join(problems))
    if not quiet:
        print(f"{name()} {version} is consistent")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    next_command = commands.add_parser("next")
    next_command.add_argument("--client")
    commands.add_parser("client-update")
    prepare_command = commands.add_parser("prepare")
    prepare_command.add_argument("version")
    prepare_command.add_argument("--client")
    prepare_command.add_argument("--date", default=datetime.date.today().isoformat())
    commands.add_parser("check")
    commands.add_parser("version")
    notes_command = commands.add_parser("notes")
    notes_command.add_argument("version", nargs="?")
    commands.add_parser("name")
    verify_command = commands.add_parser("verify")
    verify_command.add_argument("--client")
    args = parser.parse_args()

    try:
        if args.command == "next":
            print(next_version(args.client) or "")
        elif args.command == "client-update":
            print(client_update() or "")
        elif args.command == "prepare":
            prepare(args.version, args.client, args.date)
        elif args.command == "check":
            check()
        elif args.command == "version":
            print(released_version())
        elif args.command == "notes":
            print(notes(args.version or released_version()), end="")
        elif args.command == "name":
            print(name())
        elif args.command == "verify":
            verify(args.client)
    except ReleaseError as error:
        sys.exit(f"error: {error}")


if __name__ == "__main__":
    main()

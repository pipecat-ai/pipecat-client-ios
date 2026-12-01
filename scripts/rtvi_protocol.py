#!/usr/bin/env python3
#
# Copyright (c) 2026, Daily.
#
# SPDX-License-Identifier: BSD-2-Clause
#

"""Generates the RTVI protocol's Swift types from its AsyncAPI document.

Pipecat publishes an AsyncAPI document for each RTVI protocol version. The one
for the version `rtviProtocolVersion` names, in `PipecatClientVersion.swift`, is
kept in `spec/<version>/rtvi.asyncapi.json`, and this script writes
`Sources/PipecatClientIOS/generated/RTVIProtocol.swift` from it.

    python3 scripts/rtvi_protocol.py sync [--ref <git ref> | --pipecat <path>]
        Copies the version's document from Pipecat, then generates: from the
        pipecat-ai/pipecat repository at a ref, `main` unless one is given, or
        from a local Pipecat checkout.
    python3 scripts/rtvi_protocol.py generate
        Writes the generated file from the kept document.
    python3 scripts/rtvi_protocol.py check
        Fails when the generated file isn't what the kept document produces.
    python3 scripts/rtvi_protocol.py diff <old> [<new>] [--ref <git ref> | --pipecat <path>]
        Lists what a client sees change between two documents: messages,
        fields, deprecations, gating, behaviors, and the messages and fields
        whose descriptions changed. Each is a file or a protocol
        version, the kept document of that version or else Pipecat's, fetched
        like `sync` does; <new> is the kept document by default.

It runs on the Python that ships with Xcode's command line tools, 3.9.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import textwrap
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUTPUT = ROOT / "Sources" / "PipecatClientIOS" / "generated" / "RTVIProtocol.swift"
VERSION_FILE = ROOT / "Sources" / "PipecatClientIOS" / "PipecatClientVersion.swift"
PIPECAT_SPEC = "src/pipecat/processors/frameworks/rtvi/spec"
SCHEMAS = "#/components/schemas/"
LINE_LENGTH = 120

# Messages the client doesn't handle or send, whose types aren't generated. The
# UI messages describe and drive the elements of a web page.
SKIPPED_MESSAGES = {
    "raw-audio",
    "raw-audio-batch",
    "ui-cancel-job-group",
    "ui-command",
    "ui-event",
    "ui-job-group",
    "ui-snapshot",
}

# Schemas whose public type is hand-written, by the type's name. Their fields
# can't follow the document's: they keep a type's fields optional, its
# initializer, or a fallback for older bots.
HAND_WRITTEN = {
    "BotOutputMessageData": "BotOutputData",
    "LLMFunctionCallMessageData": "LLMFunctionCallData",
    "SendTextOptions": "SendTextOptions",
    "UserTranscriptionMessageData": "Transcript",
}

# Public names that don't follow from the schema's, which lose a `MessageData`
# suffix to `Data`: the SDK's names from before its types were generated, and
# client-js's names.
TYPE_NAMES = {
    "ErrorData": "BotError",
    "ErrorResponseData": "ErrorResponse",
    "File": "RTVIFile",
    "LLMFunctionCallStartMessageData": "LLMFunctionCallStartedData",
    "MetricsMessageData": "PipecatMetrics",
    "RawServerResponseData": "ClientMessageData",
    "TextMessageData": "TextMessageData",
    "TextType": "BotOutputType",
}

# Field names that don't follow from the property's, kept from the SDK's names.
FIELD_NAMES = {
    "tool_call_id": "toolCallID",
}

# Names of enums declared for a property, where its name isn't one: `Type` is
# the name of a type's metatype.
ENUM_NAMES = {
    "type": "SourceType",
}

# Types only client messages use that apps build too; the other client-message
# types are internal.
PUBLIC_CLIENT_TYPES = {"File", "FileBytes", "FileUrl", "KeypadEntry", "SendFileOptions"}

# Names of the keypad's keys, which aren't Swift identifiers.
KEY_NAMES = {
    "0": "zero",
    "1": "one",
    "2": "two",
    "3": "three",
    "4": "four",
    "5": "five",
    "6": "six",
    "7": "seven",
    "8": "eight",
    "9": "nine",
    "#": "pound",
    "*": "star",
}

KEYWORDS = {
    "as", "break", "case", "catch", "class", "continue", "default", "defer", "do", "else",
    "enum", "extension", "fallthrough", "false", "for", "func", "guard", "if", "import",
    "in", "init", "internal", "is", "let", "nil", "operator", "private", "protocol",
    "public", "repeat", "return", "self", "static", "struct", "subscript", "super",
    "switch", "throw", "throws", "true", "try", "var", "where", "while",
}  # fmt: skip


class GenerationError(Exception):
    pass


def protocol_version() -> str:
    match = re.search(r'rtviProtocolVersion = "([^"]+)"', VERSION_FILE.read_text())
    if not match:
        raise GenerationError(f"rtviProtocolVersion not found in {VERSION_FILE.relative_to(ROOT)}")
    return match.group(1)


def document_path(version: str) -> Path:
    return ROOT / "spec" / version / "rtvi.asyncapi.json"


def camel(name: str, upper: bool = False) -> str:
    words = [word for word in re.split(r"[^A-Za-z0-9]+", name) if word]
    result = "".join(word[:1].upper() + word[1:] for word in words)
    return result if upper else result[:1].lower() + result[1:]


def identifier(name: str) -> str:
    return f"`{name}`" if name in KEYWORDS else name


def string_literal(text: str) -> str:
    return json.dumps(text, ensure_ascii=False)


def ref_name(schema: dict) -> str | None:
    """The schema a `$ref`, or an `allOf` holding only one, points at."""
    if "$ref" in schema:
        return schema["$ref"].removeprefix(SCHEMAS)
    if len(schema.get("allOf", [])) == 1:
        return ref_name(schema["allOf"][0])
    return None


def allows_anything(schema: dict) -> bool:
    constraints = ("type", "$ref", "anyOf", "allOf", "oneOf", "const", "enum", "properties", "items")
    return not any(keyword in schema for keyword in constraints)


class Generator:
    def __init__(self, document: dict):
        self.document = document
        self.schemas = document["components"]["schemas"]
        self.server_schemas = self._reachable("sendServerMessages")
        self.client_schemas = self._reachable("receiveClientMessages") - self.server_schemas

    def _reachable(self, operation: str) -> set[str]:
        """The schemas the operation's messages use, except the skipped messages'."""
        found: set[str] = set()

        def walk(value):
            if isinstance(value, dict):
                name = value.get("$ref", "").removeprefix(SCHEMAS)
                if name and name in self.schemas and name not in found:
                    found.add(name)
                    walk(self.schemas[name])
                for item in value.values():
                    walk(item)
            elif isinstance(value, list):
                for item in value:
                    walk(item)

        messages = self.document["components"]["messages"]
        for ref in self.document["operations"][operation]["messages"]:
            message = messages[ref["$ref"].split("/")[-1]]
            if message["name"] not in SKIPPED_MESSAGES:
                walk(message["payload"])
        return found

    def type_name(self, schema_name: str) -> str:
        if schema_name in HAND_WRITTEN:
            return HAND_WRITTEN[schema_name]
        if schema_name in TYPE_NAMES:
            return TYPE_NAMES[schema_name]
        return re.sub(r"MessageData$", "Data", schema_name)

    def access(self, schema_name: str) -> str:
        if schema_name in self.server_schemas or schema_name in PUBLIC_CLIENT_TYPES:
            return "public"
        return "internal"

    # Swift types

    def swift_type(self, schema: dict, owner: str, field: str, nested: list[list[str]]) -> tuple[str, bool]:
        """A property's Swift type, and whether the schema allows null.

        A type the property needs of its own, such as an enum, is added to
        `nested`, to be declared inside its owner's.
        """
        name = ref_name(schema)
        if name:
            return self.type_name(name), False
        if "anyOf" in schema:
            options = [option for option in schema["anyOf"] if option.get("type") != "null"]
            nullable = len(options) < len(schema["anyOf"])
            if len(options) == 1:
                swift, _ = self.swift_type(options[0], owner, field, nested)
                return swift, nullable
            if any(allows_anything(option) or option.get("type") == "object" for option in options):
                return "Value", nullable
            refs = [ref_name(option) for option in options]
            if all(refs):
                enums = [ref for ref in refs if "enum" in self.schemas[ref]]
                # An open enum takes the strings beside it.
                if len(enums) == 1 and all(o.get("type") == "string" for o in options if not ref_name(o)):
                    return self.type_name(enums[0]), nullable
                if not enums:
                    union = camel(field, upper=True)
                    nested.append(self.union(union, [self.type_name(ref) for ref in refs]))
                    return union, nullable
            if all(option.get("type") == "string" or ref_name(option) for option in options):
                enums = [ref_name(o) for o in options if ref_name(o)]
                if len(enums) == 1 and "enum" in self.schemas[enums[0]]:
                    return self.type_name(enums[0]), nullable
            raise GenerationError(f"{owner}.{field}: unsupported anyOf {json.dumps(schema['anyOf'])}")
        if allows_anything(schema):
            return "Value", False
        if "enum" in schema:
            enum = ENUM_NAMES.get(field) or camel(field, upper=True)
            # The schema's description is the property's.
            nested.append(self.open_enum(enum, schema, "public", described=False))
            return enum, False
        kind = schema.get("type")
        if kind == "string":
            return "String", False
        if kind == "integer":
            return "Int", False
        if kind == "number":
            return "Double", False
        if kind == "boolean":
            return "Bool", False
        if kind == "array":
            if "items" not in schema:
                return "[Value]", False
            item, _ = self.swift_type(schema["items"], owner, field, nested)
            return f"[{item}]", False
        if kind == "object" and "properties" not in schema:
            return "Value", False
        raise GenerationError(f"{owner}.{field}: unsupported schema {json.dumps(schema)}")

    # Declarations

    def doc_comment(self, text: str | None, indent: str) -> list[str]:
        if not text:
            return []
        width = LINE_LENGTH - len(indent) - 4
        lines = []
        for paragraph in text.strip().split("\n"):
            wrapped = textwrap.wrap(paragraph, width, break_long_words=False, break_on_hyphens=False)
            lines += [f"{indent}/// {line}" for line in wrapped] or [f"{indent}///"]
        return lines

    def open_enum(self, name: str, schema: dict, access: str, described: bool = True) -> list[str]:
        """An enum as a struct of its values, which also takes values it doesn't name."""
        lines = self.doc_comment(schema.get("description"), "") if described else []
        lines += [
            f"{access} struct {name}: RawRepresentable, Codable, Hashable {{",
            f"    {access} let rawValue: String",
            "",
            f"    {access} init(rawValue: String) {{",
            "        self.rawValue = rawValue",
            "    }",
            "",
        ]
        for value in schema["enum"]:
            member = KEY_NAMES.get(value) or camel(value)
            lines.append(f"    {access} static let {identifier(member)} = {name}(rawValue: {string_literal(value)})")
        lines.append("}")
        return lines

    def union(self, name: str, cases: list[str]) -> list[str]:
        """A value of one of several types, decoded as the first that takes it."""
        lines = [f"public enum {name}: Codable, Equatable {{"]
        lines += [f"    case {camel(case)}({case})" for case in cases]
        lines += ["", "    public init(from decoder: Decoder) throws {"]
        for case in cases:
            lines += [
                f"        if let value = try? {case}(from: decoder) {{",
                f"            self = .{camel(case)}(value)",
                "            return",
                "        }",
            ]
        description = string_literal(f"Not any of {', '.join(cases)}")
        lines += [
            "        throw DecodingError.dataCorrupted(",
            f"            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: {description})",
            "        )",
            "    }",
            "",
            "    public func encode(to encoder: Encoder) throws {",
            "        switch self {",
        ]
        for case in cases:
            lines += [f"        case .{camel(case)}(let value):", "            try value.encode(to: encoder)"]
        lines += ["        }", "    }", "}"]
        return lines

    def struct(self, schema_name: str) -> list[str]:
        schema = self.schemas[schema_name]
        name = self.type_name(schema_name)
        access = self.access(schema_name)
        if "enum" in schema:
            return self.open_enum(name, schema, access)

        required = set(schema.get("required", []))
        nested: list[list[str]] = []
        fields = []
        for prop, prop_schema in schema.get("properties", {}).items():
            swift, nullable = self.swift_type(prop_schema, name, prop, nested)
            optional = nullable or prop not in required
            default = prop_schema.get("default")
            fields.append(
                {
                    "key": prop,
                    "name": FIELD_NAMES.get(prop) or camel(prop),
                    "type": swift + ("?" if optional else ""),
                    "optional": optional,
                    # An enum's default is the value it's sent with; other defaults are the server's.
                    "default": f".{identifier(KEY_NAMES.get(default) or camel(default))}"
                    if "enum" in prop_schema and isinstance(default, str)
                    else "nil",
                    "description": prop_schema.get("description"),
                }
            )

        lines = self.doc_comment(schema.get("description"), "")
        lines.append(f"{access} struct {name}: Codable, Equatable {{")
        for declaration in nested:
            lines += ["    " + line if line else "" for line in declaration] + [""]
        for field in fields:
            lines += self.doc_comment(field["description"], "    ")
            lines.append(f"    {access} let {identifier(field['name'])}: {field['type']}")

        if any(field["name"] != field["key"] for field in fields):
            lines += ["", "    enum CodingKeys: String, CodingKey {"]
            for field in fields:
                key = field["name"]
                suffix = f" = {string_literal(field['key'])}" if key != field["key"] else ""
                lines.append(f"        case {identifier(key)}{suffix}")
            lines.append("    }")

        # Required parameters first, so the optional ones can be left out.
        ordered = [f for f in fields if not f["optional"]] + [f for f in fields if f["optional"]]
        parameters = [f"{f['name']}: {f['type']}" + (f" = {f['default']}" if f["optional"] else "") for f in ordered]
        signature = f"    {access} init({', '.join(parameters)}) {{"
        if access == "internal" and not any(f["optional"] for f in fields):
            # The synthesized initializer is the same.
            lines.append("}")
            return lines
        lines.append("")
        if not fields:
            lines.append(f"    {access} init() {{}}")
        else:
            if len(signature) <= LINE_LENGTH:
                lines.append(signature)
            else:
                lines.append(f"    {access} init(")
                lines += [f"        {parameter}," for parameter in parameters[:-1]]
                lines += [f"        {parameters[-1]}", "    ) {"]
            lines += [f"        self.{f['name']} = {identifier(f['name'])}" for f in fields]
            lines.append("    }")
        lines.append("}")
        return lines

    def generate(self, version: str) -> str:
        names = [
            name
            for name in self.schemas
            if (name in self.server_schemas or name in self.client_schemas) and name not in HAND_WRITTEN
        ]
        lines = [
            f"// Generated by scripts/rtvi_protocol.py from spec/{version}/rtvi.asyncapi.json.",
            "// Don't edit it: run `python3 scripts/rtvi_protocol.py generate`.",
            "// swiftlint:disable all",
            "",
            "import Foundation",
        ]
        for name in sorted(names, key=self.type_name):
            lines += [""] + self.struct(name)
        # Internal is the default access level, which the SDK leaves unwritten.
        return re.sub(r"^( *)internal ", r"\1", "\n".join(lines) + "\n", flags=re.MULTILINE)


def generate() -> str:
    version = protocol_version()
    path = document_path(version)
    if not path.exists():
        raise GenerationError(f"{path.relative_to(ROOT)} not found: run `sync` first")
    return Generator(json.loads(path.read_text())).generate(version)


def fetch_document(version: str, ref: str | None, pipecat: str | None) -> str:
    """A version's document from Pipecat: a local checkout, or the repository at a ref, `main` by default."""
    spec = f"{PIPECAT_SPEC}/{version}/rtvi.asyncapi.json"
    if pipecat:
        path = Path(pipecat) / spec
        if not path.exists():
            raise GenerationError(f"{path} not found")
        return path.read_text()
    url = f"https://raw.githubusercontent.com/pipecat-ai/pipecat/{ref or 'main'}/{spec}"
    try:
        with urllib.request.urlopen(url) as response:
            return response.read().decode()
    except OSError as error:
        raise GenerationError(f"Couldn't fetch {url}: {error}") from error


def sync(ref: str | None, pipecat: str | None):
    version = protocol_version()
    text = fetch_document(version, ref, pipecat)
    path = document_path(version)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    print(f"Copied the protocol {version} document to {path.relative_to(ROOT)}")


def load_document(source: str, ref: str | None, pipecat: str | None) -> tuple[str, dict]:
    """A document by its file, or by its version: the kept one, or else Pipecat's. Returns its label too."""
    path = Path(source)
    if path.is_file():
        text = path.read_text()
    elif re.fullmatch(r"\d+\.\d+\.\d+", source):
        kept = document_path(source)
        text = kept.read_text() if kept.exists() else fetch_document(source, ref, pipecat)
    else:
        raise GenerationError(f"{source} is neither a file nor a protocol version")
    try:
        document = json.loads(text)
    except ValueError as error:
        raise GenerationError(f"{source} isn't JSON: {error}") from error
    return document.get("info", {}).get("version", source), document


def describe(schema: dict) -> str:
    """A schema's type, in short: a type's name, a JSON type, `[T]` for an array, `A | B` for a union."""
    name = ref_name(schema)
    if name:
        return name
    for union in ("anyOf", "oneOf"):
        if union in schema:
            return " | ".join(describe(option) for option in schema[union])
    if "const" in schema:
        return json.dumps(schema["const"])
    kind = schema.get("type")
    if kind == "array":
        return f"[{describe(schema.get('items', {}))}]"
    if isinstance(kind, list):
        return " | ".join(kind)
    return kind or "any"


def enum_values(schema: dict) -> list:
    values = list(schema.get("enum", []))
    for union in ("anyOf", "oneOf"):
        for option in schema.get(union, []):
            values += [value for value in option.get("enum", []) if value not in values]
    return values


def compare_schema(where: str, old: dict, new: dict, changes: dict):
    """Records what changed in a schema and, recursively, in its fields' inline schemas."""
    if describe(old) != describe(new) and not (old.get("properties") or new.get("properties")):
        changes["Fields"].append(f"{where}: type {describe(old)} -> {describe(new)}")
    if old.get("description") != new.get("description"):
        changes["Descriptions"].append(where)
    if not old.get("deprecated") and new.get("deprecated"):
        changes["Deprecations"].append(f"{where} is deprecated")
    elif old.get("deprecated") and not new.get("deprecated"):
        changes["Deprecations"].append(f"{where} is no longer deprecated")

    old_values, new_values = enum_values(old), enum_values(new)
    added = [value for value in new_values if value not in old_values]
    removed = [value for value in old_values if value not in new_values]
    if added:
        changes["Fields"].append(f"{where}: values added: {', '.join(map(json.dumps, added))}")
    if removed:
        changes["Fields"].append(f"{where}: values removed: {', '.join(map(json.dumps, removed))}")

    old_fields, new_fields = old.get("properties", {}), new.get("properties", {})
    old_required, new_required = set(old.get("required", [])), set(new.get("required", []))
    for field in new_fields:
        if field not in old_fields:
            optional = "required" if field in new_required else "optional"
            changes["Fields"].append(f"{where}.{field} added ({optional}, {describe(new_fields[field])})")
            if new_fields[field].get("deprecated"):
                changes["Deprecations"].append(f"{where}.{field} is deprecated")
    for field in old_fields:
        if field not in new_fields:
            changes["Fields"].append(f"{where}.{field} removed")
        else:
            if field in old_required and field not in new_required:
                changes["Fields"].append(f"{where}.{field} is now optional")
            elif field not in old_required and field in new_required:
                changes["Fields"].append(f"{where}.{field} is now required")
            compare_schema(f"{where}.{field}", old_fields[field], new_fields[field], changes)
    if old.get("items") and new.get("items"):
        compare_schema(f"{where}[]", old["items"], new["items"], changes)


def message_directions(document: dict) -> dict:
    """Each message, by its type, with its component and its direction: `client` or `server`."""
    components = document.get("components", {}).get("messages", {})
    channels = document.get("channels", {})
    senders = {"receiveClientMessages": "client", "sendServerMessages": "server"}
    messages = {}
    for operation, sender in senders.items():
        for reference in document.get("operations", {}).get(operation, {}).get("messages", []):
            # `#/channels/<channel>/messages/<key>`, which refers to `#/components/messages/<key>`.
            _, _, channel, _, key = reference["$ref"].split("/")
            component = channels.get(channel, {}).get("messages", {}).get(key, {}).get("$ref", "")
            message = components.get(component.rsplit("/", 1)[-1], {})
            messages[message.get("name", key)] = (message, sender)
    return messages


def compare_documents(old: dict, new: dict) -> dict:
    """What a client sees change from one document to another, by kind."""
    kinds = ("Messages", "Fields", "Deprecations", "Gating", "Behaviors", "Descriptions")
    changes = {kind: [] for kind in kinds}
    direction = {"client": "client -> server", "server": "server -> client"}

    old_messages, new_messages = message_directions(old), message_directions(new)
    for name, (message, sender) in new_messages.items():
        if name not in old_messages:
            changes["Messages"].append(f"{name} added ({direction[sender]})")
            if message.get("x-rtvi-deprecated"):
                changes["Deprecations"].append(f"{name} is deprecated: {message['x-rtvi-deprecated']}")
    for name, (message, sender) in old_messages.items():
        if name not in new_messages:
            changes["Messages"].append(f"{name} removed ({direction[sender]})")
            continue
        new_message, new_sender = new_messages[name]
        if any(message.get(key) != new_message.get(key) for key in ("summary", "description")):
            changes["Descriptions"].append(name)
        if sender != new_sender:
            changes["Messages"].append(f"{name}: now {direction[new_sender]}, was {direction[sender]}")
        old_data = message.get("payload", {}).get("properties", {}).get("data", {})
        new_data = new_message.get("payload", {}).get("properties", {}).get("data", {})
        if ref_name(old_data) or ref_name(new_data):
            if describe(old_data) != describe(new_data):
                changes["Messages"].append(f"{name}: data {describe(old_data)} -> {describe(new_data)}")
        else:
            compare_schema(f"{name}.data", old_data, new_data, changes)
        if message.get("x-rtvi-deprecated") != new_message.get("x-rtvi-deprecated"):
            if new_message.get("x-rtvi-deprecated"):
                changes["Deprecations"].append(f"{name} is deprecated: {new_message['x-rtvi-deprecated']}")
            else:
                changes["Deprecations"].append(f"{name} is no longer deprecated")
        for key, label in (("x-rtvi-min-client-version", "min client version"), ("x-rtvi-enabled-by", "enabled by")):
            if message.get(key) != new_message.get(key):
                changes["Gating"].append(f"{name}: {label} {message.get(key) or '-'} -> {new_message.get(key) or '-'}")
    # A new message's gating is news as well.
    for name, (message, _) in new_messages.items():
        if name not in old_messages:
            for key, label in (("x-rtvi-min-client-version", "min client version"), ("x-rtvi-enabled-by", "enabled by")):
                if message.get(key):
                    changes["Gating"].append(f"{name}: {label} {message[key]}")

    old_schemas = old.get("components", {}).get("schemas", {})
    new_schemas = new.get("components", {}).get("schemas", {})
    for name in new_schemas:
        if name not in old_schemas:
            changes["Fields"].append(f"type {name} added")
    for name in old_schemas:
        if name not in new_schemas:
            changes["Fields"].append(f"type {name} removed")
        else:
            compare_schema(name, old_schemas[name], new_schemas[name], changes)

    old_behaviors = {behavior["id"]: behavior for behavior in old.get("x-rtvi-behaviors", [])}
    new_behaviors = {behavior["id"]: behavior for behavior in new.get("x-rtvi-behaviors", [])}
    for key, behavior in new_behaviors.items():
        messages = ", ".join(behavior.get("messages", []))
        if key not in old_behaviors:
            changes["Behaviors"].append(f"{key} added ({messages}): {behavior.get('description', '')}")
        elif behavior != old_behaviors[key]:
            changes["Behaviors"].append(f"{key} changed ({messages}): {behavior.get('description', '')}")
    for key in old_behaviors:
        if key not in new_behaviors:
            changes["Behaviors"].append(f"{key} removed")
    return changes


def diff(old_source: str, new_source: str | None, ref: str | None, pipecat: str | None):
    old_label, old = load_document(old_source, ref, pipecat)
    new_label, new = load_document(new_source or protocol_version(), ref, pipecat)
    changes = compare_documents(old, new)
    print(f"RTVI {old_label} -> {new_label}")
    if not any(changes.values()):
        print("\nNo changes a client sees.")
    # A description can carry what the schema can't, such as a new value of a string field.
    descriptions = changes.pop("Descriptions")
    if descriptions:
        changes["Descriptions changed, to read"] = descriptions
    for kind, lines in changes.items():
        if lines:
            print(f"\n{kind}:")
            for line in lines:
                print(f"  - {line}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    sync_command = commands.add_parser("sync")
    source = sync_command.add_mutually_exclusive_group()
    source.add_argument("--ref")
    source.add_argument("--pipecat")
    commands.add_parser("generate")
    commands.add_parser("check")
    diff_command = commands.add_parser("diff")
    diff_command.add_argument("old")
    diff_command.add_argument("new", nargs="?")
    diff_source = diff_command.add_mutually_exclusive_group()
    diff_source.add_argument("--ref")
    diff_source.add_argument("--pipecat")
    args = parser.parse_args()

    try:
        if args.command == "diff":
            diff(args.old, args.new, args.ref, args.pipecat)
        if args.command == "sync":
            sync(args.ref, args.pipecat)
        if args.command in ("sync", "generate"):
            OUTPUT.parent.mkdir(parents=True, exist_ok=True)
            OUTPUT.write_text(generate())
            print(f"Wrote {OUTPUT.relative_to(ROOT)}")
        elif args.command == "check":
            if not OUTPUT.exists() or OUTPUT.read_text() != generate():
                raise GenerationError(
                    f"{OUTPUT.relative_to(ROOT)} is out of date: run `python3 scripts/rtvi_protocol.py generate`"
                )
            print(f"{OUTPUT.relative_to(ROOT)} is up to date")
    except GenerationError as error:
        sys.exit(f"error: {error}")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Validate and sync the zap snapshot, or refresh known rules from a local tap.

Only literal Ruby strings and arrays are imported. Ruby is never executed.
Existing identity metadata is kept for casks without a literal app artifact.
"""

import argparse
import json
from pathlib import Path
import re

HERE = Path(__file__).resolve().parent
SNAPSHOT = HERE / "zap-rules.json"
RESOURCE = HERE.parent / "mac/Sources/Tessera/Resources/zap-rules.json"
HEADER = {"schemaVersion": 1, "source": "Homebrew/homebrew-cask", "license": "BSD-2-Clause"}
FIELDS = ("bundleIDs", "appNames", "trash", "pkgutil", "launchctl")
TOKEN = re.compile(r"[a-z0-9][a-z0-9@._+\-]*")
# The field value must end at a comma, comment or end of line to avoid
# importing just the first literal in a computed Ruby expression.
STRING = r'''(?:"[^"\\\n]*"|'[^'\\\n]*')'''
VALUE = rf"(?:{STRING}|\[\s*(?:{STRING}\s*,\s*)*(?:{STRING}\s*)?\])"


FORBIDDEN_PREFIXES = (
    "~/Desktop",
    "~/Documents",
    "~/Downloads",
    "~/Pictures",
    "~/Movies",
    "~/Music",
    "~/Library/CloudStorage",
    "~/Library/Mobile Documents",
    "~/Library/Safari",
    "~/Library/Mail",
    "~/Library/Messages",
    "~/Library/Calendars",
    "~/Library/Contacts",
    "~/Library/Android/sdk",
    "~/Library/DBeaverData",
    "~/Library/Containers/com.docker.docker",
    "~/Library/Group Containers/group.com.docker",
    "~/.android",
    "~/.docker",
    "/System",
    "/usr",
    "/bin",
    "/sbin",
    "/etc",
    "/private/etc",
    "/Library/Apple",
    "/var/db/receipts",
    "/private/var/db/receipts",
)


def safe_path(path):
    if not path.startswith(("/", "~/")) or "\\" in path:
        return False
    body = path[2:] if path.startswith("~/") else path[1:]
    segs = [s for s in body.split("/") if s != ""]
    if not segs or any(s in (".", "..") for s in segs):
        return False
    # Never allow a wildcard in the first real path component after ~/ or / regardless of suffix depth.
    if "*" in segs[0] or "?" in segs[0]:
        return False
    normalized = ("~/" if path.startswith("~/") else "/") + "/".join(segs)
    lowered = normalized.lower().rstrip("/")
    for forbidden in FORBIDDEN_PREFIXES:
        f = forbidden.lower()
        if lowered == f or lowered.startswith(f + "/"):
            return False
    return True


def validate(document):
    if not isinstance(document, dict) or set(document) != {*HEADER, "rules"} or any(
        type(document[key]) is not type(value) or document[key] != value
        for key, value in HEADER.items()
    ):
        raise ValueError("invalid zap snapshot header")
    rules = document["rules"]
    if not isinstance(rules, list) or not rules:
        raise ValueError("rules must be a non-empty array")
    tokens = set()
    for rule in rules:
        if not isinstance(rule, dict) or set(rule) != {"token", *FIELDS}:
            raise ValueError(f"invalid rule fields: {rule!r}")
        token = rule["token"]
        if not isinstance(token, str) or not TOKEN.fullmatch(token) or token in tokens:
            raise ValueError(f"invalid or duplicate token: {token!r}")
        tokens.add(token)
        for field in FIELDS:
            values = rule[field]
            if not isinstance(values, list) or any(
                not isinstance(value, str) or not value.strip() or any(ord(c) < 32 for c in value)
                for value in values
            ):
                raise ValueError(f"{token}: invalid {field} array")
        if any(not safe_path(path) for path in rule["trash"]):
            raise ValueError(f"{token}: unsafe trash path syntax")


def literals(text):
    return [value[1:-1] for value in re.findall(STRING, text) if "#{" not in value]


def refresh(document, tap):
    casks = tap / "Casks" if (tap / "Casks").is_dir() else tap
    if not casks.is_dir():
        raise ValueError(f"tap directory not found: {tap}")
    existing = {rule["token"]: rule for rule in document["rules"]}
    imported = 0
    for file in sorted(casks.rglob("*.rb")):
        text = file.read_text(encoding="utf-8")
        header = re.search(rf'^cask\s+({STRING})\s+do\s*$', text, re.MULTILINE)
        if not header:
            continue
        token = header[1][1:-1]
        if not TOKEN.fullmatch(token):
            continue
        # Limit extraction to the zap stanza. Handle literal inline fields
        # and the usual multiline arrays used by the tap.
        zap = re.search(
            r"^([ \t]*)zap[ \t]+(\w+:.*?)" r"(?=^\1[a-z]\w*(?:[ \t]|$)|^\S|\Z)",
            text, re.MULTILINE | re.DOTALL,
        )
        if not zap:
            continue
        rule = existing.get(token, {"token": token, **{field: [] for field in FIELDS}}).copy()
        app_names = []
        for match in re.finditer(rf"^\s*app\s+({STRING})(?:,\s*target:\s*({STRING}))?", text, re.MULTILINE):
            app_names += [Path(value).name for value in literals(match[2] or match[1]) if value.endswith(".app")]
        if app_names:
            rule["appNames"] = sorted(set(app_names))
        for field in ("trash", "pkgutil", "launchctl"):
            match = re.search(rf"(?:^|[\s,]){field}:\s*({VALUE})(?=\s*(?:,|#|$))", zap[2], re.MULTILINE)
            if match:
                values = literals(match[1])
                rule[field] = sorted({value for value in values if field != "trash" or safe_path(value)})
        existing[token] = rule
        imported += 1
    if not imported:
        raise ValueError(f"no literal zap stanzas found in {casks}")
    return {**HEADER, "rules": [existing[token] for token in sorted(existing)]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="validate the schema and confirm byte-for-byte sync")
    mode.add_argument("--sync", action="store_true", help="copy the validated snapshot into SwiftPM resources")
    mode.add_argument("--tap", type=Path, help="refresh from local Cask Ruby files and sync both copies")
    args = parser.parse_args()
    try:
        raw = SNAPSHOT.read_bytes()
        document = json.loads(raw)
        validate(document)
        if args.tap:
            document = refresh(document, args.tap)
            validate(document)
            raw = (json.dumps(document, ensure_ascii=False, indent=2) + "\n").encode()
            SNAPSHOT.write_bytes(raw)
        if args.check:
            if RESOURCE.read_bytes() != raw:
                raise ValueError("SwiftPM copy differs; run with --sync")
        else:
            RESOURCE.write_bytes(raw)
        print(f"{len(document['rules'])} zap rules validated; SwiftPM resource is in sync")
    except (OSError, ValueError) as error:
        parser.exit(1, f"error: {error}\n")


if __name__ == "__main__":
    main()

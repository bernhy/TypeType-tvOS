#!/usr/bin/env python3
"""Check String Catalog coverage, format arguments and source references."""
import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILE = ROOT / "TypeTypeTV" / "Localizable.xcstrings"
REQUIRED_LANGUAGES = {"de", "en", "fr", "es"}
SOURCE_DIRS = ("TypeTypeTV", "TypeTypeTVShared", "TypeTypeTVTopShelf")
# Keep namespaces explicit so a missing whole namespace is detected, too.
NAMESPACES = {
    "accounts", "action", "apiError", "certificate", "channels", "common",
    "error", "home", "language", "library", "login", "nav", "player",
    "playlist", "profiles", "search", "server", "settings", "setup",
    "sponsor", "subscriptions", "video",
}
# These are SF Symbols or focus identifiers, not localized UI copy.
TECHNICAL_IDENTIFIERS = {
    "server.rack",
    "sponsor.refresh",
    "sponsor.sponsorBlockShowCurrentSegment",
    "sponsor.sponsorBlockShowChapters",
    "sponsor.sponsorBlockShowFullVideoLabels",
    "sponsor.sponsorBlockManualSkipOnFullVideo",
    "sponsor.sponsorBlockSkipNonMusicOnlyOnMusicVideos",
    "sponsor.sponsorBlockMuteInsteadOfSkip",
}
KEY = re.compile(r"[a-z][A-Za-z0-9]*(?:\.[A-Za-z0-9]+)+")
LITERAL = re.compile(r'"(' + KEY.pattern + r')"')
PLACEHOLDER = re.compile(r"%%|%(?:([0-9]+)\$)?(@|lld|ld|d|s|f|g)")


def signature(value):
    """Compare argument positions and types; allow positional reordering."""
    implicit = 0
    arguments = []
    for match in PLACEHOLDER.finditer(value):
        if match.group() == "%%":
            continue
        position, kind = match.groups()
        if position is None:
            implicit += 1
            position = implicit
        arguments.append((int(position), kind))
    return tuple(sorted(arguments))


def string_units(spec):
    """Visit normal string units and Xcode plural/device variations."""
    if "stringUnit" in spec:
        yield spec["stringUnit"]
    for variation in spec.get("variations", {}).values():
        for entry in variation.values():
            yield from string_units(entry)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--strict-unused", action="store_true",
                        help="fail on unreferenced catalog keys after manual review")
    args = parser.parse_args()
    catalog = json.loads(FILE.read_text(encoding="utf-8"))
    source = catalog.get("sourceLanguage")
    strings = catalog.get("strings", {})
    if source != "de" or not strings:
        sys.exit("Invalid catalog: German must be the source language")

    errors = []
    languages = REQUIRED_LANGUAGES | {
        lang for spec in strings.values()
        for lang in spec.get("localizations", {})
    }
    for key, spec in strings.items():
        if not KEY.fullmatch(key):
            errors.append(f"{key}: semantic key required")
        localized = spec.get("localizations", {})
        source_units = list(string_units(localized.get(source, {})))
        signatures = {
            signature(unit["value"]) for unit in source_units
            if isinstance(unit.get("value"), str) and unit["value"].strip()
        }
        if not signatures:
            errors.append(f"{key}: missing German source text")

        for lang in sorted(languages):
            units = list(string_units(localized.get(lang, {})))
            if not units:
                errors.append(f"{key}/{lang}: missing translation")
                continue
            for unit in units:
                value = unit.get("value")
                if not isinstance(value, str) or not value.strip():
                    errors.append(f"{key}/{lang}: empty translation")
                    continue
                if unit.get("state") != "translated":
                    errors.append(f"{key}/{lang}: translation not marked translated")
                if signatures and signature(value) not in signatures:
                    errors.append(f"{key}/{lang}: incompatible printf arguments")

    # Read all production Swift files, including nested source directories
    # and shared/extension targets. Tests intentionally use invalid keys.
    namespaces = NAMESPACES | {key.split(".", 1)[0] for key in strings}
    references = {}
    files = sorted(path for directory in SOURCE_DIRS
                   for path in (ROOT / directory).rglob("*.swift"))
    for path in files:
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            for key in LITERAL.findall(line):
                if key.split(".", 1)[0] in namespaces and key not in TECHNICAL_IDENTIFIERS:
                    references.setdefault(key, (path.relative_to(ROOT), number))
    for key in sorted(references.keys() - strings.keys()):
        path, number = references[key]
        errors.append(f"{path}:{number}: missing catalog entry {key}")

    # A literal scan is not a proof of dead code: dynamic lookups and
    # resource-only references need manual review before deletion.
    unused = sorted(strings.keys() - references.keys())
    print(f"Catalog: {len(strings)} keys, {len(languages)} languages: {sorted(languages)}")
    print(f"Scanned {len(files)} Swift files; {len(unused)} unreferenced key candidates")
    for key in unused:
        print(f"UNUSED CANDIDATE: {key}")
    if args.strict_unused and unused:
        errors.append("Unreferenced localization keys require review")
    if errors:
        print("\n".join("ERROR: " + error for error in errors))
        return 1
    print("Translation resource validation passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())

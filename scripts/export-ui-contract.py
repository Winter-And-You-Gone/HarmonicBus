#!/usr/bin/env python3
"""Extract the Flutter `Strings.zh` / `Strings.en` tables into JSON.

This is the first half of the cross-platform UI contract (docs/ui-contract.md):
the Flutter side is the single source of truth for user-facing copy, and this
script mirrors it into `ui-contract/strings.<locale>.json`. The ArkTS side then
generates its own constants from the same JSON, so the two UIs cannot drift.

Run from the repository root:  python scripts/export-ui-contract.py
"""

import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STRINGS_DART = os.path.join(ROOT, "app", "lib", "src", "l10n", "strings.dart")
OUT_DIR = os.path.join(ROOT, "ui-contract")

# Matches `key: 'value',` including escaped quotes/backslashes inside the value.
ENTRY_RE = re.compile(r"^\s*(\w+):\s*'((?:[^'\\]|\\.)*)'\s*,", re.MULTILINE)


def parse_strings(src: str, marker: str) -> dict[str, str]:
    """Parse one `static const Strings <locale> = Strings(...)` block.

    `marker` ends at the opening parenthesis. Scans forward tracking nesting so
    an apostrophe inside a value cannot terminate the block early.
    """
    start = src.index(marker) + len(marker) - 1  # at '('
    depth = 0
    i = start
    while i < len(src):
        ch = src[i]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                break
        i += 1
    else:
        raise ValueError(f"unbalanced parentheses after {marker!r}")
    body = src[start + 1 : i]

    out: dict[str, str] = {}
    for match in ENTRY_RE.finditer(body):
        key, raw = match.group(1), match.group(2)
        # Undo Dart single-quoted string escapes: \' and \\ only (the tables
        # contain no other escape sequences).
        value = raw.replace("\\\\", "\x00").replace("\\'", "'").replace("\x00", "\\")
        out[key] = value
    return out


def main() -> int:
    src = open(STRINGS_DART, encoding="utf-8").read()
    zh = parse_strings(src, "static const Strings zh = Strings(")
    en = parse_strings(src, "static const Strings en = Strings(")

    problems = []
    if not zh:
        problems.append("zh table parsed empty")
    if set(zh) != set(en):
        only_zh = sorted(set(zh) - set(en))
        only_en = sorted(set(en) - set(zh))
        if only_zh:
            problems.append(f"keys only in zh: {only_zh}")
        if only_en:
            problems.append(f"keys only in en: {only_en}")
    if problems:
        print("UI contract export FAILED:", file=sys.stderr)
        for p in problems:
            print(f"  - {p}", file=sys.stderr)
        return 1

    os.makedirs(OUT_DIR, exist_ok=True)
    for locale, table in (("zh", zh), ("en", en)):
        path = os.path.join(OUT_DIR, f"strings.{locale}.json")
        rendered = json.dumps(table, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        if os.path.exists(path):
            with open(path, encoding="utf-8", newline="") as fh:
                existing = fh.read().replace("\r\n", "\n")
            if existing == rendered:
                print(f"up to date: {path} ({len(table)} keys)")
                continue
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(rendered)
        print(f"wrote {path} ({len(table)} keys)")

    print(f"ok: {len(zh)} keys, zh/en symmetric")
    return 0


if __name__ == "__main__":
    sys.exit(main())

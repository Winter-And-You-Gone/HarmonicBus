#!/usr/bin/env python3
"""Check that every Kotlin `external fun` has a matching Rust JNI export.

Why this exists
---------------
JNI resolves native methods by *mangled name*:
    Java_<package dots -> underscores>_<Class>_<method>
with `_` inside any component escaped as `_1`.

Nothing checks that at build time. On 2026-11-07 the Android package was renamed
to `xyz.haoea.harmonicbus` (commit 895715a) but `crates/hb_bridge/src/session/`
still exported `Java_dev_harmonicbus_harmonic_1bus_...`. `System.loadLibrary`
succeeds either way — the failure only shows up when a native method is first
called, as `UnsatisfiedLinkError` (an Error, not an Exception). That crashed the
app the moment the user granted screen-capture consent.

This script fails the gate when the two sides drift apart in either direction
(missing symbol, or an exported symbol nobody calls).

Run: python scripts/check-jni-symbols.py [--check]
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
KOTLIN_ROOTS = [REPO / "app" / "android" / "app" / "src" / "main" / "kotlin"]
RUST_ROOTS = [REPO / "crates"]

PACKAGE_RE = re.compile(r"^package\s+([\w.]+)", re.MULTILINE)
TYPE_RE = re.compile(r"^(?:internal\s+|private\s+)?(?:object|class)\s+(\w+)", re.MULTILINE)
EXTERNAL_RE = re.compile(r"\bexternal\s+fun\s+(\w+)\s*\(")
RUST_SYMBOL_RE = re.compile(r"\bfn\s+(Java_[\w]+)\s*\(")


def mangle(component: str) -> str:
    """JNI escape for one name component (`_` must become `_1`)."""
    return component.replace("_", "_1")


def expected_symbols() -> dict[str, str]:
    """mangled symbol -> "file:line" (where the Kotlin declaration lives)."""
    out: dict[str, str] = {}
    for root in KOTLIN_ROOTS:
        if not root.exists():
            continue
        for path in root.rglob("*.kt"):
            text = path.read_text(encoding="utf-8")
            pkg = PACKAGE_RE.search(text)
            if not pkg:
                continue
            pkg_part = "_".join(mangle(p) for p in pkg.group(1).split("."))
            # One file may contain several types; attribute each external fun to
            # the nearest preceding type declaration.
            type_hits = [(m.start(), m.group(1)) for m in TYPE_RE.finditer(text)]
            for m in EXTERNAL_RE.finditer(text):
                owner = None
                for pos, name in type_hits:
                    if pos < m.start():
                        owner = name
                if owner is None:
                    continue
                line = text.count("\n", 0, m.start()) + 1
                symbol = f"Java_{pkg_part}_{mangle(owner)}_{mangle(m.group(1))}"
                out[symbol] = f"{path.relative_to(REPO)}:{line}"
    return out


def rust_symbols() -> dict[str, str]:
    out: dict[str, str] = {}
    for root in RUST_ROOTS:
        for path in root.rglob("*.rs"):
            if "target" in path.parts:
                continue
            text = path.read_text(encoding="utf-8", errors="replace")
            for m in RUST_SYMBOL_RE.finditer(text):
                line = text.count("\n", 0, m.start()) + 1
                out[m.group(1)] = f"{path.relative_to(REPO)}:{line}"
    return out


def main() -> int:
    expected = expected_symbols()
    actual = rust_symbols()

    missing = sorted(s for s in expected if s not in actual)
    orphan = sorted(s for s in actual if s not in expected)

    print(f"kotlin external funs: {len(expected)}, rust JNI exports: {len(actual)}")

    ok = True
    if missing:
        ok = False
        print("\nMISSING in Rust (Kotlin would throw UnsatisfiedLinkError):")
        for s in missing:
            print(f"  {s}\n    declared at {expected[s]}")
    if orphan:
        ok = False
        print("\nORPHAN in Rust (no Kotlin caller; stale package/class name?):")
        for s in orphan:
            print(f"  {s}\n    exported at {actual[s]}")

    if not ok:
        print("\nJNI symbol check FAILED")
        return 1

    print("JNI symbol check OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())

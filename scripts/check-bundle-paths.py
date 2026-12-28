#!/usr/bin/env python3
"""Reject developer paths in release payloads without printing those paths in CI."""
import os
from pathlib import Path
import sys


def check(bundle: Path) -> None:
    roots = {Path.home(), Path(__file__).resolve().parent.parent}
    prefixes = {(str(root) + "/").encode(codec)
                for root in roots if root != Path("/")
                for codec in ("utf-8", "utf-16-le", "utf-16-be")}
    if not bundle.is_dir():
        raise SystemExit("Missing release bundle")
    failures = []
    for file in bundle.rglob("*"):
        if file.is_symlink():
            data = os.fsencode(os.readlink(file))
        elif file.is_file():
            data = file.read_bytes()
        else:
            continue
        if any(prefix in data for prefix in prefixes):
            failures.append(str(file.relative_to(bundle)))
    if failures:
        raise SystemExit("Local build paths found in " + ", ".join(failures))


if __name__ == "__main__":
    check(Path(sys.argv[1]))

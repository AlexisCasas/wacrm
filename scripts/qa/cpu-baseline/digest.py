#!/usr/bin/env python3
"""Per-category digests of a fingerprint listing (stdin) -> `category <tab> count <tab> md5`."""
import hashlib
import sys


def digests(lines):
    groups = {}
    for line in lines:
        line = line.rstrip("\n")
        if line.count("\t") != 2:
            continue
        category = line.split("\t", 1)[0]
        groups.setdefault(category, []).append(line)
    return {c: (len(v), hashlib.md5("\n".join(sorted(v)).encode()).hexdigest()) for c, v in groups.items()}


if __name__ == "__main__":
    for category, (count, value) in sorted(digests(sys.stdin).items()):
        print(f"{category}\t{count}\t{value}")

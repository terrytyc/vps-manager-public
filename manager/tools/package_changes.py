"""Compare package-manager snapshots. Never parse package scripts or apt output for push text."""
from pathlib import Path
from collections import defaultdict
import re
import sys


def inventory(path):
    rows = defaultdict(set)
    for line in Path(path).read_text().splitlines():
        name, version = line.split("\t")
        if not (re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.+:_~-]{0,199}", name) and
                re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.+:_~^%-]{0,199}", version)):
            raise ValueError("invalid package metadata")
        rows[name].add(version)
    if not rows:
        raise ValueError("empty package inventory")
    return rows


try:
    old, new = map(inventory, sys.argv[1:])
except (OSError, ValueError):
    sys.exit(1)
for name in sorted(old.keys() | new.keys()):
    left, right = old[name] - new[name], new[name] - old[name]
    if left or right:
        before = ", ".join(sorted(left)) or "新增"
        after = ", ".join(sorted(right)) or "已移除"
        print(f"{name}　{before} → {after}")

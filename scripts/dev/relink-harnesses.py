#!/usr/bin/env python3
"""Repair the harness symlinks under Tools/harness/ and build/ after files move inside Sources/, Tools/ or Tests/.
A dangling link is pointed at the file (or directory) of the same name; ambiguous or missing
names are reported and left alone. Usage: scripts/dev/relink-harnesses.py [--dry-run]"""
import os, sys
root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
dry = "--dry-run" in sys.argv
index = {}
for top in ("Sources", "Tools", "Tests"):
    for d, dirs, files in os.walk(os.path.join(root, top)):
        # the harnesses' own links and build output are not targets
        dirs[:] = [x for x in dirs if not x.startswith(".build")]
        for n in dirs + files:
            if not os.path.islink(os.path.join(d, n)):
                index.setdefault(n, []).append(os.path.join(d, n))
fixed = bad = 0
def walk_links():
    for top in ("Tools/harness", "build"):
        for d, dirs, files in os.walk(os.path.join(root, top)):
            dirs[:] = [x for x in dirs if not x.startswith(".build") and not x.startswith(("freerdp", "deps"))]
            yield d, dirs, files
for d, dirs, files in walk_links():
    dirs[:] = [x for x in dirs if not x.startswith(".build") and not x.startswith(("freerdp", "deps"))]
    for n in list(dirs) + files:
        p = os.path.join(d, n)
        if not os.path.islink(p) or os.path.exists(p):
            continue
        want = os.path.basename(os.readlink(p).rstrip("/"))
        hits = index.get(want, [])
        if len(hits) != 1:
            bad += 1; print("UNRESOLVED", os.path.relpath(p, root), "->", os.readlink(p), f"({len(hits)} candidates)"); continue
        rel = os.path.relpath(hits[0], d)
        print("relink", os.path.relpath(p, root), "->", rel)
        if not dry:
            os.remove(p); os.symlink(rel, p)
        fixed += 1
print(f"{fixed} relinked, {bad} unresolved")
sys.exit(1 if bad else 0)

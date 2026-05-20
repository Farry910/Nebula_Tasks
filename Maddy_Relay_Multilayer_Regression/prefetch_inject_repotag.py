#!/usr/bin/env python3
"""Rewrite manifest.json in a docker save archive so docker-archive has a RepoTags name.

Skopeo leaves RepoTags as []; old ctr can then create no (or unhelpful) image refs. Run at build
time in the prefetch image stage, or as a fallback in setup.
"""
import io
import json
import os
import sys
import tarfile


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: prefetch_inject_repotag.py <docker-save.tar> <full-ref>", file=sys.stderr)
        return 2
    path = sys.argv[1]
    repotag = sys.argv[2]
    if not os.path.isfile(path):
        return 0
    tmp = f"{path}.new"
    with tarfile.open(path, "r:") as old, tarfile.open(tmp, "w:") as new:
        for m in old.getmembers():
            if m.name == "manifest.json" and m.isfile():
                raw0 = old.extractfile(m).read()
                j = json.loads(raw0.decode("utf-8", errors="replace"))
                if isinstance(j, list) and j:
                    j[0]["RepoTags"] = [repotag]
                raw = (json.dumps(j) + "\n").encode("utf-8")
                m.size = len(raw)
                new.addfile(m, io.BytesIO(raw))
            elif m.isfile():
                f = old.extractfile(m)
                if f is not None:
                    new.addfile(m, f)
            else:
                new.addfile(m)
    os.replace(tmp, path)
    print(f"prefetch_inject_repotag: {path} -> [{repotag}]", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

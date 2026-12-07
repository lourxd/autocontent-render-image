#!/usr/bin/env python3
"""Every entry of a container's filesystem, one line each, for comparing two images.

  docker export <container> | split/listing.py > files.txt
      path, type, mode, uid:gid, mtime, size, link target, SHA-256 of the data (sorted by path)
  split/listing.py --compare <a.txt> <b.txt>
      exits 1 unless the two are the same. What Docker itself makes in each new container (/.dockerenv, /etc/hosts,
      /etc/hostname, /etc/resolv.conf, /etc/mtab, /dev, /proc, /sys, and so /, /etc and /dev) may differ in time only.
"""

import hashlib
import sys
import tarfile

DOCKER_MADE = {"", ".dockerenv", "etc", "etc/hostname", "etc/hosts", "etc/resolv.conf", "etc/mtab", "dev",
               "dev/console", "dev/pts", "dev/shm", "proc", "sys"}
FIELDS = ["path", "type", "mode", "owner", "mtime", "size", "link", "sha256"]


def listing():
    rows = []
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as t:
        for m in t:
            data = ""
            if m.isreg():
                h = hashlib.sha256()
                f = t.extractfile(m)
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    h.update(chunk)
                data = h.hexdigest()
            path = m.name[2:] if m.name.startswith("./") else m.name
            path = "" if path in (".", "") else path.rstrip("/")
            rows.append([path, m.type.decode() or "0", oct(m.mode), f"{m.uid}:{m.gid}", str(m.mtime), str(m.size),
                         m.linkname, data])
    for r in sorted(rows):
        print("\t".join(r))


def load(path):
    out = {}
    for line in open(path, encoding="utf-8", errors="surrogateescape"):
        r = line.rstrip("\n").split("\t")
        out[r[0]] = r
    return out


def compare(a_path, b_path):
    a, b = load(a_path), load(b_path)
    bad, allowed = [], []
    for p in sorted(set(a) | set(b)):
        if p not in a or p not in b:
            bad.append(f"only in {a_path if p in a else b_path}: /{p}")
            continue
        diff = [f for f, x, y in zip(FIELDS, a[p], b[p]) if x != y]
        if not diff:
            continue
        line = f"/{p}: " + ", ".join(f"{f} {x} vs {y}" for f, x, y in zip(FIELDS, a[p], b[p]) if x != y)
        (allowed if p in DOCKER_MADE and diff == ["mtime"] else bad).append(line)
    print(f"{len(a)} entries in {a_path}, {len(b)} in {b_path}")
    for line in allowed:
        print(f"  made by Docker in each container, time only: {line}")
    for line in bad:
        print(f"  DIFFERS {line}")
    print("the same files, modes, owners, times, sizes, link targets and contents" if not bad else
          f"{len(bad)} entries differ")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--compare"]:
        compare(sys.argv[2], sys.argv[3])
    else:
        listing()

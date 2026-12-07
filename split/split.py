#!/usr/bin/env python3
"""blender-<version>-split: the slim image with its one Blender layer cut into several, nothing else changed.

The slim image (pinned below by digest) is not rebuilt: a rebuild would bring that day's Ubuntu packages and a new
ffmpeg build. Every other layer is the very same blob (same digest), the config is the same but for rootfs.diff_ids
and the history line of the Blender layer. The Blender layer's tar is cut at its entries' boundaries: each part holds
whole entries copied byte for byte (headers, PAX records, data), plus copies of the directory entries above them
(opt/, opt/blender/, ...), so the parts unpacked one over another give the same files, modes, owners and times as
the one layer did. The script checks that before it writes anything:
  - the original's entries, concatenated, are the original tar (the cut points are right);
  - every entry is in exactly one part, but for directories, which are in each part below them, byte-identical;
  - each part, read back, has the entries it should, with the same header and data hashes.

  split/split.py <out-dir>        writes an OCI image layout to <out-dir> (index.json: the one manifest, tagged),
                                  with a manifest.json for `docker load`

Reads the slim image anonymously from ghcr.io. Pushes nothing.
"""

import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import urllib.request

REPO = "lourxd/autocontent-render"
# ghcr.io/lourxd/autocontent-render:blender-5.2.3-slim as pods use it (2026-12-02, commit 142a976).
SOURCE = "sha256:523ef2135cbcfd94068dec74421d6587ddb97ab8174e85dc58e7da1aa857b7fc"
SOURCE_TAG = "blender-5.2.3-slim"
TAG = "blender-5.2.3-split"
BLENDER_LAYER = 1  # index in the manifest's layers (0 is Ubuntu)
BLENDER_HISTORY = "COPY /opt/blender /opt/blender # buildkit"
ZSTD = "application/vnd.oci.image.layer.v1.tar+zstd"
ROOT = "opt/blender/"

# The parts, in layer order. A file goes to the first part whose test says yes (paths below opt/blender/).
LIB_A = re.compile(r"^lib/(libusd_ms\.so|liboslexec\.so.*|liboslcomp\.so.*|libopenvdb\.so.*)$")
LIB_B = re.compile(r"^lib/(libOpenImageDenoise_core\.so.*|libcycles_kernel_oneapi_aot\.so)$")
SERIES = r"[0-9]+\.[0-9]+"
PARTS = [
    ("blender binary and top-level files", lambda r: not r.startswith("lib/") and not re.match(SERIES + "/", r)),
    ("lib: USD, OSL, OpenVDB", lambda r: bool(LIB_A.match(r))),
    ("lib: Open Image Denoise core, Cycles oneAPI", lambda r: bool(LIB_B.match(r))),
    ("lib: the rest", lambda r: r.startswith("lib/")),
    ("<series>/python", lambda r: bool(re.match(SERIES + "/python/", r))),
    ("<series>: datafiles, scripts, the rest", lambda r: bool(re.match(SERIES + "/", r))),
]


def token():
    with urllib.request.urlopen(f"https://ghcr.io/token?scope=repository:{REPO}:pull") as r:
        return json.load(r)["token"]


def get(path, accept=None):
    headers = {"Authorization": f"Bearer {token()}"}
    if accept:
        headers["Accept"] = accept
    with urllib.request.urlopen(urllib.request.Request(f"https://ghcr.io/v2/{REPO}/{path}", headers=headers)) as r:
        return r.read()


def blob(digest):
    data = get(f"blobs/{digest}")
    if "sha256:" + hashlib.sha256(data).hexdigest() != digest:
        sys.exit(f"blob {digest}: its bytes don't hash to it")
    return data


def sha(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def part_of(name):
    rel = name[len(ROOT):].lstrip("/")
    for i, (_, test) in enumerate(PARTS):
        if test(rel):
            return i
    sys.exit(f"no part for {name}")


def entries(tar_bytes):
    """[(name, is_dir, raw bytes of the whole entry)] in tar order, and where the last entry ends."""
    out, end = [], 0
    with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:") as t:
        members = t.getmembers()
    for i, m in enumerate(members):
        start = m.offset  # the first header block, PAX/GNU long-name records included
        if start != end:
            sys.exit(f"entry {m.name} starts at {start}, the previous one ended at {end}")
        end = m.offset_data + (-(-m.size // 512) * 512 if m.isreg() else 0)
        out.append((m.name.rstrip("/"), m.isdir(), m.type, tar_bytes[start:end]))
    return out, end


def main():
    out_dir = sys.argv[1]
    manifest_raw = get(f"manifests/{SOURCE}", "application/vnd.oci.image.manifest.v1+json")
    if sha(manifest_raw) != SOURCE:
        sys.exit("the source manifest doesn't hash to its digest")
    manifest = json.loads(manifest_raw)
    config_raw = blob(manifest["config"]["digest"])
    config = json.loads(config_raw)
    layer = manifest["layers"][BLENDER_LAYER]
    history_layers = [i for i, h in enumerate(config["history"]) if not h.get("empty_layer")]
    blender_history = history_layers[BLENDER_LAYER]
    if config["history"][blender_history]["created_by"] != BLENDER_HISTORY or layer["mediaType"] != ZSTD:
        sys.exit("layer %d isn't the Blender COPY: %s" % (BLENDER_LAYER, config["history"][blender_history]))
    tar = subprocess.run(["zstd", "-dc"], input=blob(layer["digest"]), capture_output=True, check=True).stdout
    if sha(tar) != config["rootfs"]["diff_ids"][BLENDER_LAYER]:
        sys.exit("the Blender layer doesn't unpack to its diff_id")

    ents, end = entries(tar)
    if b"".join(e[3] for e in ents) != tar[:end] or tar[end:].strip(b"\0"):
        sys.exit("the entries, put back together, aren't the layer")
    names = [e[0] for e in ents]
    if len(set(names)) != len(names):
        sys.exit("an entry is in the layer twice")
    if any(e[2] in (tarfile.LNKTYPE,) for e in ents) or any(".wh." in n for n in names):
        sys.exit("hard links or whiteouts in the layer: this cut doesn't handle them")
    if any(not (n + "/").startswith(ROOT) and n != "opt" for n in names):
        sys.exit("an entry outside /opt/blender")

    # Files (and links) to their part; each directory to every part with something at or below it.
    parts = [[] for _ in PARTS]
    owner = {}
    for name, is_dir, _, _ in ents:
        if not is_dir:
            owner[name] = {part_of(name)}
    dirs = {name for name, is_dir, _, _ in ents if is_dir}
    for d in dirs:
        below = {p for f, ps in owner.items() if f.startswith(d + "/") for p in ps}
        owner[d] = below or {part_of(d + "/") if (d + "/").startswith(ROOT) and d + "/" != ROOT else 0}
    for e in ents:
        for p in sorted(owner[e[0]]):
            parts[p].append(e)

    # Checks: every file in exactly one part, every entry somewhere, and each part's bytes are its entries'.
    for name, is_dir, _, _ in ents:
        n = sum(name in {x[0] for x in part} for part in parts)
        if n == 0 or (not is_dir and n != 1):
            sys.exit(f"{name} is in {n} parts")

    os.makedirs(os.path.join(out_dir, "blobs", "sha256"), exist_ok=True)

    def put(data):
        d = sha(data)
        with open(os.path.join(out_dir, "blobs", "sha256", d[7:]), "wb") as f:
            f.write(data)
        return d

    new_layers, diff_ids, report = [], [], []
    for i, (what, _) in enumerate(PARTS):
        body = b"".join(e[3] for e in parts[i]) + b"\0" * 1024
        back, _ = entries(body)
        if [(n, hashlib.sha256(raw).digest()) for n, _, _, raw in back] != \
           [(n, hashlib.sha256(raw).digest()) for n, _, _, raw in parts[i]]:
            sys.exit(f"part {i + 1} doesn't read back as its entries")
        packed = subprocess.run(["zstd", "-19", "-T0", "-q", "-c"], input=body, capture_output=True, check=True).stdout
        if subprocess.run(["zstd", "-dc"], input=packed, capture_output=True, check=True).stdout != body:
            sys.exit(f"part {i + 1}: zstd round trip")
        new_layers.append({"mediaType": ZSTD, "digest": put(packed), "size": len(packed)})
        diff_ids.append(sha(body))
        files = sum(not e[1] for e in parts[i])
        report.append(f"part {i + 1}: {len(packed) / 1e6:6.1f} MB zstd, {len(body) / 1e6:6.1f} MB tar, "
                      f"{files:5d} files/links  {what}")

    # Every other layer as it is (same blobs), the config changed only where the layer list is.
    for j, l in enumerate(manifest["layers"]):
        if j != BLENDER_LAYER:
            if put(blob(l["digest"])) != l["digest"]:
                sys.exit("a layer changed on the way")
    original = config["history"][blender_history]
    config["history"][blender_history:blender_history + 1] = [
        {**original, "created_by": f"{BLENDER_HISTORY} (part {i + 1} of {len(PARTS)}: {what})",
         "comment": f"split from {layer['digest']}"} for i, (what, _) in enumerate(PARTS)]
    config["rootfs"]["diff_ids"][BLENDER_LAYER:BLENDER_LAYER + 1] = diff_ids
    config_new = json.dumps(config, separators=(",", ":")).encode()
    manifest["layers"][BLENDER_LAYER:BLENDER_LAYER + 1] = new_layers
    manifest["config"] = {**manifest["config"], "digest": put(config_new), "size": len(config_new)}
    manifest_new = json.dumps(manifest, indent=2).encode()
    digest = put(manifest_new)

    with open(os.path.join(out_dir, "oci-layout"), "w") as f:
        json.dump({"imageLayoutVersion": "1.0.0"}, f)
    with open(os.path.join(out_dir, "index.json"), "w") as f:
        json.dump({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": [
            {"mediaType": manifest["mediaType"], "digest": digest, "size": len(manifest_new),
             "annotations": {"org.opencontainers.image.ref.name": TAG}}]}, f, indent=2)

    # For `docker load` (Docker before 25 reads only this, not index.json): the same config and layer blobs.
    with open(os.path.join(out_dir, "manifest.json"), "w") as f:
        json.dump([{"Config": "blobs/sha256/" + manifest["config"]["digest"][7:], "RepoTags": [],
                    "Layers": ["blobs/sha256/" + l["digest"][7:] for l in manifest["layers"]]}], f, indent=2)

    print(f"source: ghcr.io/{REPO}@{SOURCE} ({SOURCE_TAG})")
    print(f"Blender layer {layer['digest']}: {layer['size'] / 1e6:.1f} MB zstd, {len(tar) / 1e6:.1f} MB tar, "
          f"{len(ents)} entries")
    print("\n".join(report))
    total = sum(l["size"] for l in manifest["layers"])
    print(f"{TAG}: manifest {digest}, config {manifest['config']['digest']}, "
          f"{len(manifest['layers'])} layers, {total / 1e6:.1f} MB")
    with open(os.path.join(out_dir, "digest"), "w") as f:
        f.write(digest + "\n")


if __name__ == "__main__":
    main()

#!/usr/bin/env bash
# Runs inside the image, without a GPU (tests/smoke.sh mounts this folder at /tests): what the cloud render needs is
# there and works, and nothing can fall back to software rendering.
set -euo pipefail

ok() { printf 'ok   %s\n' "$*"; }
fail() {
  printf 'FAIL %s\n' "$*" >&2
  exit 1
}

# Blender 5.2.3 at /opt/blender, on PATH, and able to run Python headless.
version=$(blender --version 2>/dev/null) || fail "blender --version failed: $version"
first=${version%%$'\n'*}
# 5.2 is an LTS series: "Blender 5.2.3 LTS".
case "$first" in "Blender 5.2.3" | "Blender 5.2.3 "*) ;; *) fail "blender --version says '$first'" ;; esac
[ "$(readlink -f /usr/local/bin/blender)" = /opt/blender/blender ] || fail "/usr/local/bin/blender isn't /opt/blender/blender"
ok "$first at /opt/blender"
out=$(blender -b --factory-startup -noaudio --python-expr 'import bpy; print("BPY_OK", bpy.app.version_string)' 2>&1) \
  || fail "headless Blender failed: $out"
grep -q '^BPY_OK 5\.2\.3' <<<"$out" || fail "headless Blender didn't run its Python: $out"
ok "headless Blender runs Python"

# What studio3d's engine imports inside Blender (and the C modules under them), with factory settings: the Cycles
# add-on still enabled and loaded (the slim image has no Cycles GPU kernels), and nothing raising at startup.
out=$(blender -b --factory-startup -noaudio --python-exit-code 1 --python-expr '
import importlib, bpy
mods = ["bpy", "bmesh", "mathutils", "mathutils.bvhtree", "mathutils.kdtree", "mathutils.noise", "gpu", "gpu_extras",
        "bpy_extras.object_utils", "numpy", "_cycles", "json", "hashlib", "ssl", "urllib.request", "zlib", "lzma",
        "bz2", "sqlite3", "ctypes", "fcntl", "traceback", "contextlib", "glob", "importlib.util", "tempfile",
        "random", "concurrent.futures", "multiprocessing", "statistics", "wave", "unicodedata", "struct", "base64"]
for m in mods:
    importlib.import_module(m)
assert "cycles" in bpy.context.preferences.addons.keys(), list(bpy.context.preferences.addons.keys())
import numpy
print("IMPORTS_OK", len(mods), "modules, numpy", numpy.__version__, "| add-ons:", " ".join(sorted(bpy.context.preferences.addons.keys())))
' 2>&1) || fail "Blender's imports failed: $out"
grep -q '^IMPORTS_OK' <<<"$out" || fail "Blender's import check didn't finish: $out"
if grep -q 'Traceback' <<<"$out"; then fail "a Traceback in headless Blender: $out"; fi
ok "$(grep -m1 '^IMPORTS_OK' <<<"$out" | sed 's/^IMPORTS_OK/Blender imports/')"

# Every library Blender, its bundled libraries, ffmpeg and ffprobe link to is in the image. Allowed missing: the
# NVIDIA driver's libcuda (the container runtime brings it), and AMD's HIP and Intel's Level Zero loaders, for GPUs
# this image never sees (only blender-5.2.3 still has the modules that link to them).
shopt -s nullglob
missing=$( { ldd /opt/blender/blender
  for f in /opt/blender/lib/*.so*; do LD_LIBRARY_PATH=/opt/blender/lib ldd "$f"; done
  for f in "$(command -v ffmpeg)" "$(command -v ffprobe)" /usr/local/lib/*.so*; do ldd "$f"; done; } 2>/dev/null \
  | awk '/not found/ {print $1}' | sort -u \
  | grep -vE '^(libcuda\.so\.1|libamdhip64\.so\.[0-9]+|libze_loader\.so\.1)$' | tr '\n' ' ' || true)
shopt -u nullglob
[ -z "$missing" ] || fail "libraries missing (ldd): $missing"
ok "ldd: every library Blender, ffmpeg and ffprobe link to is there (but the driver's libcuda)"

# Python for the pipeline.
out=$(python3 -c 'import sys, yaml, numpy; print(sys.version.split()[0], "yaml", yaml.__version__, "numpy", numpy.__version__)') \
  || fail "python3 can't import yaml and numpy"
ok "python3 $out"

# HTTPS with the system's CA certificates: the pod downloads the project from Cloudflare R2 with python3's urllib
# (pipeline.remote fetch), and curl must speak HTTPS too. An HTTP answer of any status means the TLS handshake and
# the certificate check went through (www.cloudflare.com answers Python-urllib's User-Agent with 403); a TLS or
# network failure fails the test.
status=$(dpkg -s ca-certificates 2>/dev/null || true)
grep -qx 'Status: install ok installed' <<<"$status" || fail "ca-certificates isn't installed"
[ -s /etc/ssl/certs/ca-certificates.crt ] || fail "/etc/ssl/certs/ca-certificates.crt is missing or empty"
out=$(python3 -c '
import ssl, urllib.error, urllib.request
try:
    urllib.request.urlopen("https://www.cloudflare.com", timeout=20).read(64)
    print("200")
except urllib.error.HTTPError as e:
    print(f"HTTP {e.code}, after a verified TLS handshake")
print("CA file", ssl.get_default_verify_paths().openssl_cafile)
' 2>&1) || fail "python3 can't fetch https://www.cloudflare.com: $out"
ok "python3 urllib over HTTPS: $(tr '\n' ' ' <<<"$out")"
set +e
curl -fsS -o /dev/null https://www.cloudflare.com
code=$?
set -e
case $code in
  0) ok "curl -fsS https://www.cloudflare.com" ;;
  22) ok "curl over HTTPS: an HTTP error status, after a verified TLS handshake" ;;
  *) fail "curl -fsS https://www.cloudflare.com failed (exit $code)" ;;
esac

# ffmpeg, and the encoder the pipeline uses (libx264, yuv420p, faststart).
version=$(ffmpeg -version) || fail "ffmpeg -version failed"
ok "${version%%$'\n'*}"
ffmpeg -v error -f lavfi -i testsrc=size=128x128:rate=30 -t 1 -c:v libx264 -preset veryfast -crf 18 \
  -pix_fmt yuv420p -movflags +faststart -y /tmp/smoke.mp4 || fail "ffmpeg can't encode with libx264"
codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 /tmp/smoke.mp4)
[ "$codec" = h264 ] || fail "the encoded clip is '$codec', not h264"
ok "ffmpeg encodes h264 with libx264"

# The pipeline's own ffmpeg commands: render.py's encode (a PNG sequence with RGBA caption frames laid over it,
# libx264, yuv420p, faststart), and glitch.py's (ffprobe of a frame, frames decoded to gray at a smaller width, a
# PNG written from raw RGB).
mkdir -p /tmp/enc/frames /tmp/enc/overlay
ffmpeg -v error -f lavfi -i testsrc2=size=270x480:rate=30 -frames:v 12 -y /tmp/enc/frames/%05d.png \
  || fail "ffmpeg can't write a PNG sequence"
ffmpeg -v error -f lavfi -i color=c=black@0.5:size=270x480:rate=30,format=rgba -frames:v 12 -y /tmp/enc/overlay/%05d.png \
  || fail "ffmpeg can't write RGBA PNGs"
ffmpeg -y -loglevel error -framerate 30 -i /tmp/enc/frames/%05d.png -framerate 30 -i /tmp/enc/overlay/%05d.png \
  -filter_complex "[0:v][1:v]overlay=format=auto:shortest=1,format=yuv420p[v]" -map "[v]" \
  -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -movflags +faststart /tmp/enc/scene.mp4 \
  || fail "render.py's encode fails"
probe=$(ffprobe -v error -select_streams v:0 -count_frames \
  -show_entries stream=codec_name,pix_fmt,width,height,nb_read_frames -of default=nw=1 /tmp/enc/scene.mp4)
for want in codec_name=h264 pix_fmt=yuv420p width=270 height=480 nb_read_frames=12; do
  grep -qx "$want" <<<"$probe" || fail "render.py's encode made: $(tr '\n' ' ' <<<"$probe")"
done
size=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 /tmp/enc/frames/00001.png)
[ "$size" = "270,480" ] || fail "ffprobe reads a frame as '$size'"
bytes=$(ffmpeg -v error -framerate 30 -start_number 1 -i /tmp/enc/frames/%05d.png -vf scale=90:-2:flags=area \
  -f rawvideo -pix_fmt gray - | wc -c)
[ "$bytes" = $((90 * 160 * 12)) ] || fail "glitch.py's decode gave $bytes bytes"
head -c $((8 * 8 * 3)) /dev/urandom | ffmpeg -v error -y -f rawvideo -pix_fmt rgb24 -s 8x8 -i - \
  -compression_level 3 /tmp/enc/fix.png || fail "glitch.py's PNG write fails"
ok "the pipeline's encode (PNG frames + caption overlay -> libx264 yuv420p, faststart) and glitch.py's ffmpeg calls"

# sshd: no host key in the image, a valid config, key-only root login.
keys=$(find /etc/ssh -name 'ssh_host_*' | tr '\n' ' ')
[ -z "$keys" ] || fail "the image carries SSH host keys: $keys"
ok "no SSH host key in the image"
ssh-keygen -A >/dev/null
mkdir -p /run/sshd
/usr/sbin/sshd -t || fail "sshd -t failed"
config=$(/usr/sbin/sshd -T)
for want in 'port 22' 'pubkeyauthentication yes' 'passwordauthentication no' 'kbdinteractiveauthentication no' \
  'permitemptypasswords no' 'usepam no'; do
  grep -qx "$want" <<<"$config" || fail "sshd -T doesn't say '$want'"
done
grep -Eqx 'permitrootlogin (without-password|prohibit-password)' <<<"$config" || fail "root can log in with a password"
ok "sshd -t passes: root logs in with a key only"

# The rest of the toolbox.
out=$(HOME=/tmp RUNPOD_NO_UPDATE_CHECK=1 runpodctl version) || fail "runpodctl version failed"
grep -q '3\.1\.1' <<<"$out" || fail "runpodctl is '$out', not 3.1.1"
ok "$out"
out=$(/usr/bin/tini --version) || fail "no tini"
ok "$out"
for tool in rsync curl xz pgrep pkill vulkaninfo; do
  command -v "$tool" >/dev/null || fail "$tool is missing"
done
ok "rsync, curl, xz, pgrep, pkill, vulkaninfo"

# Nothing can answer for the GPU in software: Mesa's EGL/GLX entry points are diverted away, there is no software
# Vulkan driver, and no EGL vendor or Vulkan ICD file at all (the NVIDIA runtime brings NVIDIA's).
# (the single quotes keep dpkg-query's own ${fields})
# shellcheck disable=SC2016
bad=$(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' \
  | awk '$1 == "ii" && $2 ~ /^(mesa-vulkan-drivers|libosmesa6|libgl1-amber-dri)$/ {print $2}' | tr '\n' ' ')
[ -z "$bad" ] || fail "software GL/Vulkan drivers in the image: $bad"
vendor=$(find /usr/share/glvnd /etc/glvnd /usr/share/vulkan /etc/vulkan \( -path '*egl_vendor.d/*' -o -path '*icd.d/*' \) 2>/dev/null | tr '\n' ' ' || true)
[ -z "$vendor" ] || fail "EGL vendor or Vulkan ICD files in the image: $vendor"
ldconfig
mesa=$( { find /usr/lib /lib \( -name 'libEGL_mesa.so*' -o -name 'libGLX_mesa.so*' \) -not -path '/usr/lib/mesa-disabled/*' 2>/dev/null; \
  ldconfig -p | grep -E 'lib(EGL|GLX)_mesa'; } | tr '\n' ' ' || true)
[ -z "$mesa" ] || fail "Mesa's EGL/GLX can still be loaded: $mesa"
diverted=$(dpkg-divert --list | grep -c mesa-disabled || true)
[ "$diverted" -ge 3 ] || fail "only $diverted Mesa entry points are diverted"
ok "Mesa can't answer for the GPU ($diverted entry points diverted, no vendor or ICD file, no software Vulkan)"

# The watchdog's off switch.
out=$(AC_WATCHDOG=0 ac-watchdog) || fail "AC_WATCHDOG=0 ac-watchdog failed"
grep -q 'off' <<<"$out" || fail "AC_WATCHDOG=0 ac-watchdog says '$out'"
ok "AC_WATCHDOG=0 turns the watchdog off"

# The self-test without a GPU: every backend must FAIL (a PASS here would be a software renderer), with a JSON
# summary on stdout.
set +e
AC_SELFTEST_TIMEOUT=${AC_SELFTEST_TIMEOUT:-120} AC_SELFTEST_DIR=/tmp/selftest ac-selftest >/tmp/selftest.json 2>/tmp/selftest.err
code=$?
set -e
sed 's/^/     | /' /tmp/selftest.err
[ "$code" = 1 ] || fail "ac-selftest exited $code without a GPU (expected 1)"
python3 - /tmp/selftest.json <<'PY' || fail "ac-selftest's summary isn't what it should be"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["pass"] is False and d["passed"] == [] and d["use"] is None, d
assert list(d["backends"]) == ["default", "vulkan", "opengl"], list(d["backends"])
for name, b in d["backends"].items():
    assert b["verdict"] == "FAIL" and b["why"], (name, b)
print("ok   ac-selftest without a GPU: every backend FAILs, as it must ("
      + "; ".join(f"{n}: {b['why'][0]}" for n, b in d["backends"].items()) + ")")
PY

echo "all smoke tests passed"

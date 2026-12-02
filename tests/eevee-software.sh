#!/usr/bin/env bash
# One EEVEE frame from the image on a machine with Docker and no GPU (GitHub's runners), on Mesa's software OpenGL
# (llvmpipe), and the same frame from a reference image it must render exactly like:
#
#   tests/eevee-software.sh <image> [<reference image>]
#
# The images refuse every software renderer, on purpose (Mesa's EGL and GLX entry points are diverted away), so each
# throwaway container here first puts Mesa's back for itself (dpkg-divert --remove); the images stay as they are.
# The frame is ac-selftest's (a lit, glossy monkey at 256x256, 64 samples, `ac-selftest opengl`), which says FAIL
# here as it must for a software renderer: what counts is that Blender drew a real picture, and that it is the
# reference's, byte for byte. Both containers render at once.
set -euo pipefail

image=${1:?usage: tests/eevee-software.sh <image> [<reference image>]}
reference=${2:-}
out=$(mktemp -d)
trap 'rm -rf "$out" 2>/dev/null || true' EXIT

ok() { printf 'ok   %s\n' "$*"; }
fail() {
  printf 'FAIL %s\n' "$*" >&2
  exit 1
}

# (the single quotes keep the container's own variables)
# shellcheck disable=SC2016
inside='
set -euo pipefail
dpkg-divert --list | sed -n "s|^local diversion of \(.*\) to /usr/lib/mesa-disabled/.*|\1|p" \
  | while read -r f; do dpkg-divert --local --rename --remove "$f" >/dev/null; done
ldconfig
dpkg-query -W -f "Mesa \${Version}\n" libegl-mesa0 > /out/mesa.txt
export EGL_PLATFORM=surfaceless LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe
AC_SELFTEST_DIR=/out AC_SELFTEST_TIMEOUT=1500 ac-selftest opengl > /out/summary.out 2> /out/selftest.err || true
'

render() {
  mkdir -p "$out/$1"
  chmod 777 "$out/$1"
  docker run --rm --entrypoint /bin/bash -v "$out/$1:/out" "$2" -c "$inside" > "$out/$1/docker.log" 2>&1
}

started=$(date +%s)
render image "$image" &
pids=($!)
if [ -n "$reference" ]; then
  render reference "$reference" &
  pids+=($!)
fi
for p in "${pids[@]}"; do wait "$p" || true; done
echo "rendered in $(($(date +%s) - started)) s"

# What the self-test's Blender said about the frame: its GPU, render time, and the picture's mean and spread.
describe() {
  python3 - "$out/$1" <<'PY'
import json, os, sys
d = sys.argv[1]
try:
    s = json.load(open(os.path.join(d, "summary.json")))
    b = s["backends"]["opengl"]
    g = b.get("gpu_module") or {}
    print(f"{open(os.path.join(d, 'mesa.txt')).read().strip()} | {g.get('vendor')} | {g.get('renderer')} | "
          f"render {g.get('render_s')} s | mean {g.get('mean')} stddev {g.get('stddev')} | why: {'; '.join(b['why'])}")
except Exception as e:
    print(f"no summary ({type(e).__name__}: {e})")
PY
}
picture_ok() {
  python3 - "$out/$1/summary.json" <<'PY'
import json, sys
g = json.load(open(sys.argv[1]))["backends"]["opengl"].get("gpu_module") or {}
sys.exit(0 if g.get("stddev", 0) > 0.01 and g.get("size") == [256, 256] else 1)
PY
}
show_logs() {
  for f in docker.log selftest.err opengl.log; do
    [ -f "$out/$1/$f" ] && { printf -- '--- %s: %s (last 40 lines)\n' "$1" "$f"; tail -n 40 "$out/$1/$f"; }
  done
  return 0
}

echo "image:     $(describe image)"
[ -n "$reference" ] && echo "reference: $(describe reference)"
if [ ! -s "$out/image/opengl.png" ] || ! picture_ok image; then
  show_logs image
  fail "EEVEE didn't render a picture in $image"
fi
ok "EEVEE renders in $image ($(sha256sum "$out/image/opengl.png" | cut -c1-16)…)"

if [ -n "$reference" ]; then
  if [ ! -s "$out/reference/opengl.png" ]; then
    show_logs reference
    fail "the reference ($reference) didn't render, so there is nothing to compare with"
  fi
  a=$(sha256sum < "$out/image/opengl.png" | cut -d' ' -f1)
  b=$(sha256sum < "$out/reference/opengl.png" | cut -d' ' -f1)
  [ "$a" = "$b" ] || fail "the frame differs from the reference's ($a vs $b)"
  ok "the same EEVEE frame as $reference, byte for byte (sha256 $a)"
fi

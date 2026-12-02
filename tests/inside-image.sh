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

# Python for the pipeline.
out=$(python3 -c 'import sys, yaml, numpy; print(sys.version.split()[0], "yaml", yaml.__version__, "numpy", numpy.__version__)') \
  || fail "python3 can't import yaml and numpy"
ok "python3 $out"

# ffmpeg, and the encoder the pipeline uses (libx264, yuv420p, faststart).
version=$(ffmpeg -version) || fail "ffmpeg -version failed"
ok "${version%%$'\n'*}"
ffmpeg -v error -f lavfi -i testsrc=size=128x128:rate=30 -t 1 -c:v libx264 -preset veryfast -crf 18 \
  -pix_fmt yuv420p -movflags +faststart -y /tmp/smoke.mp4 || fail "ffmpeg can't encode with libx264"
codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 /tmp/smoke.mp4)
[ "$codec" = h264 ] || fail "the encoded clip is '$codec', not h264"
ok "ffmpeg encodes h264 with libx264"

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

#!/usr/bin/env bash
# Smoke tests of a built image on a machine with Docker and no GPU (GitHub's runners):
#   1. what the image declares: tini then ac-start as the entrypoint, the NVIDIA variables, port 22, its labels;
#   2. inside it (tests/inside-image.sh): blender --version, headless Blender, python3 with yaml and numpy,
#      ffmpeg -version and a libx264 encode, sshd -t with key-only root login, runpodctl, Mesa unable to answer for the GPU, and
#      ac-selftest failing every backend, as it must without a GPU.
#
#   tests/smoke.sh <image>
set -euo pipefail

image=${1:?usage: tests/smoke.sh <image>}
here=$(cd "$(dirname "$0")" && pwd)

ok() { printf 'ok   %s\n' "$*"; }
fail() {
  printf 'FAIL %s\n' "$*" >&2
  exit 1
}

entry=$(docker image inspect -f '{{json .Config.Entrypoint}}' "$image")
[ "$entry" = '["/usr/bin/tini","--","/usr/local/bin/ac-start"]' ] || fail "entrypoint is $entry"
ok "entrypoint $entry"

envs=$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$image")
for want in NVIDIA_DRIVER_CAPABILITIES=all NVIDIA_VISIBLE_DEVICES=all; do
  grep -qx "$want" <<<"$envs" || fail "the image doesn't set $want"
done
ok "NVIDIA_DRIVER_CAPABILITIES=all, NVIDIA_VISIBLE_DEVICES=all"

ports=$(docker image inspect -f '{{json .Config.ExposedPorts}}' "$image")
[[ $ports == *'"22/tcp"'* ]] || fail "port 22 isn't exposed: $ports"
ok "exposes 22/tcp"

label() { docker image inspect -f "{{ index .Config.Labels \"$1\" }}" "$image"; }
[ "$(label org.opencontainers.image.source)" = https://github.com/lourxd/autocontent-render-image ] \
  || fail "org.opencontainers.image.source is '$(label org.opencontainers.image.source)'"
[[ $(label org.opencontainers.image.licenses) == *GPL-3.0-or-later* ]] || fail "no GPL-3.0-or-later in the licenses label"
[[ $(label org.opencontainers.image.description) == *download.blender.org/source/blender-5.2.3.tar.xz* ]] \
  || fail "the description doesn't say where Blender's source is"
ok "labels: source, licenses, description"

docker run --rm --entrypoint /bin/bash -v "$here:/tests:ro" "$image" /tests/inside-image.sh

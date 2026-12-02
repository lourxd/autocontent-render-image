#!/usr/bin/env bash
# Container tests of a built image on a machine with Docker and no GPU (GitHub's runners). Three containers at once:
#   ssh   PUBLIC_KEY with two keys on two lines, AC_WATCHDOG=0: "[ac] ready" and /root/ac/ready; each key logs in
#         as root, a third key doesn't and no password method is offered; rsync works both ways; its host key
#         isn't another container's.
#   idle  the watchdog with AC_IDLE_MINUTES=0.2 (12 s), against tests/fake_runpod.py inside the container: it leaves
#         the pod alone while the heartbeat is touched, then ends it through runpodctl (DELETE /v2/pods/<id> with
#         the pod's key). Its PUBLIC_KEY separates two keys with a literal "\n".
#   max   AC_MAX_HOURS=0.005 (18 s) with a fresh heartbeat throughout, on a pod whose API refuses runpodctl: the
#         watchdog stops the render's process group and Blender, then ends the pod through the REST API itself.
#
#   tests/container.sh <image>
set -euo pipefail

image=${1:?usage: tests/container.sh <image>}
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
names=(ac-test-ssh ac-test-idle ac-test-max)
beat_pid=""

cleanup() {
  if [ -n "$beat_pid" ]; then kill "$beat_pid" 2>/dev/null || true; fi
  for n in "${names[@]}"; do docker rm -f "$n" >/dev/null 2>&1 || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT

ok() { printf 'ok   %s\n' "$*"; }
fail() {
  printf 'FAIL %s\n' "$*" >&2
  for n in "${names[@]}"; do
    printf -- '--- %s: docker logs\n' "$n" >&2
    docker logs "$n" 2>&1 | sed 's/^/  | /' >&2 || true
    printf -- '--- %s: /tmp/requests.jsonl\n' "$n" >&2
    docker exec "$n" cat /tmp/requests.jsonl 2>&1 | sed 's/^/  | /' >&2 || true
  done
  exit 1
}
# Runs a command every half second until it succeeds, for at most the seconds given.
eventually() {
  local seconds=$1 i
  shift
  for ((i = 0; i < seconds * 2; i++)); do
    "$@" && return 0
    sleep 0.5
  done
  return 1
}
logged() { grep -q -- "$2" <<<"$(docker logs "$1" 2>&1)"; }
watchdog_said() { grep -q -- "$2" <<<"$(docker exec "$1" cat /root/ac/watchdog.log 2>/dev/null)"; }
# The fake API's DELETEs for a pod, one "path agent auth_ok" line each, in order.
deletes() {
  # (the single quotes keep jq's own $pod)
  # shellcheck disable=SC2016
  docker exec "$1" cat /tmp/requests.jsonl 2>/dev/null \
    | jq -r --arg pod "$2" 'select(.method == "DELETE" and (.path | endswith("/pods/" + $pod)))
                            | "\(.path) \(.agent | split("/")[0]) \(.auth_ok)"' || true
}
has_delete() { grep -q -- "$3" <<<"$(deletes "$1" "$2")"; }

for k in k1 k2 k3; do ssh-keygen -q -t ed25519 -N '' -C "test-$k" -f "$tmp/$k"; done
ssh_opts=(-p 2222 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes
  -o LogLevel=ERROR -o ConnectTimeout=10)

docker run -d --name ac-test-ssh -p 127.0.0.1:2222:22 -e AC_WATCHDOG=0 \
  -e PUBLIC_KEY="$(cat "$tmp/k1.pub")"$'\n'"$(cat "$tmp/k2.pub")" "$image" >/dev/null
api=(-v "$here:/tests:ro" -e AC_WATCHDOG_INTERVAL=1 -e RUNPOD_API_KEY=test-key
  -e RUNPOD_API_URL=http://127.0.0.1:18080/v2 -e AC_RUNPOD_REST_URL=http://127.0.0.1:18080/v1)
docker run -d --name ac-test-idle "${api[@]}" -e RUNPOD_POD_ID=pod-idle -e AC_IDLE_MINUTES=0.2 \
  -e PUBLIC_KEY="$(cat "$tmp/k1.pub")\n$(cat "$tmp/k2.pub")" "$image" >/dev/null
docker run -d --name ac-test-max "${api[@]}" -e RUNPOD_POD_ID=fail-cli-max -e AC_IDLE_MINUTES=60 \
  -e AC_MAX_HOURS=0.005 "$image" >/dev/null
for n in ac-test-idle ac-test-max; do
  docker exec -d "$n" python3 /tests/fake_runpod.py 18080 /tmp/requests.jsonl test-key
done
# A render as the cloud render starts one (its own process group, the pgid in /root/ac/run.pid) and a "Blender".
# shellcheck disable=SC2016
docker exec -d ac-test-max setsid bash -c 'echo $$ > /root/ac/run.pid; exec sleep 1001'
docker exec -d ac-test-max bash -c 'cp /bin/sleep /tmp/blender && exec /tmp/blender 1002'

for n in "${names[@]}"; do
  eventually 60 logged "$n" '^\[ac\] ready$' || fail "$n never said [ac] ready"
  docker exec "$n" test -f /root/ac/ready || fail "$n has no /root/ac/ready"
done
ok "'[ac] ready' and /root/ac/ready in all three"

# The Mac's heartbeat, every 2 s, for the idle and max pods.
beat_started=$(date +%s)
(while :; do
  for n in ac-test-idle ac-test-max; do docker exec "$n" touch /root/ac/heartbeat >/dev/null 2>&1 || true; done
  sleep 2
done) &
beat_pid=$!

# ── ssh ──
for k in k1 k2; do
  out=$(ssh "${ssh_opts[@]}" -i "$tmp/$k" root@127.0.0.1 'whoami; blender --version | head -n 1') \
    || fail "key $k can't log in"
  case "$out" in $'root\nBlender 5.2.3' | $'root\nBlender 5.2.3 '*) ;; *) fail "key $k got: $out" ;; esac
done
ok "both keys of PUBLIC_KEY log in as root"
if ssh "${ssh_opts[@]}" -i "$tmp/k3" root@127.0.0.1 true 2>/dev/null; then fail "a key that isn't in PUBLIC_KEY logged in"; fi
denied=$(ssh "${ssh_opts[@]}" -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive \
  root@127.0.0.1 true 2>&1 || true)
[[ $denied == *"Permission denied (publickey)"* ]] || fail "the server offers more than keys: $denied"
ok "other keys are refused, and keys are the only method offered"
mkdir -p "$tmp/up" "$tmp/down"
head -c 100000 /dev/urandom > "$tmp/up/blob"
rsync -az -e "ssh ${ssh_opts[*]} -i $tmp/k1" "$tmp/up/" root@127.0.0.1:/root/ac/rsync-test/ || fail "rsync to the container failed"
rsync -az -e "ssh ${ssh_opts[*]} -i $tmp/k1" root@127.0.0.1:/root/ac/rsync-test/ "$tmp/down/" || fail "rsync back failed"
cmp -s "$tmp/up/blob" "$tmp/down/blob" || fail "rsync changed the file"
ok "rsync both ways"
host_ssh=$(docker exec ac-test-ssh ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub)
host_idle=$(docker exec ac-test-idle ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub)
[ "$host_ssh" != "$host_idle" ] || fail "two containers have the same host key"
ok "each container has its own host key"
logged ac-test-ssh 'watchdog off' || fail "AC_WATCHDOG=0 didn't turn the watchdog off"
ok "AC_WATCHDOG=0: no watchdog"
[ "$(docker exec ac-test-idle grep -c '^ssh-ed25519 ' /root/.ssh/authorized_keys)" = 2 ] \
  || fail "a literal \\n in PUBLIC_KEY didn't make two keys"
ok "a literal \\n in PUBLIC_KEY separates keys"

# ── max: ends at AC_MAX_HOURS whatever the heartbeat, stops the work first, falls back to the REST API ──
eventually 60 has_delete ac-test-max fail-cli-max '^/v2/pods/fail-cli-max curl true$' \
  || fail "the max pod wasn't ended through the REST API"
first=$(deletes ac-test-max fail-cli-max)
first=${first%%$'\n'*}
[ "$first" = "/v2/pods/fail-cli-max runpod-cli true" ] || fail "runpodctl wasn't tried first: $first"
watchdog_said ac-test-max 'the pod has lived' || fail "the max pod's watchdog doesn't say why"
watchdog_said ac-test-max 'stopping the render (process group' || fail "the max pod's render wasn't stopped"
if docker exec ac-test-max pgrep -f 'sleep 1001' >/dev/null; then fail "the render's process group is still running"; fi
if docker exec ac-test-max pgrep -x blender >/dev/null; then fail "Blender is still running"; fi
ok "AC_MAX_HOURS: render and Blender stopped, runpodctl refused, the REST API ended the pod"

# ── idle: nothing while the heartbeat is fresh, then runpodctl ends the pod ──
while [ $(($(date +%s) - beat_started)) -lt 24 ]; do sleep 1; done
[ -z "$(deletes ac-test-idle pod-idle)" ] || fail "the idle pod was ended while its heartbeat was fresh"
watchdog_said ac-test-idle 'first heartbeat' || fail "the idle pod's watchdog never saw the heartbeat"
ok "a fresh heartbeat keeps the pod (24 s with AC_IDLE_MINUTES=0.2)"
kill "$beat_pid"
beat_pid=""
stopped=$(date +%s)
eventually 45 has_delete ac-test-idle pod-idle '^/v2/pods/pod-idle runpod-cli true$' \
  || fail "the idle pod wasn't ended through runpodctl"
watchdog_said ac-test-idle 'no heartbeat for' || fail "the idle pod's watchdog doesn't say why"
watchdog_said ac-test-idle 'termination requested through runpodctl' || fail "runpodctl's success isn't logged"
for n in ac-test-idle ac-test-max; do
  if watchdog_said "$n" 'test-key' || logged "$n" 'test-key'; then fail "the API key got into $n's logs"; fi
done
ok "no heartbeat for AC_IDLE_MINUTES: runpodctl ended the pod $(($(date +%s) - stopped)) s after the last heartbeat"

echo "all container tests passed"

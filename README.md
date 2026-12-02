# autocontent-render

The container image [Auto Content](https://getautocontent.com)'s cloud renders run on:

```
ghcr.io/lourxd/autocontent-render:blender-5.2.3     (also :latest)     linux/amd64
```

Auto Content is a Mac app that makes short videos; its 3D studio renders scenes with Blender's EEVEE. With cloud
rendering, the app rents a GPU machine on [RunPod](https://www.runpod.io) with the user's own RunPod account, starts
this image on it, sends the project over SSH, renders the scenes there and brings the clips back. The image holds
the tools for that and nothing of anyone's: no keys, no fonts, no projects.

## What's inside

| | |
|---|---|
| Blender 5.2.3 | `/opt/blender` (`blender` is on `PATH`): blender.org's Linux build, checked against its SHA-256 |
| ffmpeg | Ubuntu 24.04's (the pipeline encodes with libx264) |
| Python 3.12 | Ubuntu's, with PyYAML and NumPy: studio3d's pipeline runs on it |
| OpenSSH server, rsync | root logs in with a key, never a password |
| runpodctl 3.1.1 | so the pod can end itself |
| tini | PID 1 |
| `ac-start` | the entrypoint: watchdog, GPU vendor files, sshd, then `[ac] ready` |
| `ac-watchdog` | ends the pod when the Mac stops checking in, or when it has lived too long |
| `ac-selftest` | one EEVEE frame per GPU backend: does this machine render on its NVIDIA GPU? |
| `ac-nvidia-files` | writes the NVIDIA EGL/Vulkan vendor files when the runtime mounted the driver without them |

Mesa can't answer for the GPU, on purpose: when NVIDIA's EGL or Vulkan isn't there, Blender fails instead of
rendering quietly (and slowly) in software. Ubuntu 24.04's glvnd packages depend on Mesa's EGL and GLX libraries, so
those are installed, but their entry points (the EGL vendor file glvnd reads, `libEGL_mesa`, `libGLX_mesa`) are
diverted with `dpkg-divert` to `/usr/lib/mesa-disabled`, where neither glvnd nor the dynamic linker looks. There is
no software Vulkan driver (`mesa-vulkan-drivers` isn't installed). The build fails if any Mesa entry point, EGL vendor
file or Vulkan ICD is left; the NVIDIA runtime brings NVIDIA's own when the pod starts. There are no fonts beyond
Blender's and Ubuntu's either: projects that draw their text inside Blender (`text: blender`) render on the Mac; the
cloud takes `text: mograph` projects, whose captions the Mac burns in.

## The slim image: `blender-5.2.3-slim`

```
ghcr.io/lourxd/autocontent-render:blender-5.2.3-slim     linux/amd64     (Dockerfile.slim, branch slim)
```

The same machine, much smaller, so a pod pulls and starts it sooner. It renders the same: the same Blender build and
the same libx264, the same scripts, sshd, watchdog, self-test and Mesa diversions. What differs:

| | |
|---|---|
| Blender 5.2.3 | without what EEVEE never loads: Cycles' GPU kernels (CUDA cubins, OptiX/CUDA PTX, HIP fatbins, HIP RT), Open Image Denoise's AMD and Intel modules, the SYCL runtime's Level Zero adapter, the two static `libpython3.13.a` and the interface translations. Everything the `blender` binary links to stays (it links the oneAPI kernel library, HIP RT and SYCL itself), and so do Blender's Python modules, fonts, colour management and assets. The Cycles add-on stays enabled; it can only render on the CPU. |
| ffmpeg 6.1.4 | built from ffmpeg.org's source (pinned by SHA-256) with every native codec, format and filter, Ubuntu's libx264 and zlib, and nothing else; `ffmpeg` and `ffprobe` in `/usr/local/bin`. It replaces Ubuntu's ffmpeg 6.1.1 and the ~150 libraries it pulled in. |
| layers | Blender first, then ffmpeg (both `COPY --link` from build stages), then Ubuntu's packages, then the small ones; pushed zstd-compressed with OCI media types (pulling needs Docker 23 or containerd 1.5 or newer). |

The build prints the size of each removal. The workflow builds it on every push to the `slim` branch and pushes
the one tag `blender-5.2.3-slim` (never `blender-5.2.3` or `latest`), after the same tests as the full image, and
writes each layer's compressed size in the run's summary. Then, as evidence beyond the tests, it renders
`ac-selftest`'s EEVEE frame on Mesa's software OpenGL in both images (`tests/eevee-software.sh`: a throwaway
container puts Mesa's EGL back for itself) and checks the two pictures are the same, pixel for pixel.

## Running it

On RunPod: a pod with this image, TCP port 22 exposed, a container disk (60 GB is plenty; no volume needed), and
`PUBLIC_KEY` set. RunPod sets `RUNPOD_POD_ID` and `RUNPOD_API_KEY` itself.

Anywhere with Docker and the NVIDIA container toolkit:

```sh
docker run -d --gpus all -e NVIDIA_DRIVER_CAPABILITIES=all -e AC_WATCHDOG=0 \
  -e PUBLIC_KEY="$(cat ~/.ssh/id_ed25519.pub)" -p 2222:22 ghcr.io/lourxd/autocontent-render:blender-5.2.3
ssh -p 2222 root@localhost ac-selftest
```

### Environment

| Variable | Default | |
|---|---|---|
| `PUBLIC_KEY` | none | SSH public keys for root, one per line (a literal `\n` between keys works too). `/root/.ssh/authorized_keys` is rebuilt from it at every start. Empty: no one can log in. |
| `AC_IDLE_MINUTES` | `15` | The watchdog ends the pod when `/root/ac/heartbeat` hasn't been touched for this long, counted from boot until the first heartbeat. |
| `AC_MAX_HOURS` | `8` | The watchdog ends the pod when it has lived this long, heartbeat or not. |
| `AC_WATCHDOG` | `1` | `0` turns the watchdog off. For tests: never on a rented pod. |
| `RUNPOD_POD_ID`, `RUNPOD_API_KEY` | set by RunPod | The pod's id and its pod-scoped API key, which the watchdog ends the pod with. The key is never printed or logged. |
| `NVIDIA_DRIVER_CAPABILITIES` | `all` | Must include `graphics` (`all` does) when the pod is created: it is what makes the runtime mount the driver's EGL and Vulkan. Changing it on a running pod does nothing. |
| `NVIDIA_VISIBLE_DEVICES` | `all` | |

For tests only: `AC_WATCHDOG_INTERVAL` (seconds between the watchdog's checks, 30), `RUNPOD_API_URL` (runpodctl's
own override of RunPod's v2 API URL, which the watchdog's REST fallback follows too), `AC_RUNPOD_REST_URL` (the v1
API URL), and for `ac-selftest`: `AC_SELFTEST_TIMEOUT` (seconds per Blender, 300), `AC_SELFTEST_DIR` and `BLENDER`.

SSH sessions don't get the container's environment (sshd starts them clean). Read it from PID 1:
`tr '\0' '\n' < /proc/1/environ`.

### /root/ac

The workspace, on the container disk.

| | |
|---|---|
| `ready` | written once sshd answers, when `[ac] ready` also goes to the pod's log |
| `heartbeat` | touched by the Mac at least every minute while it works. The watchdog reads the file's change time, which the kernel sets from the pod's own clock, so the Mac's clock doesn't matter. |
| `run.pid` | the render's process group id, written by the Mac when it starts one under `setsid` |
| `booted` | when this container disk first booted (`AC_MAX_HOURS` counts from it; a container restart keeps it) |
| `start.log`, `watchdog.log` | what `ac-start` and the watchdog did, with times (both also print to the pod's log) |
| `selftest/` | `ac-selftest`'s `driver.txt`, a log, picture and nvidia-smi samples per backend, `summary.json` |

## The watchdog

A pod bills by the second until it is terminated, so a Mac that goes to sleep or offline in the middle of a cloud
render must not leave one running. The app ends its pods itself; the watchdog is the backstop on the pod:

1. Every 30 s it checks the heartbeat and the pod's age against `AC_IDLE_MINUTES` and `AC_MAX_HOURS`.
2. When one runs out, it stops the work: the render's process group (`run.pid`) and any Blender left, with TERM, then
   KILL 5 s later.
3. It terminates the pod: `runpodctl pod delete $RUNPOD_POD_ID`, and if that fails, RunPod's REST API directly
   (`DELETE https://api.runpod.io/v2/pods/{id}`, then `https://rest.runpod.io/v1/pods/{id}`), with `RUNPOD_API_KEY`
   passed on stdin, never on a command line.
4. If nothing worked, it logs `COULD NOT END THE POD: it is still billing` and tries again every minute. If the pod
   is still there 5 minutes after a termination that went through, it asks again. If the heartbeat comes back
   first (the Mac returned), it goes back to watching.

`ac-start` starts it first, before anything else, and starts it again if it ever stops.

## ac-selftest

```sh
ac-selftest            # default, vulkan and opengl
ac-selftest vulkan     # one backend
```

One EEVEE frame of a lit, glossy scene at 256x256 per backend, each in a fresh Blender. A backend passes when
Blender rendered a real picture, its GPU module names NVIDIA, and nothing says Mesa, llvmpipe, softpipe, lavapipe
or swrast. Progress goes to stderr, a JSON summary to stdout (`pass`, `passed`, `use`, the GPUs, driver libraries
and vendor files found, and each backend's verdict and reasons). Exit 0 when a backend passes. On RunPod's RTX 5090s
every backend passed in Auto Content's tests; Vulkan was the fastest, and it is what the cloud render uses.

## How Auto Content uses it

1. The app creates a pod with this image through RunPod's API, with the user's own key (kept in the Mac's Keychain):
   `PUBLIC_KEY` is a key pair made on that Mac for cloud renders, plus `NVIDIA_DRIVER_CAPABILITIES=all`,
   `AC_IDLE_MINUTES` and `AC_MAX_HOURS`, port `22/tcp`.
2. It waits for the SSH port, then for `/root/ac/ready`, and checks Blender 5.2.3, python3 with yaml, and ffmpeg.
3. It sends studio3d's engine to `/root/ac/studio3d` and the project's inputs to `/root/ac/projects/<project>` with
   rsync, then runs the same pipeline as on the Mac (`python3 -m pipeline render <project> --final` with
   `BLENDER=/opt/blender/blender` and `--gpu-backend vulkan`) in its own process group, its id in `run.pid`. While it
   runs, it touches `heartbeat` every 30 s.
4. It brings the rendered clips and the logs back, and the app puts the video together on the Mac.
5. On cancel or failure it kills the remote process group and any Blender. Every cloud render ends by saying what
   is still running and what it costs an hour.

Whole scenes go to a machine; a scene is never split between the Mac and a pod.

## Building

`.github/workflows/build.yml` builds the image for linux/amd64 on every push to `main`, on `v*` tags and on pull
requests, then tests it before anything is pushed:

- the scripts: `bash -n` and shellcheck;
- the build itself fails if Blender's or runpodctl's checksum doesn't match, if `blender --version` isn't
  `Blender 5.2.3` (5.2 is an LTS series, so it says `Blender 5.2.3 LTS`), if a library Blender links to is missing
  (ldd), or if Mesa could still answer for the GPU;
- `tests/smoke.sh`: the entrypoint and labels; inside the image `blender --version`, headless Blender running Python
  and importing what studio3d's engine imports (the Cycles add-on enabled), an ldd check of Blender, ffmpeg and
  ffprobe, `python3 -c 'import yaml, numpy'`, HTTPS with the system's CA certificates through python3's urllib and
  curl (the pod downloads projects from Cloudflare R2), `ffmpeg -version`, a libx264 encode and the pipeline's own
  ffmpeg/ffprobe commands, `sshd -t` and `sshd -T` (key-only root login), no SSH host key baked in, runpodctl, and
  `ac-selftest`, which must fail every backend without a GPU;
- `tests/container.sh`: SSH with two keys, a refused third key, no password method, rsync both ways, a host key per
  container; the watchdog against a fake RunPod API: a fresh heartbeat keeps the pod, a stopped one ends it through
  runpodctl, and `AC_MAX_HOURS` ends it whatever the heartbeat, stopping the render and Blender first and falling
  back to the REST API when runpodctl fails.

Then it pushes `blender-5.2.3`, `latest`, `blender-5.2.3-<commit>` (and a tag's name) to GHCR with the workflow's
`GITHUB_TOKEN`, and writes the digest and size in the run's summary.

To move to another Blender: `BLENDER_VERSION`, `BLENDER_SERIES` and `BLENDER_SHA256` in the Dockerfile (the hash
from `https://download.blender.org/release/Blender<series>/blender-<version>.sha256`), and the version in the
labels, the tests and this README (`grep -rn 5.2.3 .`). runpodctl: `RUNPODCTL_VERSION` and `RUNPODCTL_SHA256` (from
the release's `checksums_<version>_sha256.txt`). The base image is pinned by digest.

## Licences

This repository's own files are MIT ([LICENSE](LICENSE)). The image also carries other people's software under its
own licences; [NOTICE](NOTICE) lists it, and the image has a copy at `/usr/share/doc/autocontent-render/NOTICE`.

- **Blender** is GPL-3.0-or-later (its own copyright notice and the licences of the libraries it bundles are in
  `/opt/blender/copyright.txt` and `/opt/blender/license/`). The image has blender.org's unmodified build; its
  complete source is at https://download.blender.org/source/blender-5.2.3.tar.xz and in
  https://projects.blender.org/blender/blender (tag `v5.2.3`).
- **ffmpeg** and every other system package come from Ubuntu 24.04 unmodified. Each package's licence is in
  `/usr/share/doc/<package>/copyright` in the image; the sources are in Ubuntu's archive (`apt-get source <package>`,
  or https://launchpad.net/ubuntu/+source/<package>). Ubuntu builds ffmpeg under the GPL (GPL-2.0-or-later).
- **runpodctl** is GPL-3.0; the image has RunPod's unmodified release binary; its source is
  https://github.com/runpod/runpodctl/tree/v3.1.1.

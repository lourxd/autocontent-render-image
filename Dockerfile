# syntax=docker/dockerfile:1
#
# ghcr.io/lourxd/autocontent-render: the machine Auto Content's cloud renders run on (a RunPod pod, or any Linux
# host with an NVIDIA GPU and the NVIDIA container toolkit). It holds what studio3d's pipeline needs to render a
# project's scenes with headless EEVEE, and nothing of anyone's: no keys, no fonts, no projects.
#
#   - Blender 5.2.3 (the version the Mac renders with) at /opt/blender, checked against blender.org's SHA-256;
#   - ffmpeg, Python 3 with PyYAML and NumPy, rsync and sshd, from Ubuntu 24.04;
#   - runpodctl, so the pod can end itself;
#   - ac-start (the entrypoint), ac-watchdog (ends the pod when the Mac stops checking in), ac-selftest (one EEVEE
#     frame per GPU backend) and ac-nvidia-files.
#
# Versions are pinned here: the base image by digest, Blender and runpodctl by version and SHA-256. Ubuntu's packages
# are whatever 24.04 ships the day the image is built; the image's digest names the result.

FROM ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b

ARG BLENDER_VERSION=5.2.3
ARG BLENDER_SERIES=5.2
# From https://download.blender.org/release/Blender5.2/blender-5.2.3.sha256 (the build checks it still says so).
ARG BLENDER_SHA256=78486c018b4443efe5e75ab54c290ed8c15abafd249b862c2c9ce2530a918eec
ARG RUNPODCTL_VERSION=3.1.1
# From the release's checksums_3.1.1_sha256.txt (the build checks it still says so).
ARG RUNPODCTL_SHA256=ae0a2e5ff723c8fceb609e7120dfcaa4d681bf3015adc74141812a21f2bb9486

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# System packages, without recommends: libegl1 and libgl1 recommend Mesa's EGL and GLX, and vulkan-tools Mesa's
# Vulkan drivers, which are exactly what must never answer for the GPU (they would be a silent software fallback).
# Beyond the Phase 0 list (scripts/remote/setup_pod.sh): python3-numpy, because pipeline/__main__.py imports
# pipeline/glitch.py, which imports numpy; libopengl0, libglx0 and libxt6, which Blender's bundled libraries link
# to (the ldd check below). The image carries no SSH host keys: ac-start makes each container its own.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      openssh-server rsync ffmpeg python3 python3-yaml python3-numpy ca-certificates curl xz-utils procps tini \
      libegl1 libgl1 libglvnd0 libglx0 libopengl0 libvulkan1 vulkan-tools \
      libx11-6 libxext6 libxkbcommon0 libxi6 libxrender1 libxxf86vm1 libxfixes3 libxt6 libsm6 libice6 \
      libwayland-client0 \
 && rm -rf /var/lib/apt/lists/* \
 && rm -f /etc/ssh/ssh_host_* \
 && usermod -p '*' root

# No Mesa driver can answer for the GPU: no Mesa EGL or GLX vendor library, no Vulkan driver, no OSMesa, and no
# EGL vendor or Vulkan ICD file at all (the NVIDIA runtime brings NVIDIA's; ac-nvidia-files writes them if it
# didn't). Mesa's shared pieces that ffmpeg's dependencies pull in (libgbm1, mesa-libgallium) are inert without
# those, and are listed for the record.
RUN mesa=$(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' | awk '$1 == "ii" && $2 ~ /mesa|gallium|libgbm/ {print $2}' | tr '\n' ' '); \
    echo "Mesa packages present (inert without a vendor library or ICD): ${mesa:-none}"; \
    bad=$(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' \
      | awk '$1 == "ii" && $2 ~ /^(libegl-mesa0|libglx-mesa0|mesa-vulkan-drivers|libosmesa6|libgl1-amber-dri)$/ {print $2}' | tr '\n' ' '); \
    if [ -n "$bad" ]; then echo "Mesa drivers got into the image: $bad"; exit 1; fi; \
    vendor=$(find /usr/share/glvnd /etc/glvnd /usr/share/vulkan /etc/vulkan -path '*egl_vendor.d/*' -o -path '*icd.d/*' 2>/dev/null | tr '\n' ' '); \
    if [ -n "$vendor" ]; then echo "EGL vendor or Vulkan ICD files in the image: $vendor"; exit 1; fi; \
    echo "no Mesa EGL/GLX/Vulkan driver, no vendor or ICD file"

# Blender, checked against the pinned SHA-256, which must also be what blender.org's checksum file says today.
RUN base="https://download.blender.org/release/Blender${BLENDER_SERIES}"; \
    tarball="blender-${BLENDER_VERSION}-linux-x64.tar.xz"; \
    curl -fsSL --retry 5 --retry-all-errors -o /tmp/blender.sha256 "$base/blender-${BLENDER_VERSION}.sha256" \
 && published=$(awk -v f="$tarball" '$2 == f || $2 == "*"f {print $1}' /tmp/blender.sha256) \
 && if [ "$published" != "$BLENDER_SHA256" ]; then \
      echo "blender-${BLENDER_VERSION}.sha256 says '${published:-nothing}' for $tarball, the Dockerfile pins $BLENDER_SHA256"; exit 1; \
    fi \
 && curl -fsSL --retry 5 --retry-all-errors -o /tmp/blender.tar.xz "$base/$tarball" \
 && echo "${BLENDER_SHA256}  /tmp/blender.tar.xz" | sha256sum -c - \
 && tar -xJf /tmp/blender.tar.xz -C /opt \
 && mv "/opt/blender-${BLENDER_VERSION}-linux-x64" /opt/blender \
 && rm -f /tmp/blender.tar.xz /tmp/blender.sha256 \
 && ln -s /opt/blender/blender /usr/local/bin/blender

# The build fails unless every library Blender and its bundled libraries link to is there, and unless
# `blender --version` says Blender 5.2.3. Left out of the first: the GPU vendors' own libraries (libcuda comes with
# the NVIDIA driver at run time; AMD's HIP and Intel's Level Zero are for GPUs this image never sees).
RUN missing=$( { ldd /opt/blender/blender; for f in /opt/blender/lib/*.so*; do LD_LIBRARY_PATH=/opt/blender/lib ldd "$f"; done; } 2>/dev/null \
      | awk '/not found/ {print $1}' | sort -u \
      | grep -vE '^(libcuda\.so\.1|libamdhip64\.so\.[0-9]+|libze_loader\.so\.1)$' | tr '\n' ' ' || true); \
    if [ -n "$missing" ]; then echo "Blender needs libraries the image doesn't have: $missing"; exit 1; fi; \
    echo "Blender's libraries: all there"; \
    version=$(blender --version 2>&1); first=$(grep -m1 '^Blender ' <<<"$version" || true); \
    echo "$version"; \
    if [ "$first" != "Blender ${BLENDER_VERSION}" ]; then echo "expected 'Blender ${BLENDER_VERSION}', got '${first:-nothing}'"; exit 1; fi

# runpodctl, checked the same way. It reads RUNPOD_API_KEY, which RunPod gives every pod (scoped to that pod).
RUN base="https://github.com/runpod/runpodctl/releases/download/v${RUNPODCTL_VERSION}"; \
    curl -fsSL --retry 5 --retry-all-errors -o /tmp/runpodctl.sums "$base/checksums_${RUNPODCTL_VERSION}_sha256.txt" \
 && published=$(awk '$2 == "runpodctl-linux-amd64" {print $1}' /tmp/runpodctl.sums) \
 && if [ "$published" != "$RUNPODCTL_SHA256" ]; then \
      echo "checksums_${RUNPODCTL_VERSION}_sha256.txt says '${published:-nothing}', the Dockerfile pins $RUNPODCTL_SHA256"; exit 1; \
    fi \
 && curl -fsSL --retry 5 --retry-all-errors -o /usr/local/bin/runpodctl "$base/runpodctl-linux-amd64" \
 && echo "${RUNPODCTL_SHA256}  /usr/local/bin/runpodctl" | sha256sum -c - \
 && chmod 755 /usr/local/bin/runpodctl \
 && rm -f /tmp/runpodctl.sums \
 && HOME=/tmp/runpodctl-home RUNPOD_NO_UPDATE_CHECK=1 runpodctl version \
 && rm -rf /tmp/runpodctl-home

COPY --chmod=755 bin/ac-start bin/ac-watchdog bin/ac-selftest bin/ac-nvidia-files /usr/local/bin/
COPY --chmod=644 sshd/autocontent.conf /etc/ssh/sshd_config.d/autocontent.conf
COPY --chmod=644 README.md LICENSE NOTICE /usr/share/doc/autocontent-render/
RUN mkdir -p /root/ac /run/sshd && chmod 700 /root

ENV NVIDIA_DRIVER_CAPABILITIES=all \
    NVIDIA_VISIBLE_DEVICES=all

LABEL org.opencontainers.image.title="autocontent-render" \
      org.opencontainers.image.source="https://github.com/lourxd/autocontent-render-image" \
      org.opencontainers.image.url="https://github.com/lourxd/autocontent-render-image" \
      org.opencontainers.image.version="blender-5.2.3" \
      org.opencontainers.image.description="Auto Content's cloud render machine: Blender 5.2.3 for headless EEVEE on NVIDIA GPUs, ffmpeg, Python 3, sshd with key-only root login, and a watchdog that ends the RunPod pod when the Mac stops checking in. Blender is GPL-3.0-or-later; its source: https://download.blender.org/source/blender-5.2.3.tar.xz. Every component's licence: /usr/share/doc/autocontent-render/NOTICE." \
      org.opencontainers.image.licenses="MIT AND GPL-3.0-or-later"

WORKDIR /root
EXPOSE 22
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/ac-start"]

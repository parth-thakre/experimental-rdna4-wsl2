#!/bin/bash
# WSL side of "Start Glimmer". Runs as root in the Ubuntu distro; the server itself runs as an ordinary user.
#   setup   unpack Radiance and download the weights into this distro (17.9 GB, once, resumable)
#   run     start the server and stay in the foreground; ends the server when it ends
#   stop    stop a running server
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
A=/var/lib/moe/radiance/glimmer-wave3 M=/var/lib/moe/models UNIT=glimmer.service PORT=8096
FILE=glimmer-1.5-coder393-iq4r-s-v4-calib-i8head.rad BYTES=17901998080
SHA=6410bd2238a98ac9048fddacb45bfb21db43f359c26ced9034054fefee52bc9f
URL=https://huggingface.co/eumesmobernas/Muse-Glimmer-1.5-30B-Coder393-IQ4R-S-V4-Calib-Radiance/resolve/cf557def29e34584588b7f8bc63a89f94fce95ff/$FILE
CTX=${GLIMMER_CTX:-65536}
HEADROOM=2148     # MiB of VRAM left empty at start, on top of what Windows uses then: 2 GiB and a small margin
die() { echo "Glimmer: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"

setup() {
    local L=usr/lib/x86_64-linux-gnu d
    if [ ! -f "$A/.unpacked" ]; then
        [ -f "$HERE/glimmer-wave3.tar" ] || die "glimmer-wave3.tar is missing (see the README)"
        rm -rf "$A"; mkdir -p "$A"; tar xf "$HERE/glimmer-wave3.tar" -C "$A"; touch "$A/.unpacked"
    fi
    # What Radiance needs for WSL: AMD's bridge library, glibc's stub libraries for libdxcore.so, and the /dev/kfd stand-in
    cp "$HERE/librocdxg-1.2.2.so" "$A/$L/librocdxg.so.1"; ln -sf librocdxg.so.1 "$A/$L/librocdxg.so"
    ln -sf libhsa-runtime64.so.1 "$A/$L/libhsa-runtime64.so"
    cp "$HERE/wslkfd.so" "$A/$L/wslkfd.so"
    for d in libpthread.so.0 libdl.so.2 librt.so.1; do [ -e "$A/$L/$d" ] || cp -L "/$L/$d" "$A/$L/$d"; done
    mkdir -p "$M"
    if [ ! -f "$M/$FILE" ]; then
        if [ "$(stat -c %s "$M/$FILE.part" 2>/dev/null || echo 0)" -lt "$BYTES" ]; then
            echo "Downloading the weights (17.9 GB). If it stops, run setup again to resume."
            curl -fL --proto '=https' --retry 5 --connect-timeout 30 --progress-bar -C - -o "$M/$FILE.part" "$URL"
        fi
        echo "Checking the download..."
        [ "$(sha256sum < "$M/$FILE.part")" = "$SHA  -" ] || die "checksum mismatch; delete $M/$FILE.part and run setup again"
        chmod 644 "$M/$FILE.part"; mv "$M/$FILE.part" "$M/$FILE"
    fi
    echo "Setup done."
}

ready() { curl -fsS -m 3 "http://127.0.0.1:$PORT/health" 2>/dev/null | grep -q '"resident"'; }

run() {
    [ -e /dev/dxg ] || die "WSL has no GPU bridge (/dev/dxg)"
    [ -f "$A/.unpacked" ] && [ -f "$M/$FILE" ] || die "not set up yet"
    systemctl stop "$UNIT" 2>/dev/null || true
    systemctl reset-failed "$UNIT" 2>/dev/null || true
    ! curl -s -m 2 -o /dev/null "http://127.0.0.1:$PORT/" || die "something else in WSL already uses port $PORT"
    trap 'systemctl stop "$UNIT" 2>/dev/null || true' EXIT
    trap 'exit 0' HUP INT TERM PIPE
    mkdir -p "$A/etc/glimmer"
    sed "s/^  gpu-headroom-mib: .*/  gpu-headroom-mib: $HEADROOM/; s/^    max-model-len: .*/    max-model-len: $CTX/; s/^    max-num-seqs: .*/    max-num-seqs: 1/
         s/^  max-in-flight: .*/  max-in-flight: 1/; s/^    max-num-batched-tokens: .*/    max-num-batched-tokens: 256/" "$HERE/glimmer-wave3.yaml" > "$A/etc/glimmer/radiance.yaml"
    chmod 644 "$A/etc/glimmer/radiance.yaml"
    local t0=$SECONDS since line
    since=$(date '+%F %T')
    # systemd sets up the mounts for this unit alone and removes them with it
    systemd-run --quiet --unit="$UNIT" -p MemoryMax=10G -p MemorySwapMax=0 -p LimitMEMLOCK=infinity -p TimeoutStopSec=20 -p KillMode=mixed \
        -p RootDirectory="$A" -p MountAPIVFS=yes -p BindReadOnlyPaths=/usr/lib/wsl -p BindReadOnlyPaths="$M/$FILE:/models/glimmer.rad" \
        -p TemporaryFileSystem=/tmp:mode=1777 -p User=nobody -p Group=nogroup -p WorkingDirectory=/tmp \
        --setenv=HOME=/tmp --setenv=XDG_CACHE_HOME=/tmp/.cache --setenv=GPU_MAX_ALLOC_PERCENT=100 --setenv=GPU_MAX_HEAP_SIZE=100 \
        --setenv=HSA_ENABLE_DXG_DETECTION=1 --setenv=LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu:/usr/lib/wsl/lib \
        --setenv=LD_PRELOAD=/usr/lib/x86_64-linux-gnu/wslkfd.so --setenv=RADIANCE_AQL_HOST_KARGS=1 \
        --setenv=RADIANCE_GLIMMER_SELECTOR_GTT=1 --setenv=GLIMMER_RAD_TREE=1 --setenv=GLIMMER_RAD_CHAIN=1 --setenv=RADIANCE_GLIMMER_FUSE_GHQ=1 \
        --setenv=RADIANCE_I4R_PREFILL_FP8=1 --setenv=RADIANCE_IQR_PREFILL_MALL=1 --setenv=RADIANCE_GLIMMER_QUEST_TOPK=0 \
        /opt/radiance/bin/radiance --config /etc/glimmer/radiance.yaml
    echo "Loading Glimmer..."
    until ready; do
        if ! systemctl is-active -q "$UNIT"; then
            journalctl -u "$UNIT" -o cat --since "$since" | grep -E '^(E|W) |rror' | tail -n 12 >&2 || true
            die "it didn't start (details above). If it says the KV cache or VRAM is too small, close apps that use the GPU"
        fi
        [ $((SECONDS - t0)) -lt 300 ] || die "it didn't finish loading within 5 minutes"
        sleep 1
    done
    # Radiance starts with a shorter context if the VRAM isn't there; say so
    line=$(journalctl -u "$UNIT" -o cat --since "$since" | sed -n "s/^W kv group 'kv_full' holds \([0-9]*\) tokens.*/\1/p" | tail -n 1)
    echo
    echo "Glimmer is ready after $((SECONDS - t0)) s, with ${line:-$CTX} tokens of context."
    [ -z "$line" ] || echo "(Asked for $CTX, but other apps are using too much VRAM for that.)"
    echo "  API:    http://127.0.0.1:$PORT/v1   (OpenAI-compatible, no key, this PC only)"
    echo "  Model:  glimmer-coder393-wave3"
    echo
    echo "Keep this window open. Close it, or press Ctrl+C, to stop Glimmer and free the GPU."
    echo
    # One line per finished request. The empty write every few seconds notices a closed window
    journalctl -u "$UNIT" -o cat --since "$since" -f 2>/dev/null |
        sed -un 's/.* done from .* finish=\([a-z_]*\) prompt=\([0-9]*\) .* gen=\([0-9]*\) .* \([0-9.]*\) tok\/s .*/  read \2 tokens, wrote \3 at \4 tok\/s/p' &
    while systemctl is-active -q "$UNIT"; do sleep 2; printf '\033[0m' || exit 0; done
    die "the server stopped by itself. Log: journalctl -u $UNIT"
}

stop() { systemctl stop "$UNIT" 2>/dev/null || true; echo "Glimmer stopped."; }

case ${1:-} in setup | run | stop) "$1" ;; *) die "setup | run | stop" ;; esac

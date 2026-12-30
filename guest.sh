#!/bin/bash
# WSL side of run.ps1; runs as root in the Ubuntu distro. The server runs in a chroot: the packed runtime (squashfs,
# read-only) with a writable overlay kept in this distro. Nothing here writes to the 2 TB disk.
#   prepare | mount-disk | mount-root RUNTIME | models DIRS NAME... |
#   gpu | start NAME "LIMIT FREE" [ENV=VALUE...] | state | memtotal | bench NAME TOKENS EFFORT |
#   start-radiance NAME IMAGE MODEL_FILE HEADROOM CTX SLOTS BATCH [ENV=VALUE...] |
#   soak NAME EFFORT | sample NAME | stop | pinprobe | unmount
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$HERE/config.env"
DISK=/mnt/moe-disk SQ=/mnt/moe-squash R=/mnt/moe-root RR=/mnt/moe-radiance W=/var/lib/moe LOGS=${MOE_LOGS:-$HERE/logs}
UNIT=moe-server.service
die() { echo "guest.sh: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
mkdir -p "$LOGS"

in_root() {    # in_root COMMAND...: as the unprivileged user inside the runtime
    chroot --userspec=1000:1000 "$R" /usr/bin/env -i HOME=/home/moe USER=moe LANG=C.UTF-8 \
        PATH=/usr/local/bin:/usr/bin:/bin:/opt/rocm/bin HSA_ENABLE_DXG_DETECTION=1 ROCPROFILER_REGISTER_ENABLED=0 "$@"
}
writes() { awk '{print $5, $7}' "/sys/class/block/$1/stat"; }    # write requests and sectors sent to a disk

prepare() {
    [ -e /dev/dxg ] && [ -e /usr/lib/wsl/lib/libdxcore.so ] || die "no GPU bridge in WSL (/dev/dxg or libdxcore.so)"
    [ -d /run/systemd/system ] || die "systemd isn't running in this distro"
    [ -e /sys/fs/cgroup/cgroup.controllers ] || die "no cgroup v2, so the memory limit wouldn't work"
    # WSL's swap file grows on C:. Off until the VM restarts, so it can't use the space or hide a model that doesn't fit
    swapoff -a || die "couldn't turn WSL swap off"
    uname -r
    free -m
    grep -H . /sys/kernel/mm/transparent_hugepage/{enabled,defrag,shmem_enabled} || true
}

mount_disk() {
    local dev pk n
    mountpoint -q "$DISK" && die "$DISK is already mounted"
    modprobe btrfs || die "this WSL kernel has no btrfs module"
    for _ in $(seq 20); do
        dev=$(blkid -c /dev/null -t "UUID=$BTRFS_UUID" -o device || true)
        [ -z "$dev" ] || break
        sleep 0.5
    done
    n=$(grep -c . <<<"$dev" || true)
    [ "$n" = 1 ] || die "expected one btrfs partition with UUID $BTRFS_UUID, found $n"
    pk=$(lsblk -dno PKNAME "$dev")
    [ -n "$pk" ] || die "no parent disk for $dev"
    [ "$(blkid -c /dev/null -p -s PTUUID -o value "/dev/$pk" | tr A-Z a-z)" = "$DISK_GUID" ] || die "/dev/$pk has another partition table ID"
    [ "$(blockdev --getsize64 "/dev/$pk")" = "$DISK_BYTES" ] || die "/dev/$pk has another size"
    # Three layers: the kernel refuses to open the devices for writing; ro; and no replay of a log left by an unclean
    # shutdown (a plain ro mount of btrfs does replay it)
    local p
    for p in $(lsblk -lnpo NAME "/dev/$pk"); do blockdev --setro "$p"; done
    [ "$(blockdev --getro "$dev")" = 1 ] || die "$dev didn't become read-only"
    [ "$(od -An -tu8 -j $((0x10060)) -N8 "$dev" | tr -d ' ')" = 0 ] ||
        echo "note: Fedora wasn't shut down cleanly. Its log stays untouched; the last seconds before that may be missing here"
    echo "$pk $(writes "$pk")" > /run/moe-disk
    mkdir -p "$DISK"
    mount -t btrfs -o "ro,rescue=nologreplay,subvol=$BTRFS_SUBVOL,nodev,nosuid,noexec" "$dev" "$DISK"
    findmnt -no OPTIONS "$DISK" | tr , '\n' | grep -qx ro || { umount "$DISK"; die "the mount isn't read-only"; }
    findmnt "$DISK"
}

mount_root() {
    local img=$1
    [ "$(stat -c %s "$img" 2>/dev/null)" = "$RUNTIME_BYTES" ] || die "$img is missing or has the wrong size"
    mkdir -p "$SQ" "$R" "$W/upper" "$W/work"
    mount -t squashfs -o loop,ro "$img" "$SQ"
    mount -t overlay -o "lowerdir=$SQ,upperdir=$W/upper,workdir=$W/work" moe "$R"
    local d
    for d in dev proc sys; do mount --rbind "/$d" "$R/$d"; mount --make-rslave "$R/$d"; done
    mkdir -p "$R/usr/lib/wsl"; mount --rbind /usr/lib/wsl "$R/usr/lib/wsl"; mount --make-rslave "$R/usr/lib/wsl"
    # The CPU experts pass data through /dev/shm. Some WSL versions make it a link to /run/shm, which isn't in here
    if [ -L "$R/dev/shm" ]; then mkdir -p "$R$(readlink "$R/dev/shm")"; mount -t tmpfs -o mode=1777,size=8g moe-shm "$R$(readlink "$R/dev/shm")"; fi
    [ "$(chroot "$R" df --output=avail -m /dev/shm | tail -n 1)" -ge 1024 ] || die "/dev/shm has under 1 GB"
    echo /usr/lib/wsl/lib > "$R/etc/ld.so.conf.d/wsl.conf"; chroot "$R" /sbin/ldconfig
    # This checkout's scripts over the ones packed in the image
    cp -r "$HERE/repo/." "$R/opt/recipe/"
    cp "$HERE/repo/serve/config.example.yml" "$R/opt/recipe/tabbyAPI/config.yml"
    cp "$HERE"/repo/serve/templates/*.jinja "$R/opt/recipe/tabbyAPI/templates/"
    cp "$HERE/bench.py" "$HERE/soak.py" "$HERE/pinprobe.py" "$R/opt/"; chmod 644 "$R"/opt/*.py
    cp -r "$HERE/vram_limit" "$R/opt/"; chmod -R a+rX "$R/opt/vram_limit"
    chmod -R a+rX "$R/opt/recipe/serve" "$R/opt/recipe/setup" "$R/opt/recipe/bench"
    mkdir -p "$R/opt/recipe/logs"
    chown 1000:1000 "$R/opt/recipe/logs" "$R/opt/recipe/models"
    chown -R 1000:1000 "$R/opt/recipe/tabbyAPI"
    [ "$(chroot "$R" cat /opt/recipe/exllamav3/.git/recipe-applied | head -n 1)" = "$EXL3_COMMIT" ] || die "the runtime has another ExLlamaV3"
}

models() {    # models DIR[:DIR...] NAME...: bind weights into the runtime, read-only
    local dirs name dir d; IFS=: read -ra dirs <<<"$1"; shift
    for name; do
        dir=
        for d in "${dirs[@]}"; do if [ -f "$DISK/$d/$name/config.json" ]; then dir=$DISK/$d; break; fi; done
        [ -n "$dir" ] || die "$name isn't in any of the model folders"
        mkdir -p "$R/opt/recipe/models/$name"
        mountpoint -q "$R/opt/recipe/models/$name" && umount "$R/opt/recipe/models/$name"
        mount --bind "$dir/$name" "$R/opt/recipe/models/$name"
        mount -o remount,bind,ro "$R/opt/recipe/models/$name"
        ls "$R/opt/recipe/models/$name" | grep -c safetensors
    done
}

gpu() {
    in_root rocminfo > "$LOGS/rocminfo.txt" 2>&1 || { tail -n 5 "$LOGS/rocminfo.txt"; die "rocminfo failed"; }
    # setup's own checks: gfx1201 is there, and PyTorch can use it (linking AMD's HSA library in if the wheel's can't).
    # As root, because that fix replaces a file in the overlay
    chroot "$R" /usr/bin/env -i HOME=/root PATH=/usr/bin:/bin LANG=C.UTF-8 \
        /opt/recipe/setup/setup_wsl2.sh verify torchfix 2>&1 | tee "$LOGS/gpu.txt"
    in_root /opt/recipe/.venv/bin/python -c 'import torch; f, t = torch.cuda.mem_get_info(); print("VRAM free/total MiB:", f >> 20, t >> 20)' | tee -a "$LOGS/gpu.txt"
}

start() {
    local model=$1 commit=$2 cap; shift 2
    cap=${MEM_GB:?MEM_GB not set}
    [ "$(memtotal)" -gt $(( cap * 1024 + 700 )) ] || die "WSL has too little RAM for a $cap GB limit"
    systemctl stop "$UNIT" 2>/dev/null || true
    systemctl reset-failed "$UNIT" 2>/dev/null || true
    systemd-run --quiet --unit="$UNIT" -p MemoryMax="${cap}G" -p MemorySwapMax=0 -p OOMPolicy=kill -p LimitMEMLOCK=infinity \
        -p RemainAfterExit=no -p TimeoutStopSec=40 -p KillMode=mixed \
        /bin/bash -c 'log=$1; shift; exec "$@" >>"$log" 2>&1' moe "$LOGS/$model-server.log" \
        /usr/sbin/chroot --userspec=1000:1000 "$R" /usr/bin/env -i HOME=/home/moe USER=moe LANG=C.UTF-8 PATH=/usr/local/bin:/usr/bin:/bin \
        MODEL="$model" WIN_COMMIT="$commit" WSL_CAPPED=1 WSL_MEM_MAX="$cap" MALLOC_ARENA_MAX=2 "$@" /opt/recipe/serve/run_wsl2.sh
    sleep 1
    state
}

start_radiance() {    # Radiance's own small image (radiance/IMAGE.tar next to this script) instead of the ExLlamaV3 runtime
    local name=$1 image=$2 file=$3 headroom=$4 ctx=$5 slots=$6 batch=$7 cap=${MEM_GB:?MEM_GB not set} d src= A=$W/radiance/$2; shift 7
    if [ ! -f "$A/.unpacked" ]; then rm -rf "$A"; mkdir -p "$A"; tar xf "$HERE/radiance/$image.tar" -C "$A"; touch "$A/.unpacked"; fi
    # AMD's WSL bridge library (from the rocdxg-roct 1.2.2 package); both images' HSA runtimes load it when /dev/dxg is there
    # The stock image ships a newer HSA runtime than librocdxg 1.2.2 supports, so it borrows Wave 3's ROCm 7.2 one
    mkdir -p "$A/opt/rocm72"
    [ -e "$A/opt/rocm72/libhsa-runtime64.so" ] || { tar xf "$HERE/radiance/glimmer-wave3.tar" -C "$A/opt/rocm72" --strip-components=4 --wildcards \
        ./usr/lib/x86_64-linux-gnu/lib{hsa-runtime64,amdhip64,amd_comgr,elf,drm,drm_amdgpu,numa,rocprofiler-register,z,zstd}.so.*
        ln -sf libhsa-runtime64.so.1 "$A/opt/rocm72/libhsa-runtime64.so"; }
    cp "$HERE/radiance/librocdxg-1.2.2.so" "$A/usr/lib/x86_64-linux-gnu/librocdxg.so.1"
    ln -sf librocdxg.so.1 "$A/usr/lib/x86_64-linux-gnu/librocdxg.so"
    cp "$HERE/radiance/wslkfd.so" "$A/usr/lib/x86_64-linux-gnu/wslkfd.so"     # radiance/wslkfd.c
    ln -sf libhsa-runtime64.so.1 "$A/usr/lib/x86_64-linux-gnu/libhsa-runtime64.so"
    # WSL's libdxcore.so also wants glibc's old stub libraries, which a minimal image leaves out (both are Ubuntu 24.04)
    for d in libpthread.so.0 libdl.so.2 librt.so.1; do
        [ -e "$A/usr/lib/x86_64-linux-gnu/$d" ] || cp -L "$R/usr/lib/x86_64-linux-gnu/$d" "$A/usr/lib/x86_64-linux-gnu/$d"
    done
    mountpoint -q "$RR" && die "$RR is still mounted"
    mkdir -p "$RR"; mount --bind "$A" "$RR"
    for d in dev proc sys; do mount --rbind "/$d" "$RR/$d"; mount --make-rslave "$RR/$d"; done
    mkdir -p "$RR/usr/lib/wsl" "$RR/models"; mount --rbind /usr/lib/wsl "$RR/usr/lib/wsl"; mount --make-rslave "$RR/usr/lib/wsl"
    mount -t tmpfs -o mode=1777,size=2g moe-tmp "$RR/tmp"
    local IFS=:; for d in $RADIANCE_DIRS; do [ -f "$DISK/$d/$file" ] && src=$DISK/$d/$file; done; unset IFS
    [ -n "$src" ] || die "$file isn't in any of the model folders"
    touch "$RR/models/glimmer.rad"; mount --bind "$src" "$RR/models/glimmer.rad"; mount -o remount,bind,ro "$RR/models/glimmer.rad"
    sed "s/^  gpu-headroom-mib: .*/  gpu-headroom-mib: $headroom/; s/^    max-model-len: .*/    max-model-len: $ctx/; s/^    max-num-seqs: .*/    max-num-seqs: $slots/
         s/^  max-in-flight: .*/  max-in-flight: $slots/; s/^    max-num-batched-tokens: .*/    max-num-batched-tokens: $batch/" "$HERE/radiance/$image.yaml" > "$RR/tmp/radiance.yaml"
    chmod 644 "$RR/tmp/radiance.yaml"
    systemctl stop "$UNIT" 2>/dev/null || true
    systemctl reset-failed "$UNIT" 2>/dev/null || true
    systemd-run --quiet --unit="$UNIT" -p MemoryMax="${cap}G" -p MemorySwapMax=0 -p OOMPolicy=kill -p LimitMEMLOCK=infinity \
        -p RemainAfterExit=no -p TimeoutStopSec=40 -p KillMode=mixed \
        $(for d in HSA_ENABLE_DXG_DETECTION=1 HOME=/tmp XDG_CACHE_HOME=/tmp/.cache GPU_MAX_ALLOC_PERCENT=100 GPU_MAX_HEAP_SIZE=100 \
            LD_LIBRARY_PATH=/opt/rocm72:/usr/lib/x86_64-linux-gnu:/usr/lib/wsl/lib LD_PRELOAD=/usr/lib/x86_64-linux-gnu/wslkfd.so RADIANCE_AQL_HOST_KARGS=1 "$@"; do echo "--setenv=$d"; done) \
        /bin/bash -c 'log=$1; shift; exec "$@" >>"$log" 2>&1' moe "$LOGS/$name-server.log" \
        /usr/sbin/chroot --userspec=1000:1000 "$RR" /opt/radiance/bin/radiance --config /tmp/radiance.yaml
    sleep 1
    state
}

state() {    # one line: ready | loading | dead, then memory numbers
    local s=loading cg v
    if ! systemctl is-active -q "$UNIT"; then
        echo "dead result=$(systemctl show "$UNIT" -p Result --value) status=$(systemctl show "$UNIT" -p ExecMainStatus --value)"
        return
    fi
    curl -fsS -m 3 http://127.0.0.1:8096/health 2>/dev/null | grep -Eq 'healthy|"resident"' && s=ready
    cg=/sys/fs/cgroup$(systemctl show "$UNIT" -p ControlGroup --value)
    [[ $(cat "$cg/memory.max" 2>/dev/null) =~ ^[0-9]+$ ]] || { systemctl stop "$UNIT"; echo "dead result=no-memory-limit status=0"; return; }
    v=$(awk '/^(anon|shmem) /{s += $2} END {printf "%d", s / 1048576}' "$cg/memory.stat")
    echo "$s server_mib=$v peak_mib=$(( $(cat "$cg/memory.peak" 2>/dev/null || echo 0) >> 20 )) wsl_available_mib=$(awk '/MemAvailable/{print int($2 / 1024)}' /proc/meminfo) oom_kills=$(awk '/^oom_kill /{print $2}' "$cg/memory.events")"
}

bench() {
    mkdir -p "$R/home/moe/out"; chown 1000:1000 "$R/home/moe" "$R/home/moe/out"
    local rc=0
    in_root timeout 1500 /opt/recipe/.venv/bin/python /opt/bench.py "/home/moe/out/$1.json" /opt/recipe/tabbyAPI/api_tokens.yml "$2" "$3" || rc=$?
    cp "$R/home/moe/out/$1.json" "$LOGS/$1-bench.json" || true
    return $rc
}

soak() {
    local rc=0
    in_root timeout 900 /opt/recipe/.venv/bin/python /opt/soak.py "$2" || rc=$?
    cp "$R/home/moe/out/soak.json" "$LOGS/$1-soak.json" || true
    return $rc
}

sample() { exec /bin/bash "$HERE/sample.sh" "$LOGS/$1-samples.csv"; }

stop() {
    systemctl stop "$UNIT" 2>/dev/null || true
    dmesg 2>/dev/null | grep -iE 'dxg|oom|killed process' | tail -n 60 > "$LOGS/dmesg.txt" || true
    # Belt and braces: the server is configured not to print its keys
    local k
    for k in $(sed -n 's/^\(api_key\|admin_key\): *//p' "$R/opt/recipe/tabbyAPI/api_tokens.yml" 2>/dev/null); do
        sed -i "s/$k/REDACTED/g" "$LOGS"/*.log "$LOGS"/*.json 2>/dev/null || true
    done
}

pinprobe() {
    systemd-run --quiet --pipe --wait --collect -p MemoryMax=14G -p MemorySwapMax=0 -p LimitMEMLOCK=infinity \
        /usr/sbin/chroot --userspec=1000:1000 "$R" /usr/bin/env -i HOME=/home/moe PATH=/usr/bin:/bin HSA_ENABLE_DXG_DETECTION=1 \
        ROCPROFILER_REGISTER_ENABLED=0 timeout 90 /opt/recipe/.venv/bin/python /opt/pinprobe.py 2>&1 | tee "$LOGS/pinprobe.txt"
}

memtotal() { awk '/MemTotal/{print int($2 / 1024)}' /proc/meminfo; }

unmount() {
    local m pk a b
    systemctl stop "$UNIT" 2>/dev/null || true
    for m in "$RR" "$R" "$SQ"; do
        if mountpoint -q "$m"; then umount -R "$m" || { sleep 2; umount -R "$m"; }; fi
    done
    mountpoint -q "$DISK" && umount "$DISK"
    ! findmnt -rno TARGET | grep -q '^/mnt/moe-' || die "something is still mounted; run 'wsl --shutdown' to detach the disk"
    if [ -f /run/moe-disk ]; then
        read -r pk a b < /run/moe-disk
        if [ "$(writes "$pk")" = "$a $b" ]; then echo "2 TB disk: no writes were sent to it"
        else die "WARNING: write counters of the 2 TB disk changed: $a $b -> $(writes "$pk")"; fi
        rm -f /run/moe-disk
    fi
}

cmd=${1:?command}; shift
"${cmd//-/_}" "$@"

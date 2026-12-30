#!/bin/bash
# Pack localhost/wsl-moe-runtime:1 into a read-only squashfs. LZ4 because the WSL kernel's squashfs has no zstd.
set -euo pipefail
out=$HOME/wsl-moe; tmp=runtime.squashfs.partial
rm -f "$out/$tmp"
podman build -q -t localhost/wsl-moe-mksquash - <<'C'
FROM docker.io/library/ubuntu@sha256:f610ab94648195aa356059f5b41d6085c9d4d903c072430cdd1af7bdb646106b
RUN apt-get update && apt-get install -y --no-install-recommends squashfs-tools && rm -rf /var/lib/apt/lists/*
C
podman run --rm --network none --security-opt label=disable --cpus 6 --memory 6g --mount type=image,src=localhost/wsl-moe-runtime:1,dst=/src -v "$out:/out" \
  localhost/wsl-moe-mksquash nice mksquashfs /src "/out/$tmp" -comp lz4 -Xhc -b 256K -mem 2G -no-progress -noappend
mv "$out/$tmp" "$out/runtime.squashfs"
cd "$out" && sha256sum runtime.squashfs | tee runtime.squashfs.sha256; ls -la "$out"

"""Keep part of the card out of PyTorch's memory pool, also after the model has loaded. ExLlamaV3 only limits itself
while loading; later its pool can fill the card. From rdna4-lab's serve/ablation/sitecustomize.py."""
import os
import sys
from functools import wraps


def reserve_vram(reserve_mib):
    import torch

    set_fraction = torch.cuda.set_per_process_memory_fraction

    @wraps(set_fraction)
    def limited(fraction, device=None):
        total = torch.cuda.get_device_properties(device).total_memory
        return set_fraction(max(0.0, min(fraction, 1 - reserve_mib * 2**20 / total)), device=device)

    torch.cuda.set_per_process_memory_fraction = limited
    print(f" -- VRAM limit: {reserve_mib} MiB of the card stays out of PyTorch's pool", flush=True)


if sys.argv[0] == "main.py" and os.environ.get("RDNA4_VRAM_RESERVE_MIB"):
    try:
        reserve_vram(int(os.environ["RDNA4_VRAM_RESERVE_MIB"]))
    except Exception as error:
        raise SystemExit(f"Cannot reserve VRAM: {error}") from error

if sys.argv[0] == "main.py" and os.environ.get("WSL_HOST_PROF") == "1":
    import hostprof
    hostprof.start()

"""How much memory can this process page-lock for the GPU? Stops at the first refusal, or at 10 GiB."""
import torch
torch.cuda.init()
held, step = [], 512 << 20
total = int(open("/proc/meminfo").readline().split()[1]) >> 10
while len(held) * 512 < 10240:
    try:
        held.append(torch.empty(step, dtype = torch.uint8).pin_memory())
    except Exception as e:
        print(f"page-locked {len(held) * 512} MiB of {total} MiB WSL RAM, then: {str(e).splitlines()[0][:200]}")
        break
    print(f"{len(held) * 512} MiB", flush = True)
else:
    print(f"page-locked 10240 MiB of {total} MiB WSL RAM without a refusal (stopped there)")

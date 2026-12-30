# experimental-rdna4-wsl2

Running ExLlamaV3 models in **real WSL2 on a Radeon RX 9070 XT**, including Qwen4-35B-A3B with part of the model on the CPU. This is the messy test bench next to [rdna4-lab](https://github.com/parth-thakre/rdna4-lab), which is the thing you should install. Expect rough edges.

Only tested on one PC: RX 9070 XT, Ryzen 7 9700X, 32 GB RAM, Windows 11 build 26300, WSL 3.0.5, Adrenalin 32.0.32031.5009. The **RX 9060 XT is untested**.

## Results

<!-- results -->
Testing is still going on. First numbers for Qwen4-35B-A3B 3.65 bpw (128k context, 160 of 256 experts per layer on the CPU, DFlash2 drafting):

| Run | Coding prompt | Reading a 24.8k-token prompt | Load |
|---|---:|---:|---:|
| First run ever, kernels still compiling | 74.2 tok/s | 833 tok/s | 95 s |
| 16 GB RAM limit | 89.3 tok/s | 817 tok/s | 33 s |
| 14 GB RAM limit | 94.5 tok/s | 865 tok/s | 33 s |

The same PC and settings on Fedora gave 146 tok/s. All three WSL2 runs passed the chat, coding and recall checks. RAM isn't the cause of the gap: 14 GB was as fast as 16 GB, with almost no SSD reads.
<!-- /results -->

## How a run works

`run.ps1` goes through a list of experiments in [`experiments/`](experiments). Each one gets a fresh WSL VM, loads the model, and runs:

- a short chat, two 900-token coding answers, and two prompts with a code hidden in the middle that the model has to find (`bench.py`)
- 12 small coding tasks in a row, checking that each answer is valid Python (`soak.py`)
- for some, the same recall test close to the full context

Meanwhile `watch.ps1` logs Windows memory, VRAM and free space, and kills the model if C:, Windows' memory or VRAM gets too low. `report.py` turns a results folder into a table.

## GPU guard and 2 GB of free VRAM

`guard.ps1` runs as its own task and reads the card's sensors every 2 seconds. It shuts WSL down after three bad readings in a row: 90 °C edge, 100 °C hotspot or memory, the fan under 300 rpm with the GPU at 65 °C or more, unreadable sensors, or too little free VRAM. `run.ps1` refuses to start without it.

Every run also keeps 2 GiB of VRAM empty on top of what Windows is using. ExLlamaV3's memory pool can grow until the card is full, so `vram_limit/` caps it, using the same hook as rdna4-lab's Desktop presets. This leaves less room than the same preset has on Linux.

## The Linux disk stays read-only

The weights sit on a Linux btrfs drive that WSL borrows. Before anything touches it:

- `run.ps1` finds the disk by partition table ID, model, size and serial, never by number. It refuses the Windows disk and any disk with a drive letter.
- It is attached with `wsl --mount --bare`, so neither Windows nor WSL mounts it by itself.
- `guest.sh` sets the whole disk and every partition read-only in the kernel, then mounts it `ro,rescue=nologreplay` (a normal read-only btrfs mount can still replay its log).
- After each run it compares the disk's write counters. If they moved, or the disk doesn't detach, the whole queue stops.

This has worked here. It's your disk and your risk, though, so have a backup.

## Running it

You need WSL 2.4 or newer, an administrator PowerShell, about 45 GB of Windows commit (RAM plus page file), a btrfs drive with the weights, and the runtime image.

1. Build the runtime with [`image/Containerfile`](image/Containerfile) and pack it with [`image/pack.sh`](image/pack.sh). Put `runtime.squashfs` on the Linux drive.
2. Copy `serve`, `setup` and `bench` from rdna4-lab at commit `fe32170` into `repo/`, then `patch -d repo -p1 < patches/rdna4-lab-wsl2.patch`.
3. Copy `guard.ps1` to `C:\wsl-moe-guard` and this folder to something like `C:\wsl-moe-exp`, copy `config.example.env` to `config.env` and fill it in.
4. Start the guard in a second administrator PowerShell and leave it open. 2230 is 2 GiB plus the 177 MiB by which Windows' total for this card is larger than ROCm's. Then check, and run:

```powershell
powershell -ExecutionPolicy Bypass -File C:\wsl-moe-guard\guard.ps1 -MinFreeMiB 2230

powershell -ExecutionPolicy Bypass -File C:\wsl-moe-exp\run.ps1 -Check
powershell -ExecutionPolicy Bypass -File C:\wsl-moe-exp\run.ps1 -Queue experiments\models.json
```

If there is no Ubuntu yet, it installs a small one called `rdna4-moe` (about 2 GB). A stopped queue continues where it left off.

## Credits

[ExLlamaV3](https://github.com/turboderp-org/exllamav3), [TabbyAPI](https://github.com/theroyallab/tabbyAPI), AMD's [librocdxg](https://github.com/ROCm/librocdxg) and [rdna4-lab](https://github.com/parth-thakre/rdna4-lab) do the real work. Scripts here are [MIT](LICENSE).

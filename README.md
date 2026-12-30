# experimental-rdna4-wsl2

Running ExLlamaV3 and Radiance models in **real WSL2 on a Radeon RX 9070 XT**. This is the messy test bench next to [rdna4-lab](https://github.com/parth-thakre/rdna4-lab), which is the thing you should install. Expect rough edges.

Only tested on one PC: RX 9070 XT, Ryzen 7 9700X, 32 GB RAM, Windows 11 build 26300, WSL 3.0.5, Adrenalin 32.0.32031.5009. The **RX 9060 XT itself is untested**, see [below](#rx-9060-xt-the-code-path-works-the-card-is-untested).

## Results

<!-- results -->
All of this is on the RX 9070 XT with 2 GiB of VRAM kept free. "Passed" means a short chat, two coding answers and two long prompts with a hidden code all came back right, and all 12 small coding tasks were valid Python. I didn't grade the code beyond that.

### Glimmer: Radiance runs in WSL2, at Linux speed

Muse-Glimmer 1.5 30B, thinking off, one request at a time.

| Engine | Context | Coding prompt | 12 tasks, median incl. prompt time | Reading a long prompt | Longest prompt passed | Lowest free VRAM |
|---|---:|---:|---:|---:|---:|---:|
| Radiance Wave 3 | 32k | **255.6 tok/s** | 253 tok/s | 1,583 tok/s | 22,385 tokens | 2,219 MiB |
| Radiance Wave 3 | 64k | **250.9 tok/s** | 253 tok/s | 1,578 tok/s | 58,881 tokens | 2,058 MiB |
| ExLlamaV3, 3.0 bpw | 32k | 210.7 tok/s | 187 tok/s | 1,969 tok/s | 28,071 tokens | 2,085 MiB |
| ExLlamaV3, 3.0 bpw | 64k | 210.6 tok/s | 187 tok/s | 1,526 tok/s | 58,881 tokens | 2,176 MiB |

rdna4-lab measured 252 to 257 tok/s for the same engine and weights on Linux, on other coding prompts. 64k is about the limit with 2 GiB free: 128k went under it, and with a 96k setting Radiance only had room for about 57,500 tokens. Host-memory launch chaining made no difference, and 512-token batches used too much VRAM.

Radiance needs four things to start in WSL2, and `guest.sh` does all of them:

1. AMD's [librocdxg](https://github.com/ROCm/librocdxg) next to its HSA runtime
2. a few small glibc libraries that Windows' `libdxcore.so` wants and the minimal image leaves out
3. [`radiance/wslkfd.c`](radiance/wslkfd.c), a tiny preload library. Radiance opens `/dev/kfd` directly, which WSL doesn't have. The library stands in for it and refuses every request, and Radiance then uses the fallbacks it already has
4. `RADIANCE_AQL_HOST_KARGS=1`, which keeps kernel arguments in normal RAM. I set this to be safe and haven't tried without it

The stock 2.13.0 image also needs the ROCm 7.2 runtime from the Wave 3 image, since its own is newer than librocdxg supports.

ExLlamaV3 needs `EXL3_INT8_SLICE_N=2048` here. Without it, long prompts run out of memory on a 256 MiB scratch buffer for the drafter.

### RX 9060 XT: the code path works, the card is untested

I don't have a 9060 XT. What I can do is tell ROCm that my card is a `gfx1200`, the 9060 XT's chip (`HSA_OVERRIDE_GFX_VERSION=12.0.0`), so the engine loads the code a 9060 XT would run. With stock Radiance 2.13.0, Glimmer at 8k context passed everything that way, and its answers to all five test prompts were identical to a normal run on the same settings.

That says the software side should work. It says nothing about speed (the 9060 XT has half the compute units and half the memory bandwidth), its driver, or how much fits. The Wave 3 image is built for `gfx1201` only, and I haven't tried ExLlamaV3 as `gfx1200`. If you have a 16 GB 9060 XT and want to try, open an issue.

### Qwen4-35B-A3B: one setting fixes the slowdown

3.65 bpw on ExLlamaV3, 128k context, 160 of 256 experts per layer on the CPU, DFlash2 drafting, 14 GB RAM limit. Every row passed.

| Setting | 12 tasks, median | Time per decode step | Reading a 24.8k-token prompt |
|---|---:|---:|---:|
| Defaults (4 runs) | 95.5 to 105.7 tok/s | 60 to 62 ms | 880 to 900 tok/s |
| `EXL3_MOE_HOST_CORES=2` (2 runs) | 129.6, 148.6 tok/s | 44, 39 ms | 1,235, 1,357 tok/s |
| **`EXL3_MOE_HOST_CORES=3`** (2 runs) | **148.4, 150.1 tok/s** | 42, 39 ms | **2,909, 2,882 tok/s** |
| `EXL3_MOE_HOST_LPS=1,3,5,7,9,11,13,14,15` | 141.1 tok/s | 42 ms | 2,875 tok/s |

With `EXL3_MOE_HOST_CORES=3` it also found the hidden code in 127,826-token prompts, close to the full context, with 2,475 MiB of VRAM free. On the single coding prompt it did 120 to 128 tok/s. An earlier run of the same settings on Fedora did 146, so a smaller gap is left.

By default ExLlamaV3 gives its CPU experts 7 of the 8 cores and squeezes everything else onto the last one. On WSL2, three extra native threads in the server spin all the time, most likely librocdxg's, which turns GPU packets into Windows submissions in software. They ended up on that same core, and the main thread spent 51% of its time waiting for a CPU.

What it was not: RAM (14 GB was as fast as 16 GB), the GPU waiting for the CPU experts (0.03 ms median per layer), 4K pages (the experts are on 2 MB pages), or reading the n-gram table from the SSD (a 1 GB cache changed nothing). Moving the drafter's codebooks into VRAM didn't clearly help either.

### Qwen3.8 and Inkling

| Model (ExLlamaV3) | Context | Result with 2 GiB of VRAM free |
|---|---:|---|
| Qwen3.8 27B, SC 3.0 bpw | 32k | Passed: 178.9 tok/s on the coding prompt, 165.7 median on the 12 tasks, 31,158-token prompt recalled |
| Qwen3.8 27B, SC 3.0 bpw | 56k, 3 slots | Didn't load, not enough VRAM |
| Inkling 2 Mini, 3.6 bpw, MTP | 32k and 16k | Failed: loads, then runs out of VRAM |

NemoChonk wasn't tried. It needs more RAM than this PC has to spare in Windows.

tok/s depends on how many drafted tokens each task accepts, so time per step is the steadier number. Raw numbers per run are in [`results/`](results).
<!-- /results -->

## Just run Glimmer

[`glimmer/`](glimmer) starts Glimmer on Radiance Wave 3 with 64k context and keeps it running for your apps. It doesn't need the Linux drive, the test runner or administrator rights: the weights are downloaded into the WSL distro on C:.

1. If you have no `rdna4-moe` distro yet: `wsl --install Ubuntu-24.04 --name rdna4-moe --no-launch`
2. Put these in one folder without spaces in its path, like `C:\rdna4-glimmer`: `glimmer.ps1`, `glimmer.sh`, `radiance/glimmer-wave3.yaml`, and the `glimmer-wave3.tar`, `librocdxg-1.2.2.so` and `wslkfd.so` from step 4 of [Running the tests](#running-the-tests)
3. Run setup once. It downloads 17.9 GB, wants 25 GB free on C:, and can resume:

```powershell
powershell -ExecutionPolicy Bypass -File C:\rdna4-glimmer\glimmer.ps1 -Setup
```

Then double-click **Start Glimmer** on the desktop. The API is at `http://127.0.0.1:8096/v1` (OpenAI-compatible, no key), and the model is called `glimmer-coder393-wave3`. Closing the window stops it. It leaves 2 GiB of VRAM free on top of what Windows uses when it starts. The GPU guard below is only for the tests and doesn't run with it.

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

## Running the tests

This is a test runner, not an app: it loads a model, measures it and shuts it down.

You need WSL 2.4 or newer, an administrator PowerShell, about 45 GB of Windows commit (RAM plus page file), a btrfs drive with the weights, and the runtime image.

1. Build the runtime with [`image/Containerfile`](image/Containerfile) and pack it with [`image/pack.sh`](image/pack.sh). Put `runtime.squashfs` on the Linux drive.
2. Copy `serve`, `setup` and `bench` from rdna4-lab at commit `fe32170` into `repo/`, then `patch -d repo -p1 < patches/rdna4-lab-wsl2.patch`.
3. Copy `guard.ps1` to `C:\wsl-moe-guard` and this folder to something like `C:\wsl-moe-exp`, copy `config.example.env` to `config.env` and fill it in.
4. For Radiance, export the [Wave 3 image](https://github.com/parth-thakre/rdna4-lab/blob/main/docs/radiance.md#wave-3) (and the stock one if you want it) with `docker export` to `radiance/glimmer-wave3.tar` and `radiance/glimmer-stock.tar`. Put `librocdxg.so.1.2.2` from AMD's `rocdxg-roct` 1.2.2 package in `radiance/` as `librocdxg-1.2.2.so`, and build `wslkfd.so` with the command at the top of `wslkfd.c`.
5. Start the guard in a second administrator PowerShell and leave it open. 2230 is 2 GiB plus the 177 MiB by which Windows' total for this card is larger than ROCm's. Then check, and run:

```powershell
powershell -ExecutionPolicy Bypass -File C:\wsl-moe-guard\guard.ps1 -MinFreeMiB 2230

powershell -ExecutionPolicy Bypass -File C:\wsl-moe-exp\run.ps1 -Check
powershell -ExecutionPolicy Bypass -File C:\wsl-moe-exp\run.ps1 -Queue experiments\models.json
```

If there is no Ubuntu yet, it installs a small one called `rdna4-moe` (about 2 GB). A stopped queue continues where it left off.

## Credits

[ExLlamaV3](https://github.com/turboderp-org/exllamav3), [TabbyAPI](https://github.com/theroyallab/tabbyAPI), AMD's [librocdxg](https://github.com/ROCm/librocdxg), [Radiance](https://git.radiance.stilldeadco.de/radiance/radiance-ro), [bernardolsp's Wave 3 patches](https://github.com/bernardolsp/rx-9070-xt-local-ai) and [rdna4-lab](https://github.com/parth-thakre/rdna4-lab) do the real work. Scripts here are [MIT](LICENSE).

# neb-miner

A single-file Bash control panel for mining **NEB** (Neural Engine Byte, `-a neb`) on NVIDIA GPUs with [suprminer](https://github.com/ocminer/suprminer). It is built for rented GPU pods (Lium, Vast, RunPod), which run as root in a container with no systemd and often no `ps`.

It installs and verifies the miner, keeps it running, fails over between pools, and shows a status dashboard. Use the keyboard menu or run it headless over SSH. `deploy-fleet.sh` installs it on and controls a whole list of pods from your own machine.

## One pod

```sh
curl -fsSL https://raw.githubusercontent.com/codyvolckmar/neb-miner/main/install.sh | NEB_WALLET=neb1YOURADDRESS NEB_WORKER=pod1 bash
```

Or copy the repo over and run `NEB_WALLET=neb1... bash install.sh` (it uses the `miner-neb.sh` next to it).

This installs the panel as `/usr/local/bin/neb-miner`. It downloads suprminer and `neb-datasets.bin`, checks both against pinned SHA-256 hashes, and starts mining once preflight passes.

## Many pods

```sh
cp hosts.example.txt hosts.txt         # one pod per line: worker  user@host  port
NEB_WALLET=neb1YOURADDRESS ./deploy-fleet.sh deploy
./deploy-fleet.sh status               # one line per pod: state, hashrate, shares
./deploy-fleet.sh stop | start | restart | selftest
./deploy-fleet.sh ssh pod1             # shell on one pod
```

It runs in parallel over SSH key auth. The panel is streamed from this directory, so GitHub isn't needed. Each pod's worker name comes from `hosts.txt`. Full output goes to `fleet-logs/<worker>.log`. Set `NEB_SSH_KEY=~/.ssh/lium` if the key isn't your default.

## Commands

| Command | What it does |
|---|---|
| `neb-miner` | Interactive menu (whiptail, installed if missing) |
| `--status [lines]` | State, pool, per-GPU hashrate/temp/power/shares, log tail |
| `--preflight` | Checks the binary, the CUDA/NVML libs, GPUs (sm 7.5+), the driver (warns below 580), and the wallet |
| `--start` / `--stop` / `--restart` | Headless control |
| `--ensure` | Start only if configured and not running. Used by the login hook and as a pod start command |
| `--install` | Download and verify suprminer and the dataset |
| `--selftest` | suprminer `--neb-test`: GPU-vs-CPU result check on both datasets plus a benchmark. The miner must be stopped. |
| `--autostart on\|off` | `@reboot` cron entry. Most containers don't run cron, so use the pod's start command instead. |

| Env var | Default | Meaning |
|---|---|---|
| `NEB_WALLET` | (none) | `neb1…` address |
| `NEB_WORKER` | hostname | Worker name shown on the pool |
| `NEB_PER_GPU` | `1` | One worker per GPU (`<worker>_gpuN`). `0` = one miner for all cards |
| `NEB_POOLS` | suprnova EU (TLS), suprnova APAC (TLS), cryo-pool | Comma-separated list, primary first |
| `NEB_MINER_DIR` | `/opt/neb` | Where everything lives |

If you set an env var explicitly, it overrides `miner.conf`, so you can redeploy with a new wallet or worker.

## How it works

- **Install.** Pins suprminer `1.9.68` (`SHA`) and the NEB 1.0.1 dataset (`DATASET_SHA`). It refuses to install on a hash mismatch.
- **One worker per GPU.** On a multi-GPU pod, each card gets its own suprminer process (`-d N`), API port (4068, 4069, …) and pool worker: `pod1_gpu0`, `pod1_gpu1`, …. The pool's Workers tab then shows exactly which card is weak or dead. A crashing card only restarts itself, and the status shows `DEGRADED 2/3 miners up`. A single-GPU pod keeps the plain worker name. Turn this off with Settings → W, `PER_GPU=0` in `miner.conf`, or `NEB_PER_GPU=0`.
- **Supervisor.** Started with `setsid nohup`, so it survives SSH logout. Each loop re-reads `miner.conf` and runs `suprminer-neptune -a neb -o <pool> -u <wallet>.<worker> -p x -b <API_PORT>` with `CUDA_DEVICE_ORDER=PCI_BUS_ID`, so `-d` indices match `nvidia-smi`.
- **Pool failover.** suprminer takes one pool and retries it forever, so the supervisor handles failover:
  - If the miner exits within 120 s, it moves to the next pool.
  - If the miner's API shows no new accepted share for `STALL` seconds (default 900), it moves to the next pool.
  - After `FAILBACK` seconds on a backup (default 1800), it goes back to the primary.
- **Stop.** Sends SIGINT first. That is suprminer's clean shutdown, which submits shares already found. It then sends SIGKILL and sweeps strays, including orphaned supervisors.
- **Status.** Reads suprminer's ccminer-style API (`summary`, `threads`) on `127.0.0.1:4068` and shows one line per GPU. A card at 0 H/s is marked `<-- NOT HASHING`. States are `RUNNING`, `CRASH LOOPING` (supervisor up, no miner; shows the last error) and `STOPPED`.
- **Survives SSH drops.** The supervisor runs in its own session with SIGHUP ignored. On full-systemd hosts it runs as a transient `neb-miner` system service, outside the SSH session, so logind's session cleanup can't kill it. If a run ends without a stop request, the next start logs why: **POD RESTARTED** (with times) or **KILLED** (OOM, session cleanup or a manual kill).
- **Resumes on login.** `install.sh` adds `neb-miner --ensure` to `/root/.bashrc`, so a pod that restarted while you were away resumes mining the moment you SSH back in. Opt out with `NEB_NO_LOGIN_HOOK=1`. For restarts with nobody logging in, set the pod's start command to `neb-miner --ensure`.
- **No procps needed.** Process checks read `/proc` directly.

Hashrate swings a lot between blocks: Kepler (even heights) and TESS (odd heights) differ 10–20× on the same card. Compare earnings on the pool, not by MH/s.

## Requirements

- x86_64 Linux. The NVIDIA GPU must be compute capability 7.5+ (GTX 16xx, RTX 20 series or newer, A100/H100).
- The NVIDIA driver must be visible in the container (`libcuda.so.1`, `libnvidia-ml.so.1`, `nvidia-smi`). 610+ is recommended.
- `bash`, `curl`, `tar`, `sha256sum`. apt installs any that are missing.

## Files (`/opt/neb`)

```
suprminer-neptune   miner (pinned, SHA-256 verified)
neb-datasets.bin    NEB 1.0.1 dataset (pinned, SHA-256 verified)
miner.conf          POOLS WALLET WORKER DEVICES PER_GPU EXTRA API_PORT STALL FAILBACK
supervisor.sh       generated restart / failover loop
supervisor.pid      lanes  miner.<lane>.pid  pool.<lane>.cur
miner.log           miner + supervisor events (not rotated: Settings > Truncate)
```

suprminer is a closed-source third-party binary: 0% NEB dev fee, and suprnova charges a 1% pool fee. This project is not affiliated with suprminer, suprnova, cryo-pool or the NEB project. MIT.

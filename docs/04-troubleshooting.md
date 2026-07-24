# Troubleshooting — Pascal / llama.cpp / local LLM stack

Reference format: symptom → cause → fix. Every entry here was hit in practice on a 4× GTX 1080 Ti deployment.

---

## Build and toolchain

### `no kernel image is available for execution on the device`
**Cause:** the binary wasn't compiled for your GPU's compute capability, or a CUDA 13 toolchain was used.
**Fix:** rebuild with `-DCMAKE_CUDA_ARCHITECTURES=61` and `CUDACXX` pointing at a **CUDA 12.x** nvcc. Verify with `nvcc --version` before configuring — CUDA 13 cannot target SM 6.1 at all.

### `nvcc` reports a different version than expected
**Cause:** multiple toolkits installed; PATH resolves the wrong one.
**Fix:** `apt list --installed 'cuda-toolkit-*'` should show only the 12.x you want. Purge anything newer. Set PATH explicitly in `/etc/profile.d/cuda.sh`.

### `nvidia-smi` header shows a higher CUDA version than your toolkit
**Cause:** none — this is normal. The header reports the **maximum runtime the driver supports**, not your installed toolkit.
**Fix:** none needed.

### Missing `libssl-dev` / OpenSSL warnings during llama.cpp build
**Cause:** cpp-httplib wants OpenSSL for HTTPS support.
**Fix:** `apt install libssl-dev` and reconfigure. Only affects server-side TLS, which most local deployments don't use — but install it anyway if you may lose package-manager access later.

---

## Driver and GPU

### `Failed to initialize NVML: Driver/library version mismatch`
**Cause:** the on-disk driver was upgraded while the kernel module from the previous version is still loaded. Commonly caused by unattended upgrades.
**Fix:** reboot. To prevent recurrence, hold the driver packages and blacklist them from unattended upgrades:
```bash
sudo apt-mark hold $(dpkg-query -W -f='${Package}\n' | grep -i nvidia | grep <your-branch>)
```
**Watch for packages the obvious filter misses** — `libxnvctrl0` (name is nv**CTRL**), `dkms`, `libnvidia-egl-wayland1`. Blacklist file needs `^dkms$` and `^libxnvctrl0$` as explicit patterns alongside the `nvidia-` / `libnvidia-` / `cuda-` prefixes.

### Vendor CUDA repo silently replaces distro driver packages
**Cause:** NVIDIA's CUDA apt repository ships with **pin priority 600**, outranking the distro's 500. It offers the *same driver version in different packaging*, so `apt upgrade` swaps the entire driver stack and rebuilds DKMS for zero functional gain.
**Fix:** hold every NVIDIA-adjacent installed package. Audit with:
```bash
apt list --upgradable 2>/dev/null | grep -v '^Listing' | while IFS=/ read -r p rest; do
  apt-cache policy "$p" 2>/dev/null | grep -q 'developer\.download\.nvidia\.com' \
    && printf '%-32s %s\n' "$p" "$(apt-mark showhold | grep -qx "$p" && echo HELD || echo '*** NOT HELD ***')"
done
```

### GPUs disappear after a kernel update
**Cause:** DKMS didn't rebuild the module for the new kernel, or Secure Boot has a pending MOK enrollment.
**Fix:** `dkms status | grep nvidia` should list the running kernel. If not: `sudo dkms autoinstall && reboot`. With Secure Boot, check `mokutil --list-new`.

### GPUs invisible; `modinfo -F license nvidia` prints `Dual MIT/GPL`
**Cause:** the **open** kernel modules are installed. They do not support Pascal.
**Fix:** purge the open variants, reinstall the proprietary driver, reboot. Verify the license string reads `NVIDIA`.

---

## Hardware faults

### A specific GPU faults under multi-GPU load but passes single-GPU tests
**Symptoms:**
- `CUDA error: an illegal instruction was encountered`, always naming the same `current device: N`
- Crashes inside `ggml_backend_cuda_cpy_tensor_async` / `cudaMemcpyPeerAsync` — the **cross-GPU peer-copy path**
- Kernel log shows `Xid 62`, `Xid 31` (MMU fault), `Xid 8` on one PCI address
- Xids also appear from `modprobe` / `systemd-udevd` at boot, i.e. without your workload running
- Single-GPU heavy load on the same card runs clean

**Diagnosis:** compute silicon is fine; the fault is in the **PCIe link/slot or power delivery under multi-card draw**. Isolate by running the same load on one GPU at a time:

| Condition | Expected if link/power fault |
|---|---|
| Idle | clean |
| Single-GPU, light | clean |
| Single-GPU, heavy | clean |
| Multi-GPU, sustained | faults |

**Fix (software, immediate):** exclude the card via `CUDA_VISIBLE_DEVICES`. Verify it stays idle:
```bash
nvidia-smi --query-gpu=index,memory.used --format=csv
```
**Fix (hardware, real):** reseat the card, try a different PCIe slot, check PSU capacity and power cabling under simultaneous multi-card draw.

**Always check `dmesg | grep -i xid` before assuming a software cause.** An Xid names the failing card and ends the guessing.

### Process survives `kill -9`; `nvidia-smi` hangs
**Cause:** the process is in uninterruptible sleep (state `D`) inside a wedged CUDA context. Userspace cannot evict it; it holds VRAM indefinitely.
**Fix:** reboot. Nothing softer works. Check `ps -eo pid,stat,cmd | grep <proc>` — `D` state confirms it.

### Zombie processes stack up across restart attempts
**Cause:** each crashed-but-unkillable process keeps its VRAM allocation, so systemd's restart spawns a new instance that can't get clean GPU state. `systemd` logs `Found left-over process N in control group while starting unit. Ignoring.`
**Fix:** reboot, then fix the underlying crash before restarting the service.

---

## Silent failures — the dangerous ones

### Model appears to work but is ~10× slower; VRAM shows only a few MiB
**Cause:** **CPU fallback.** llama.cpp logged `ggml_cuda_init: failed to initialize CUDA` → `no usable GPU found, --gpu-layers option will be ignored`, then served correctly from CPU. Requests return HTTP 200. Nothing looks broken.

Common trigger: a prior CUDA fault poisoned driver state, so *no* GPU initializes until reboot.

**Detection — check live state, not logs:**
```bash
# during a request, GPUs holding the model must show real VRAM and non-zero utilization
nvidia-smi --query-gpu=index,memory.used,utilization.gpu --format=csv
```
Log-grepping for `no usable GPU` gives false positives from *past* incidents. Check current VRAM occupancy instead.

### Model doesn't fit after excluding a GPU
**Cause:** dropping from 3 cards to 2 left insufficient VRAM; llama.cpp fell back to CPU rather than failing loudly.
**Fix:** verify total VRAM covers weights + KV cache + compute buffers before reducing card count. Prefer excluding only the faulty card and keeping the rest.

### `hf download` reports success but downloads nothing
**Cause:** the `--include` pattern matched no filenames. Exits 0 with `Fetching 0 files`.
**Fix:** always verify with `ls` and a checksum manifest. Filenames vary more than expected (`bge-m3-FP16.gguf`, not `-F16`; `UD-Q4_K_M` for Unsloth Dynamic quants).

### Backups run forever without pruning
**Cause:** restic running inside a container takes the container's random hostname. `restic forget` groups by host, so every run creates a new single-snapshot group that retention never prunes. Also disables incremental backups (`no parent snapshot found` every time).
**Fix:** pass `--host <stable-name>` explicitly.

### Backup snapshot is enormous
**Cause:** exclude glob too narrow. `--exclude '/path/models/*.gguf'` does **not** match files one directory deeper.
**Fix:** use `--exclude '*.gguf'`. Verify snapshot size after the first run.

---

## Runtime and configuration

### Out of memory at startup
**Cause, in likelihood order:**
1. `--parallel N` divides one context pool into N slots — keeping 32K *per slot* at `--parallel 4` means `--ctx-size 131072`
2. Another process (or another user) holding VRAM
3. A heavier quantization than planned
4. Automatic tensor split misjudging — pin with `--tensor-split`

### Crash or garbage output only at long context with MoE + flash attention
**Cause:** known flash-attention edge case on some MoE architectures.
**Fix:** set `--flash-attn off` **and remove `--cache-type-v` in the same edit** — quantized V-cache requires flash attention. Or cap context around 24K with FA on.

### Decode got slower after "optimizing" KV cache to `q4_0`
**Cause:** q4_0 dequantization overhead exceeds its bandwidth savings on Pascal at long context.
**Fix:** use `q8_0` for both K and V.

### A newly downloaded model is absurdly slow
**Cause:** it's an I-quant (IQ2/IQ3/IQ4_XS). Codebook lookups are slow on SM 6.1.
**Fix:** use K-quants (Q4_K_M / Q5_K_M / Q6_K).

### Model lands on the wrong GPUs
**Cause:** CUDA's default device ordering doesn't match `nvidia-smi` indices.
**Fix:** set `CUDA_DEVICE_ORDER=PCI_BUS_ID` alongside `CUDA_VISIBLE_DEVICES`. Verify placement with `nvidia-smi` after start.

### Empty response from a reasoning model with a low `max_tokens`
**Cause:** reasoning models emit a thinking phase (`reasoning_content`) before the answer (`content`). With few tokens, they spend them all thinking.
**Fix:** allow ≥512 tokens; read `.content` only after `finish_reason == "stop"`. **Health-check scripts that assert on `content` with a small token budget will false-fail forever.**

---

## Containers and networking

### Container can't reach a service on the host
**Cause:** `host.docker.internal:host-gateway` resolves to the **default bridge** gateway (typically `172.17.0.1`). If your service binds a *custom* bridge's gateway, nothing is listening there.
**Fix:** pin the address explicitly:
```yaml
extra_hosts:
  - "host.docker.internal:172.30.0.1"   # your custom bridge's gateway
```

### Service is reachable from the LAN despite firewall rules
**Cause:** **Docker's iptables rules bypass UFW.** A published port is exposed regardless of firewall configuration.
**Fix:** bind explicitly — `"127.0.0.1:3000:8080"`, not `"3000:8080"`. Assert it in a health check:
```bash
ss -tln | awk '{print $4}' | grep -E ':(3002|9090)$' | grep -qv '^127\.0\.0\.1' && echo EXPOSED
```

### Service fails to bind at boot, then recovers
**Cause:** race with Docker creating the bridge network the service binds to.
**Fix:** `StartLimitIntervalSec=0` in the unit so it retries indefinitely rather than being rate-limited into failure.

### Web search returns nothing (SearXNG + Open WebUI)
**Cause:** `settings.yml` is missing `json` under `formats:`. The JSON API is what Open WebUI consumes.
**Fix:** add it and restart the container.

### Container writes files your user can't read
**Cause:** container runs as root or an unrelated UID.
**Fix:** either set `user: "<uid>:<gid>"` in compose (works for Prometheus, Grafana), or run maintenance tooling in a container too. **Note:** forcing `--user` on an image that expects its own home directory can break it — paths derived from `$HOME` collapse and SQLite migrations fail. Test after changing.

### Compose deletes services you didn't mention
**Cause:** splitting one project name across multiple compose files; `--remove-orphans` with only one `-f` deletes services defined in the other.
**Fix:** always pass every `-f` file, or avoid `--remove-orphans`.

---

## Custom OpenAI-compatible endpoints

### `Incorrect API key provided ... platform.openai.com`
**Cause:** the client is calling the real OpenAI API — your base URL isn't being applied. Usually because the model name lacks a provider prefix.
**Fix:** prefix the model with `openai/` (e.g. `openai/my-model-alias`) so LiteLLM-based clients route to a custom endpoint, and confirm the base URL field is saved.

### `LLM Provider NOT provided`
**Cause:** model string has an unrecognized prefix (e.g. `vendorname/model`).
**Fix:** use `openai/` plus the exact alias your server reports:
```bash
curl -s -H "Authorization: Bearer $KEY" http://<host>:<port>/v1/models | jq -r '.data[].id'
```

---

## Operations

### Health check fails on something you changed deliberately
**Cause:** the check asserts an outdated policy.
**Fix:** update the check to assert the *intended* posture in both directions — e.g. "port A must be public **and** ports B, C, D must not be" — rather than deleting it. A check that only fails on accidents is worth keeping.

### Disk filling on a shared machine
**Order to investigate:** `docker system prune -f` → container upload directories → forgotten model downloads → journal size (`journalctl --vacuum-size=1G`) → backup retention policy.

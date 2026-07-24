# Benchmarks — 4× GTX 1080 Ti, mid-2026

All numbers measured on one machine, stated with the methodology so you can reproduce or dispute them. Where something is an estimate rather than a measurement, it says so explicitly.

## Test system

| | |
|---|---|
| GPUs | 4× GTX 1080 Ti, 11 GB each, Pascal / **compute capability 6.1**, no NVLink |
| Effective GPUs | **3** — one card is faulty under multi-GPU load (see [troubleshooting](04-troubleshooting.md)) |
| CPU / RAM | 40 threads, dual socket, 251 GB |
| OS / driver | Ubuntu 22.04, kernel 5.15, NVIDIA **535.309.01**, CUDA **12.2** toolkit |
| Engine | llama.cpp build a8dc0e326, `-DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=61` |
| Power | capped at 200 W per card (from 250 W default) for thermals |

**Why 3 GPUs, not 4:** one card throws `Xid 62/31/8` and CUDA "illegal instruction" errors under sustained multi-GPU load, while passing single-GPU heavy load cleanly. It's excluded via `CUDA_VISIBLE_DEVICES`. Every number below is therefore from **three** cards — treat them as a conservative floor for a healthy 4-card system.

---

## 1. Raw throughput

Model: **Qwen3.6-35B-A3B** (MoE, 35B total / ~3B active), Unsloth Dynamic **Q4_K_M**, 20.60 GiB.

```bash
CUDA_DEVICE_ORDER=PCI_BUS_ID CUDA_VISIBLE_DEVICES=0,1,3 llama-bench \
  -m Qwen3.6-35B-A3B-UD-Q4_K_M.gguf -ngl 999 -fa 1 -p 512 -n 128
```

| Test | Result |
|---|---|
| **pp512** (prefill) | **1035.09 ± 5.64 tok/s** |
| **tg128** (decode) | **60.54 ± 0.69 tok/s** |

Prefill matched pre-deployment estimates almost exactly. **Decode came in at roughly twice the estimate** — projections based on single-card-with-offload figures understate a fully GPU-resident MoE across multiple cards.

A note on the excluded card: the same benchmark run with the faulty GPU included scored `pp512 1040.72 ± 7.20` / `tg128 57.24 ± 1.45`. Prefill was statistically identical, but decode was ~6% *worse* — a degrading card can drag the peer-copy path before it fails outright.

Real-world end-to-end: a short chat turn (~10 token prompt, 700 tokens generated) completes in **14.1 s**.

---

## 2. Concurrency — the interesting result

Identical 500-word prompts, `max_tokens 700`, fired simultaneously. `--ctx-size` scaled so each slot keeps a full 32K.

| Slots | Per-request latency | Effective throughput | Marginal gain |
|---|---|---|---|
| 1 | 14.1 s | 1.00× | — |
| 2 | 16.7 s | **1.69×** | +0.69 |
| 3 | 22.1 s | **1.91×** | +0.22 |
| 4 | 27.1 s | 2.08× | +0.17 |

**Two users get their answers in 16.7 s instead of one waiting 28 s.** That's real parallelism, not time-slicing.

**Why it works:** with only ~3B active parameters per token, a single request doesn't saturate memory bandwidth. There's headroom for a second and third stream. A dense model of similar quality would not behave this way.

**Chosen setting: `--parallel 3 --ctx-size 98304`** — three users, no queueing, latency still comfortable. Past 3, you pay 23% more latency for 9% more work.

**Important caveat:** these are *short* prompts (~10 tokens in). Concurrency helps chat turns. It does **not** rescue several users simultaneously pasting long documents — prefill dominates there, and prefill is the bottleneck (§4).

**Unused slots are free.** A solo user still gets 14.1 s whether the server is configured for 1 slot or 3.

Reproduce: [`benchmarks/run-concurrency-test.sh`](../benchmarks/run-concurrency-test.sh)

---

## 3. KV cache cost — cheaper than expected

Measured VRAM (total across 3 cards) while scaling context:

| Config | Total context | Extra VRAM vs baseline |
|---|---|---|
| `--parallel 1 --ctx-size 32768` | 32K | baseline |
| `--parallel 2 --ctx-size 65536` | 64K | **~+450 MiB** |
| `--parallel 3 --ctx-size 98304` | 96K | **~+1.0 GiB** |
| `--parallel 4 --ctx-size 131072` | 128K | **~+1.5 GiB** |

With `--cache-type-k q8_0 --cache-type-v q8_0` and grouped-query attention, KV cache is close to negligible. **Context length is not the memory constraint on this model — prefill time is the constraint.**

(Quantized V-cache requires flash attention. If you disable `--flash-attn`, remove `--cache-type-v` in the same edit or the server won't start.)

---

## 4. Prefill is the real ceiling

Pascal has **no tensor cores** and weak native FP16. Prompt processing is roughly **5× slower** than a comparable modern card, and it degrades further as context grows.

Practical consequences, and the reason for several design choices in this repo:

- **32K working context, not 256K.** The model advertises far more; filling it takes minutes of time-to-first-token on this hardware. 64K is reserved for deliberate single-document sessions.
- **RAG beats context-stuffing.** Retrieving 5–15K relevant tokens sidesteps the prefill wall entirely. One document → paste it. Many documents → retrieve.
- **Deep research is slow but thorough.** A full multi-source academic report (262 LLM calls, 1.44 M tokens, 75 papers from arXiv/OpenAlex/Semantic Scholar) took **~90 minutes**. 88% of tokens went to the model's internal reasoning, not to search or synthesis. This is an overnight tool, not an interactive one.

---

## 5. Quantization on Pascal

| Format | Verdict |
|---|---|
| **K-quants** (Q4_K_M, Q5_K_M, Q6_K) | ✅ Use these. Q4_K_M is the sane default; Q5/Q6 when VRAM allows and code accuracy matters. |
| **Unsloth Dynamic** (`UD-` prefix) | ✅ Mixed-precision layers, still K-quants underneath — Pascal-safe, better quality per byte. |
| **I-quants** (IQ2/IQ3/IQ4_XS…) | ❌ Avoid. Codebook-lookup dequantization is slow on SM 6.1. |
| **KV cache `q8_0`** | ✅ Halves KV memory, negligible quality cost. |
| **KV cache `q4_0`** | ❌ Dequant overhead can exceed the bandwidth savings at long context. |

---

## 6. Thermals and power

Four adjacent blower cards in one chassis. Capped at **200 W** (from 250 W default) — costs a few percent performance on bandwidth-bound work, buys a large thermal and acoustic margin.

| State | Temperature |
|---|---|
| Idle | 21–31 °C |
| Sustained multi-slot generation | 51–56 °C |
| Throttle threshold | ~91 °C |

Ample headroom. Power capping is applied at boot via a systemd unit so it survives reboots without manual intervention.

---

## 7. What this hardware is and isn't good for

**Good:**
- Private single-user or small-team (≤3 concurrent) research assistant
- 27–35B-class MoE models at Q4–Q6, fully GPU-resident
- RAG over a personal paper/code library
- Long-running, unattended deep research
- Anything where privacy, offline operation, or zero per-token cost matters more than speed

**Not good:**
- 70B+ dense models (single-digit tok/s — technically possible, practically useless)
- Interactive use of very large contexts (128K+) — prefill makes it painful
- High-concurrency serving beyond a handful of users
- Anything needing the modern PyTorch/vLLM/TensorRT ecosystem

---

## Reproducing these

```bash
# raw throughput
llama-bench -m <model.gguf> -ngl 999 -fa 1 -p 512 -n 128

# concurrency curve
./benchmarks/run-concurrency-test.sh
```

Numbers will differ with model, quantization, card count, and driver version. The *shapes* — prefill-bound, MoE-friendly, cheap KV cache, concurrency that scales sublinearly but usefully — should hold across Pascal-class hardware.

If you run this on 4 healthy cards, P40s, or another SM 6.1 setup, results are welcome via issue or PR. There is very little published data on this hardware in 2026, which is most of why this repo exists.

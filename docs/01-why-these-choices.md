# Why these choices

Every decision in this stack traces back to two facts about Pascal-era GPUs, and one about the workload. If you understand those three things, the rest of the architecture is close to forced.

---

## The three facts

**1. No tensor cores.** Pascal (SM 6.1) predates them. FP16 matrix throughput is poor — roughly 0.18 TFLOPS on a 1080 Ti. Anything compute-heavy is ~5× slower than a modern card of similar memory size.

**2. Bandwidth is the ceiling, not compute.** For token generation, the limiting factor is moving weights from VRAM to the cores. This is true on modern hardware too, but on Pascal the compute deficit means you hit *other* walls first — specifically during prefill.

**3. The workload is asymmetric.** Reading a document is compute-heavy (prefill: all tokens processed in parallel). Writing a response is bandwidth-heavy (decode: one token at a time). **Pascal is bad at the first and acceptable at the second.**

Everything below follows.

---

## Engine: llama.cpp, and effectively nothing else

This isn't a preference. It's what compiles and runs.

| Engine | Status on SM 6.1 | Why |
|---|---|---|
| **llama.cpp** | ✅ Supported | Maintains explicit CUDA architecture targets; builds cleanly with `-DCMAKE_CUDA_ARCHITECTURES=61` |
| Ollama | ⚠️ Works | Wraps llama.cpp, so inherits support — but abstracts away the KV-cache, flash-attention, and batching controls you need when VRAM is tight |
| vLLM | ❌ No | Requires compute capability ≥ 7.0; PyTorch 2.8 dropped SM 6.1 |
| SGLang | ❌ No | Same PyTorch/Triton constraint |
| TGI | ❌ No | Same |
| TensorRT-LLM | ❌ No | Built around tensor cores |
| ExLlamaV2 / V3 | ❌ No | Kernels assume Ampere-era features |

**The hard constraint: CUDA 13 removed offline compilation for architectures below 7.5.** Pascal, Maxwell, and Volta are all excluded. You must build against a CUDA 12.x toolkit. Installing CUDA 13 on a Pascal host produces binaries that cannot target the hardware.

Note that the driver's reported "CUDA Version" (in `nvidia-smi`) is the *maximum runtime it supports*, not your toolkit. A 535-branch driver reporting 12.2 pairs correctly with a 12.2 toolkit.

**Practical implication:** the GGUF ecosystem is your model ecosystem. Anything distributed only as safetensors-for-vLLM is out of reach unless someone converts it.

---

## Model: low-active-parameter MoE

This is the highest-leverage decision in the whole stack.

**The problem with dense models:** a 30B dense model uses all 30B parameters for every token. On bandwidth-limited hardware, that's 30B parameters' worth of memory traffic per token. Decode speed falls roughly linearly with size.

**What MoE changes:** a Mixture-of-Experts model has many expert sub-networks but routes each token through only a few. A model with 35B total parameters but ~3B *active* per token reads far less memory per token — so it decodes at roughly the speed of a 3B dense model while reasoning closer to its full size.

On hardware where bandwidth is the ceiling, this is close to a free lunch.

**Measured consequence:** Qwen3.6-35B-A3B (35B total / ~3B active) at Q4_K_M gives **57 tok/s decode** on three 1080 Ti. A dense model of comparable quality would be several times slower.

**Second-order benefit — concurrency.** Because ~3B active parameters don't saturate memory bandwidth on a single request, there's headroom for parallel streams. Three concurrent users achieve 1.91× the throughput of one. A dense model that already saturates bandwidth would show much less scaling. (Full table in [benchmarks](03-benchmarks.md).)

**What to look for when choosing:** total parameters set VRAM and quality; **active** parameters set speed. Prefer a high total-to-active ratio. Models named like `35B-A3B` state both.

---

## Quantization: K-quants, Q4_K_M default

| Format | On Pascal |
|---|---|
| **Q4_K_M** | Default. Best size/quality tradeoff; fits a 35B MoE in ~21 GB |
| **Q5_K_M / Q6_K** | Step up when VRAM allows, especially for code generation where quantization error hurts more |
| **Q8_0** | Near-lossless, rarely worth the VRAM here |
| **Unsloth Dynamic (`UD-` prefix)** | Mixed-precision layers, still K-quants underneath — better quality per byte, Pascal-safe |
| **I-quants (IQ2/IQ3/IQ4_XS…)** | **Avoid.** Codebook-lookup dequantization is slow on SM 6.1 |

**KV cache:** `q8_0` for both K and V. Halves cache memory with negligible quality cost. Avoid `q4_0` — the dequantization overhead can exceed its bandwidth savings at long context.

**Coupling to be aware of:** quantized V-cache requires flash attention. If you ever disable `--flash-attn`, remove `--cache-type-v` in the same edit or the server won't start.

---

## Context: 32K, not 256K

The model advertises far more context than you should use. Two reasons:

**Prefill cost.** Filling a large context means processing every token of it — the compute-heavy operation Pascal is worst at. A 128K prompt means minutes of time-to-first-token. This is the single biggest quality-of-life factor in daily use.

**Effective ≠ advertised.** Models degrade well before their stated maximum. RULER-style evaluations consistently show usable context far below the headline number, on any hardware.

**Setting: 32K working context, 64K for deliberate single-document sessions.**

Note what is *not* the constraint: with grouped-query attention and `q8_0` cache, KV memory is nearly free — four slots at 32K each cost roughly 500 MiB total. **Context length is limited by time, not memory.**

---

## RAG over context-stuffing

Given that prefill is the bottleneck, the retrieval decision follows directly:

| Situation | Approach |
|---|---|
| One document, one question | Paste it into context. Simple, no retrieval loss |
| A library of documents | **RAG.** Retrieve 5–15K relevant tokens; skip the prefill wall entirely |
| Whole codebase | RAG with structure-aware chunking |

The point isn't that RAG produces better answers in the abstract — for a single document it often doesn't. The point is that **retrieval keeps the prompt small**, which on this hardware is the difference between a five-second response and a five-minute one.

**Components that fit this hardware:** a small embedding model (BGE-M3, ~1 GB, runs alongside the desktop on a spare card), a vector store (Qdrant), and optionally a reranker on CPU. The embedding model is small enough that it costs you nothing meaningful.

---

## Multi-GPU: layer split, not tensor split

Without NVLink, GPUs communicate over PCIe.

- **Layer split** (`--split-mode layer`) places different layers on different cards and runs them sequentially. Pools VRAM; adds little speed.
- **Tensor split** divides each layer across cards, requiring synchronization at every step. Over PCIe without NVLink, the sync cost dominates.

**Use layer split.** The value of multiple GPUs here is *capacity* — running a larger model, or more concurrent slots — not proportional throughput.

This also matters on dual-socket systems: cards attached to different CPU sockets communicate across the inter-socket link. Layer split's sequential execution keeps that traffic minimal.

---

## What this hardware is genuinely good at

Stating the positive case, since most write-ups only list limitations:

**Excellent fit:**
- Private research assistant for one person or a small team (≤3 concurrent)
- 27–35B-class MoE models, fully GPU-resident
- RAG over a personal library of papers or code
- Long-running unattended work — deep research, batch analysis — where wall-clock time matters less than privacy and cost
- Anywhere data cannot leave the building

**Where newer hardware buys little:** interactive chat with short prompts. A modern card is faster, but 57 tok/s already exceeds reading speed. The money saved is real.

**Poor fit:**
- 70B+ dense models — technically possible, single-digit tok/s
- Interactive use of very large contexts
- Serving more than a handful of concurrent users
- Anything requiring the modern PyTorch/vLLM/TensorRT ecosystem

---

## The upgrade question

If you outgrow this, the highest-leverage single change is **one modern GPU with tensor cores** — it eliminates the prefill bottleneck, which is the constraint that shapes everything above, and unlocks the entire engine ecosystem Pascal locks you out of.

Adding *more* Pascal cards buys VRAM capacity but doesn't touch the prefill wall. That's the wrong axis to spend on.

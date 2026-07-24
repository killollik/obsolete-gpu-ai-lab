# Concepts — a working glossary

The terms that actually matter when running LLMs on constrained hardware. Ordered so each builds on the last; the first four carry most of the weight.

---

### Prefill vs decode
**Prefill** processes your entire input prompt at once — parallel, compute-heavy. **Decode** generates output one token at a time — sequential, memory-bandwidth-heavy.

They stress completely different parts of a GPU. On hardware without tensor cores, prefill is dramatically slower while decode stays usable. Practical effect: long prompts feel slow to *start*, then generate at normal speed.

Almost every design decision in this repo follows from prefill being the bottleneck.

---

### Bandwidth-bound vs compute-bound
A workload is **bandwidth-bound** when the limit is moving data between memory and cores, and **compute-bound** when the limit is arithmetic throughput.

Token generation is bandwidth-bound: every token requires reading the active weights. This is why a model's *active* parameter count predicts decode speed better than its total size, and why older cards with decent memory bandwidth remain useful long after their compute looks obsolete.

---

### Dense vs MoE (Mixture of Experts)
A **dense** model uses all its parameters for every token. An **MoE** model contains many "expert" sub-networks and a router that activates only a few per token.

So a 35B-parameter MoE with 3B active per token reads roughly 3B parameters' worth of memory per token — decoding at small-model speed while retaining large-model knowledge. On bandwidth-bound hardware this is the single most important model property.

---

### Active parameters
In a name like `35B-A3B`: **35B** is total parameters (VRAM footprint, quality ceiling), **A3B** is ~3B active per token (speed).

**Total predicts memory. Active predicts speed.** A high total-to-active ratio is what you want on bandwidth-limited hardware.

---

### Tensor cores
Dedicated matrix-multiplication units, introduced with Volta/Turing (compute capability ≥ 7.0). They make FP16 matrix math dramatically faster.

Pascal and older lack them. The consequence is specifically bad prefill (compute-heavy), and — increasingly — exclusion from inference engines whose kernels assume tensor cores exist.

---

### Compute capability (SM version)
NVIDIA's feature-level identifier for a GPU. Pascal is **6.1**, Turing 7.5, Ampere 8.6, and so on.

It determines what will run. CUDA 13 dropped offline compilation below 7.5; PyTorch 2.8 dropped SM 6.1. This single number decides your entire software stack — check it before anything else.

---

### Quantization
Storing model weights at reduced precision — 4-bit, 5-bit, 8-bit instead of 16-bit — to fit more model in less memory and read it faster. Quality degrades gradually as precision drops.

`Q4_K_M` reads as: 4-bit, K-quant family, Medium variant. Lower bits = smaller and faster, with more accuracy loss. Q4 is the usual sweet spot; step to Q5/Q6 where correctness matters most, such as code.

---

### K-quants vs I-quants
Two quantization families. **K-quants** (`Q4_K_M`, `Q5_K_M`, `Q6_K`) use block-wise scaling that dequantizes cheaply. **I-quants** (`IQ2`, `IQ3`, `IQ4_XS`) achieve smaller files via codebook lookups, at higher compute cost per weight.

On older GPUs that compute cost dominates — I-quants can be dramatically slower despite being smaller. **On pre-Turing hardware, use K-quants.**

---

### KV cache
As a model processes tokens, it stores per-token Key and Value tensors so they needn't be recomputed for every subsequent token. That store is the KV cache.

It grows linearly with context length and is pre-allocated in VRAM at startup. Quantizing it (`q8_0`) roughly halves the memory for negligible quality loss. On models with grouped-query attention, the cache is small enough that **context length is limited by prefill time, not memory**.

---

### Context window: advertised vs effective
The **advertised** context is the maximum the architecture supports. The **effective** context is how much the model can actually use well — consistently much lower, on any hardware.

Combined with prefill cost, this is why a model claiming 256K is best run at 32K: you gain little quality above that, and pay heavily in time-to-first-token.

---

### RAG (Retrieval-Augmented Generation)
Instead of putting an entire document library into the prompt, embed it into a vector store, retrieve only the passages relevant to the current question, and include just those.

On prefill-limited hardware this isn't merely tidier — it's what makes multi-document work feasible at all. One document: paste it. Many documents: retrieve.

---

### Embeddings and vector search
An **embedding model** converts text into a vector positioned so that semantically similar text lands nearby. A **vector database** finds the nearest vectors to a query vector.

Together they give search by meaning rather than keyword — the retrieval half of RAG. Embedding models are small (~1 GB) and can share a GPU with other work.

---

### Reasoning models
Models that generate an internal chain of thought before their final answer. APIs typically expose this as a separate field (`reasoning_content`) preceding the actual `content`.

Two practical consequences: they need generous token budgets (a small `max_tokens` gets spent entirely on thinking, returning an empty answer), and they cost far more tokens per task — in one multi-step agent run, 88% of all tokens went to reasoning rather than output.

---

### Multi-GPU: layer split vs tensor split
**Layer split** places different layers on different GPUs, executing them in sequence. **Tensor split** divides each layer across GPUs, requiring synchronization at every step.

Without a fast interconnect (NVLink), tensor split's synchronization cost over PCIe usually outweighs its parallelism. Layer split is the safe default: multiple GPUs give you **capacity** — bigger models, more concurrent slots — rather than proportional speed.

---

### Bind address as a security boundary
Which address a service listens on determines who can reach it:
- `127.0.0.1` — this machine only
- a specific interface or bridge gateway — only what routes to it
- `0.0.0.0` — everything that can reach the host

On shared or untrusted networks, **bind scope is the primary control**. Note that Docker's published ports install their own iptables rules that bypass host firewalls — a published port is reachable regardless of what your firewall config says.

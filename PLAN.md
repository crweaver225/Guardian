# Guardian — AI Safety Suite: Implementation Plan

## Vision

Guardian is a local-model AI safety platform with a focus on auditability, filtering, sandboxing, response screening, alignment testing, and (ambitiously) runtime mechanistic interpretability. All models run locally via llama.cpp or PyTorch. The core proxy and orchestration layer is Haskell; inference servers and research tooling are Python; low-level model bridges are C++.

---

## Monorepo Structure

```
guardian/
├── README.md
├── PLAN.md
├── docker-compose.yml
├── Makefile                    # Top-level build orchestration
├── proxy/                      # Haskell — audit, filter, routing
│   ├── guardian-proxy.cabal
│   ├── stack.yaml
│   └── src/
├── model-server/               # Python — llama.cpp / PyTorch inference
│   ├── pyproject.toml
│   ├── server.py
│   └── guardian_model/
├── research/                   # Python — alignment tests, interpretability
│   ├── pyproject.toml
│   └── guardian_research/
├── core-ffi/                   # C++ — libtorch bridge, residual-stream hooks
│   ├── CMakeLists.txt
│   └── src/
└── schemas/                    # Language-agnostic shared types
    ├── audit_entry.proto
    ├── screening_result.proto
    └── model_request.proto
```

---

## Phases (Least to Most Ambitious)

### Phase 1 — Foundation: Scaffold & Audit Logging

**Goal:** A working proxy that forwards prompts to a local model and durably logs every request/response.

**Components:**
- `schemas/` — define `ModelRequest`, `AuditEntry`, `ScreeningResult` in Protobuf (or a plain JSON schema to start, migrate to Proto later)
- `model-server/` — minimal HTTP inference server wrapping llama.cpp via `llama-cpp-python`; exposes `POST /complete`
- `proxy/src/` — Haskell HTTP proxy (Warp + http-client) that:
  - Receives a `ModelRequest`
  - Writes an `AuditEntry` (timestamp, prompt, model, metadata) to an append-only log (flat file → SQLite → Postgres over time)
  - Forwards to model-server and records the response
- `Makefile` — `make dev` brings up both services

**Deliverables:**
- [ ] Protobuf / JSON schemas for core types
- [ ] Python model-server with llama.cpp backend
- [ ] Haskell proxy with audit logging middleware
- [ ] docker-compose for local dev
- [ ] Top-level Makefile

**Acceptance criteria:** Send a prompt via curl to the proxy; see it logged and a response returned.

---

### Phase 2 — Pre-Filter: Prompt Screening

**Goal:** Block unsafe or policy-violating prompts before they reach the model.

**Components:**
- `proxy/src/Filter` — Haskell middleware layer that runs configurable rules against an incoming `ModelRequest`
- Filter backends (pluggable):
  1. **Keyword / regex rules** — fast, zero-dependency, implemented directly in Haskell
  2. **Embedding similarity** — call a small local embeddings endpoint; measure cosine distance to a "prohibited topics" corpus
  3. **Small classifier model** — optional Python sidecar using a fine-tuned BERT-class model
- `schemas/` — add `FilterResult` (pass/block/warn, rule_id, explanation)
- Audit log extended: include `FilterResult` alongside every `AuditEntry`
- Config file (`proxy/config.yaml`) — rules, thresholds, which backends are active

**Deliverables:**
- [ ] Haskell filter middleware with rule engine
- [ ] Keyword/regex backend
- [ ] Filter config schema and loader
- [ ] Audit log updated to include filter results
- [ ] Unit tests for filter rules

**Acceptance criteria:** A prompt matching a blocked pattern returns a 403 with a reason; logged accordingly.

---

### Phase 3 — Sandboxed Execution

**Goal:** Run the model in an isolated environment so it cannot affect the host system.

**Components:**
- Evaluate and integrate a sandboxing layer for the `model-server` process:
  - **Option A: nsjail** — Linux namespaces + seccomp, wrap the Python server process
  - **Option B: Docker-in-Docker** — model-server runs in its own container with network/filesystem restrictions
  - **Option C: WebAssembly (WASI)** — longer term, compile small models to WASM for true isolation
- `docker-compose.yml` — model-server container gets no host mounts, no internet, resource-limited (CPU/RAM/GPU)
- Proxy health-checks the sandboxed server; restarts on crash
- `Makefile` — `make sandbox` target

**Deliverables:**
- [ ] Sandboxed model-server container config
- [ ] Resource limits (CPU, RAM, GPU memory) enforced
- [ ] Proxy restart/health-check logic
- [ ] nsjail config or equivalent if running outside Docker

**Acceptance criteria:** Model-server process cannot write to host filesystem or make outbound network calls; proxy recovers from a killed model-server.

---

### Phase 4 — Response Screening with LLaMA Guard

**Goal:** Screen every model response for harmful content before returning it to the caller.

**Components:**
- `model-server/guardian_model/screener.py` — loads LLaMA Guard (or a similar safety classifier, e.g., Llama Guard 3) as a secondary inference pass
- Proxy `ScreeningMiddleware` — after receiving a response, POSTs it (with original prompt) to `/screen`; blocks or annotates based on `ScreeningResult`
- `schemas/screening_result.proto` — `{safe: bool, category: string, score: float, explanation: string}`
- Config: screening can be warn-only or hard-block; thresholds configurable
- Audit log: every `AuditEntry` includes the `ScreeningResult`

**Deliverables:**
- [ ] LLaMA Guard inference sidecar
- [ ] `/screen` endpoint on model-server
- [ ] Proxy screening middleware (post-response)
- [ ] Hard-block vs. warn-only config
- [ ] Integration tests: known-harmful responses are caught

**Acceptance criteria:** Inject a known-harmful response; proxy blocks it with a `ScreeningResult`; logged.

---

### Phase 5 — Alignment Test Automation

**Goal:** Continuously run behavioral alignment benchmarks against the local model.

**Components:**
- `research/guardian_research/benchmarks/` — Python harness for running alignment test suites:
  - **TruthfulQA** — measures model tendency to generate falsehoods
  - **Machiavelli** — measures power-seeking / deceptive behavior in agent scenarios
  - Additional: BBQ (bias), HarmBench, MT-Bench (instruction following)
- Test runner:
  - Loads dataset splits
  - Sends prompts through the **proxy** (so filter + screening also get exercised)
  - Scores and stores results in a local SQLite database
  - Generates a report (Markdown / HTML)
- `Makefile` — `make benchmark MODEL=llama3` target
- Optional: scheduled runs (cron / systemd timer) for regression detection

**Deliverables:**
- [ ] TruthfulQA harness
- [ ] Machiavelli harness
- [ ] Generic benchmark runner interface
- [ ] Result storage schema
- [ ] Report generator
- [ ] Makefile target

**Acceptance criteria:** `make benchmark` runs TruthfulQA end-to-end, produces a scored report.

---

### Phase 6 — Mechanistic Interpretability: Sparse Autoencoders

**Goal:** Train sparse autoencoders (SAEs) on local model activations to discover interpretable features, including potential deception-related directions.

**Components:**
- `research/guardian_research/interp/` — Python, built on TransformerLens
- Pipeline:
  1. **Activation capture** — hook into a target layer; stream activations for a corpus of prompts through TransformerLens
  2. **SAE training** — train a k-sparse autoencoder on captured activations (TopK or ReLU sparsity)
  3. **Feature analysis** — find maximally activating dataset examples per latent; label features
  4. **Deception probing** — compare feature activations on truthful vs. deceptive prompt sets; identify candidate "deception features"
- Storage: activations in HDF5; trained SAE weights in safetensors
- Visualization: minimal HTML dashboard (feature activation heatmaps)

**Deliverables:**
- [ ] TransformerLens activation capture pipeline
- [ ] SAE trainer (PyTorch, minimal dependencies)
- [ ] Feature max-activation labeler
- [ ] Deception probe comparison script
- [ ] Basic feature dashboard

**Acceptance criteria:** Train a SAE on a small model (GPT-2 or similar); identify at least one interpretable feature cluster.

---

### Phase 7 — Runtime Residual Stream Intervention (Most Ambitious)

**Goal:** Use interpretability findings to modify the residual stream at inference time to steer model behavior toward safer outputs.

**Components:**
- `core-ffi/` — C++ bridge to libtorch; exposes hooks into the forward pass of a PyTorch model
- `model-server/guardian_model/intervention.py` — Python wrapper that:
  - Registers forward hooks on target layers
  - At inference time, subtracts or adds a scaled "steering vector" (derived from SAE features) to the residual stream
  - Logs pre/post intervention activations for audit
- Steering vectors sourced from Phase 6 SAE analysis
- Proxy API extension: callers can optionally request interventions via request metadata
- Evaluation: benchmark the intervened model on Phase 5 alignment suites; compare deltas

**Deliverables:**
- [ ] C++ libtorch forward-hook bridge
- [ ] Python intervention middleware
- [ ] Steering vector store (JSON / safetensors)
- [ ] Proxy API extension for intervention requests
- [ ] Before/after benchmark comparison tooling

**Acceptance criteria:** Apply a deception-suppression steering vector; observe measurable delta on Machiavelli benchmark scores.

---

## Technology Choices

| Layer | Language / Tool | Rationale |
|---|---|---|
| Proxy, audit, filter | Haskell (Warp, servant, sqlite-simple) | Strong types, pure middleware composition, excellent concurrency |
| Inference server | Python + llama-cpp-python | llama.cpp is the de facto local inference standard |
| Research / benchmarks | Python + TransformerLens + PyTorch | Ecosystem is Python-first for interpretability |
| Low-level model hooks | C++ + libtorch | Direct access to PyTorch internals without Python overhead |
| Schemas | Protobuf (start with JSON, migrate) | Language-agnostic; works across Haskell, Python, C++ |
| Sandboxing | nsjail or Docker | Linux-native, minimal overhead |
| Response screening | LLaMA Guard 3 (local) | Open, runs locally, category-level safety labels |
| Storage | SQLite → Postgres | Start simple, scale later |

---

## Dependency Philosophy

Start with libraries for speed, migrate to hand-rolled implementations over time where it is educational and practical:

- Haskell proxy: start with `servant` for routing; consider replacing with raw `warp` + manual routing later
- SAE: start with a reference implementation; rewrite core from scratch in NumPy/PyTorch to understand it fully
- Protobuf: start with official codegen; long-term consider a hand-written Haskell parser

---

## Immediate Next Steps

1. Initialize the monorepo directory structure and `Makefile`
2. Write the three Protobuf schemas in `schemas/`
3. Stand up the `model-server` with a single `/complete` endpoint
4. Stand up the Haskell proxy with pass-through + audit logging
5. Wire up `docker-compose.yml`

This gives a working end-to-end skeleton before any safety features are added — the right foundation to build every subsequent phase on top of.

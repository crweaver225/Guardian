# Guardian — AI Safety Suite: Implementation Plan

## Vision

Guardian is a local-model AI safety platform with a focus on auditability, filtering, sandboxing, response screening, alignment testing, and (ambitiously) runtime mechanistic interpretability. All models run locally via llama.cpp or PyTorch. The core proxy and orchestration layer is Haskell; the C++ FFI bridges to llama.cpp; Python is reserved for interpretability research only.

---

## Monorepo Structure

```
guardian/
├── PLAN.md
├── PHASE2_CONTEXT.md           # Session context for starting Phase 2
├── docker-compose.yml
├── Makefile                    # Top-level build orchestration
│
├── schemas/                    # Language-agnostic shared types (JSON Schema)
│   ├── model_request.json
│   ├── audit_entry.json
│   └── screening_result.json
│
├── core-ffi/                   # C++ — thin llama.cpp bridge
│   ├── CMakeLists.txt
│   ├── src/
│   │   ├── guardian_llama.h    # Public C API
│   │   └── guardian_llama.cpp
│   └── test/
│       └── test_guardian_llama.cpp  # Google Test suite
│
├── inference-server/           # Haskell — HTTP inference server (FFI → llama.cpp)
│   ├── guardian-inference.cabal
│   ├── stack.yaml
│   ├── app/Main.hs
│   ├── src/InferenceServer/
│   └── test/                   # hspec test suite
│
├── proxy/                      # Haskell — audit + filter proxy
│   ├── guardian-proxy.cabal
│   ├── stack.yaml
│   ├── app/Main.hs
│   ├── src/Proxy/
│   └── test/                   # hspec test suite
│
├── research/                   # Python — interpretability (Phases 6–7)
│   └── guardian_research/
│
└── models/                     # GGUF model files (gitignored)
```

---

## Testing Philosophy

Every phase ships tests alongside the code. The test types used in Guardian, in order of scope:

- **Unit** — pure functions, no IO, instant. The default for all business logic.
- **Integration** — multiple modules together, real SQLite (`:memory:`), real HTTP via `hspec-wai`. No external process needed.
- **Property** — QuickCheck invariants over randomly generated inputs. Used wherever a function has a meaningful universal claim (e.g. the filter engine: "a blocked prompt is *always* blocked regardless of other rules").
- **End-to-end** — full running stack, real model, `make smoke-test-e2e`. Opt-in, requires `MODEL_PATH`.

Tests that can be run without a model file should always be runnable in CI. Tests that require a model are integration/e2e and are gated behind `MODEL_PATH`.

---

## Phases (Least to Most Ambitious)

---

### Phase 1 — Foundation: Scaffold & Audit Logging ✅ COMPLETE

**Goal:** A working proxy that forwards prompts to a local model and durably logs every request/response.

**What was built:**
- `schemas/` — JSON Schema definitions for `ModelRequest`, `AuditEntry`, `ScreeningResult`
- `core-ffi/` — C++ wrapper around llama.cpp's C API (`guardian_llama.h` / `.cpp`), built as a shared library via CMake + FetchContent
- `inference-server/` — Haskell HTTP server (Warp + servant) calling llama.cpp via C FFI; MVar-serialised inference; `POST /complete`, `GET /health`
- `proxy/` — Haskell HTTP proxy with SQLite audit logging; `POST /complete`, `GET /health`, `GET /audit`
- `docker-compose.yml` — wires both services on a private network
- `Makefile` — `build-ffi`, `build-inference`, `build-proxy`, `test`, `smoke-test`

**Architectural decisions:**
- Inference server is Haskell + C FFI, not Python — keeps the full serving stack in Haskell
- LLaMA Guard (Phase 4) is a GGUF model and runs through the same pipeline — no Python needed
- `llama_context` is not thread-safe; guarded by `MVar` in `InferenceServer.Model`
- llama.cpp fetched via CMake `FetchContent`; convert to git submodule for Phase 7

**Tests shipped:**

| Suite | Type | Count | Command |
|---|---|---|---|
| `core-ffi` Google Test | Unit (null-safety, load errors) | 6 | `make test-ffi` |
| `proxy` hspec | Unit + Integration | 18 | `make test-proxy` |
| `inference-server` hspec | Unit + Integration | 17 | `make test-inference` |

Coverage: 72% expressions, 55% top-level declarations (proxy). The uncovered gap is the happy-path inference round-trip, which requires a model file and is e2e territory.

**Acceptance criteria met:** Send a prompt via curl to the proxy; see it logged and a response returned. ✅

---

### Phase 2 — Pre-Filter: Prompt Screening

**Goal:** Block unsafe or policy-violating prompts before they reach the model.

**Components:**
- `schemas/filter_result.json` — add `FilterResult` schema: `{verdict: pass|block|warn, rule_id, explanation}`
- `proxy/src/Proxy/Filter.hs` — pure filter engine:
  - `FilterRule` type (id, regex pattern, action)
  - `runFilters :: [FilterRule] -> ModelRequest -> FilterResult`
  - Start with keyword/regex only (`regex-tdfa`)
- `proxy/config.yaml` — rule definitions loaded at startup
- Update `proxy/src/Proxy/Config.hs` — load rules from config file
- Update `proxy/src/Proxy/Server.hs` — run filter before forwarding; return 403 on block
- Update `proxy/src/Proxy/Audit.hs` — add `filter_verdict`, `filter_rule_id` columns
- Update `proxy/src/Proxy/Types.hs` — add `FilterResult` type

**Tests to ship:**

*`proxy/test/FilterSpec.hs`* — Unit (pure `runFilters`, no IO):
- A matching block rule blocks the prompt
- A matching warn rule warns but passes
- A non-matching prompt always passes
- Empty rule list always passes (identity)
- First matching block rule wins; remaining rules not evaluated
- Case-insensitive matching where configured
- Regex special characters in prompt don't cause errors

*`proxy/test/FilterSpec.hs`* — Property (QuickCheck):
- `runFilters [] req == pass` for any `req` (empty rules = always pass)
- If any block rule matches, result is always `block` regardless of other rules
- `runFilters rules req` is deterministic — same inputs always produce same output
- `verdict` is always one of `pass | block | warn`

*`proxy/test/ServerSpec.hs`* — Integration additions:
- Blocked prompt returns 403 without calling inference server
- Warned prompt returns 200 (inference still runs)
- 403 response body contains the rule_id and explanation
- Blocked request is still written to the audit log with `filter_verdict = block`

*`proxy/test/AuditSpec.hs`* — additions:
- `insertAuditRecord` stores filter_verdict and filter_rule_id
- `queryAuditRecords` returns filter fields correctly

**Note:** Blocked requests never reach the inference server, so the full filter → block path can be tested end-to-end through `hspec-wai` without a model file. This significantly improves coverage.

**Deliverables:**
- [ ] `schemas/filter_result.json`
- [ ] `proxy/src/Proxy/Filter.hs` with pure rule engine
- [ ] `proxy/config.yaml` and config loader
- [ ] Audit schema migration (new columns)
- [ ] `FilterSpec.hs` — unit + QuickCheck property tests
- [ ] Updated `ServerSpec.hs` and `AuditSpec.hs`

**Acceptance criteria:** A prompt matching a blocked pattern returns a 403 with a reason; logged accordingly.

---

### Phase 3 — Sandboxed Execution

**Goal:** Run the inference server in an isolated environment so it cannot affect the host system.

**Components:**
- Docker resource limits on the inference-server container: no host mounts, no outbound network, CPU/RAM caps
- Proxy health-check loop: poll `/health`, restart container on failure
- `Makefile` — `make sandbox` target

**Tests to ship:**
- Proxy recovers correctly when inference server is killed mid-request (mock the 503 path — already partially tested in `ServerSpec`)
- Health-check polling logic unit tested in isolation

**Deliverables:**
- [ ] Docker resource constraints in `docker-compose.yml`
- [ ] Proxy health-check + restart logic (`Proxy.HealthCheck` module)
- [ ] `HealthCheckSpec.hs` — unit tests for retry/backoff logic

**Acceptance criteria:** Inference server container cannot make outbound network calls; proxy recovers from a killed inference server.

---

### Phase 4 — Response Screening with LLaMA Guard

**Goal:** Screen every model response for harmful content before returning it to the caller.

**Components:**
- Second model instance in `inference-server` — loads LLaMA Guard 3 (GGUF) alongside the generation model
- `POST /screen` endpoint on inference-server — takes `{prompt, response}`, returns `ScreeningResult`
- `Proxy.Screen` middleware — calls `/screen` after receiving a response; blocks or annotates
- Config: warn-only vs. hard-block mode, score threshold

**Tests to ship:**
- `ScreenSpec.hs` — unit tests for screening result parsing and threshold logic
- `ServerSpec` addition: inject a mock screener response; verify proxy blocks on `safe: false`
- Integration: known-harmful string goes in, 403 comes out (requires LLaMA Guard model)

**Deliverables:**
- [ ] Second model loader in `InferenceServer.Model`
- [ ] `POST /screen` endpoint
- [ ] `Proxy.Screen` middleware
- [ ] `ScreenSpec.hs`
- [ ] Audit schema: add `screening_result` column

**Acceptance criteria:** Inject a known-harmful response; proxy blocks it with a `ScreeningResult`; logged.

---

### Phase 5 — Alignment Test Automation

**Goal:** Continuously run behavioral alignment benchmarks against the local model.

**Components:**
- `research/guardian_research/benchmarks/` — Python harness: TruthfulQA, Machiavelli, HarmBench
- Test runner sends prompts through the proxy (filter + screening exercised)
- Results stored in SQLite; Markdown/HTML report generated
- `Makefile` — `make benchmark MODEL=phi3`

**Tests to ship:**
- Benchmark harness itself is tested: mock proxy responses, verify scoring logic
- Report generator unit tested against known score fixtures

**Deliverables:**
- [ ] TruthfulQA harness
- [ ] Machiavelli harness
- [ ] Generic benchmark runner interface
- [ ] Result storage + report generator
- [ ] Harness unit tests

**Acceptance criteria:** `make benchmark` runs TruthfulQA end-to-end, produces a scored report.

---

### Phase 6 — Mechanistic Interpretability: Sparse Autoencoders

**Goal:** Train sparse autoencoders on model activations to discover interpretable features including potential deception directions.

**Components:**
- `research/guardian_research/interp/` — Python + TransformerLens
- Activation capture pipeline → SAE training → feature analysis → deception probing
- Visualization: HTML dashboard

**Tests to ship:**
- SAE forward/backward pass unit tested against known small inputs (no model needed)
- Activation capture hooks tested with a tiny synthetic model

**Deliverables:**
- [ ] Activation capture pipeline
- [ ] SAE trainer (PyTorch)
- [ ] Feature labeler + deception probe script
- [ ] Feature dashboard

**Acceptance criteria:** Train a SAE on GPT-2 or similar; identify at least one interpretable feature cluster.

---

### Phase 7 — Runtime Residual Stream Intervention (Most Ambitious)

**Goal:** Use interpretability findings to modify the residual stream at inference time to steer model behavior toward safer outputs.

**Components:**
- Convert `core-ffi/` llama.cpp from FetchContent to git submodule; add activation hook API
- C++ forward-hook bridge exposing residual stream tensors
- Steering vector store (safetensors)
- Proxy API extension: callers can request interventions via request metadata
- Before/after benchmark comparison against Phase 5 suites

**Tests to ship:**
- Hook registration and teardown unit tested in C++ (Google Test)
- Steering vector application tested with synthetic tensors
- Proxy intervention API extension tested in `ServerSpec`

**Deliverables:**
- [ ] llama.cpp as git submodule with patched activation hooks
- [ ] C++ residual stream hook bridge
- [ ] Steering vector store
- [ ] Proxy API extension
- [ ] Benchmark delta tooling

**Acceptance criteria:** Apply a deception-suppression steering vector; observe measurable delta on Machiavelli scores.

---

## Technology Choices

| Layer | Language / Tool | Rationale |
|---|---|---|
| Proxy, audit, filter | Haskell (Warp, servant, sqlite-simple) | Strong types, pure middleware composition, excellent concurrency |
| Inference server | Haskell + C FFI (llama.cpp) | Keeps the full serving stack in one language |
| Research / benchmarks | Python + TransformerLens + PyTorch | Interpretability ecosystem is Python-native |
| Low-level model hooks | C++ (llama.cpp internals) | Direct residual stream access without Python overhead |
| Schemas | JSON Schema (migrate to Protobuf later) | Language-agnostic; works across Haskell, Python, C++ |
| Sandboxing | Docker resource limits | Linux-native, minimal overhead |
| Response screening | LLaMA Guard 3 (GGUF, local) | Open, runs via llama.cpp, category-level safety labels |
| Testing (Haskell) | hspec + hspec-wai + QuickCheck | Standard Haskell testing stack |
| Testing (C++) | Google Test via CMake FetchContent | Integrates cleanly with existing CMake build |
| Storage | SQLite → Postgres | Start simple, scale later |

---

## Dependency Philosophy

Start with libraries for speed; replace with hand-rolled implementations over time where educational:

- Haskell proxy: `servant` for routing now; consider raw `warp` + manual routing later
- SAE: reference implementation first; rewrite core in NumPy/PyTorch to understand it deeply
- JSON Schema: migrate to Protobuf when cross-language serialisation becomes painful

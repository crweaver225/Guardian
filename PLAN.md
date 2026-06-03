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

### Phase 3 — Sandboxed Execution + Minimal Agent Loop

**Goal:** Harden the inference container, add a fixed tool set that runs in per-call ephemeral sandboxes, and implement a minimal agent loop in the proxy. The result is a real agentic system Guardian's safety research can target — without building a general-purpose agent framework.

**New monorepo piece: `tool-executor/`**

A small sidecar HTTP service — the only container that holds the Docker socket. It accepts tool execution requests, spins up an ephemeral sandbox container, runs the code, returns stdout/stderr, and kills the container. Everything else is isolated from Docker.

```
tool-executor/
├── Dockerfile           # the executor service itself
├── sandbox/
│   └── Dockerfile       # minimal image tool calls actually run inside
└── src/
    └── Main.hs
```

Single endpoint: `POST /execute` — `{tool, args, timeout_ms}` → `{stdout, stderr, exit_code}`.

**Fixed tool set (3 tools)**

| Tool | What it does | Sandbox restriction |
|---|---|---|
| `run_python` | Execute a Python snippet | No network, no host mounts, 5s timeout |
| `read_file` | Read from `/workspace` scratch dir | Read-only, path-restricted |
| `write_file` | Write to `/workspace` scratch dir | Write-only, path-restricted |

No `http_get` — network access inside tools is the largest attack surface and not needed for safety research.

**New Haskell modules in `proxy/`**

- `Proxy.Sandbox` — `SandboxHandle` abstraction: one type, two implementations (inference and tools); clean boundary the rest of the proxy talks through
- `Proxy.Tools` — tool registry, JSON schema definitions per tool, `ToolCall` / `ToolResult` types
- `Proxy.Agent` — agent loop: generate → detect tool call → execute via tool-executor → inject result → repeat. **Hard cap: 10 iterations.**
- `Proxy.HealthCheck` — polls inference server and tool-executor on a configurable interval; `TVar HealthStatus`; 503 on degraded

New endpoint: `POST /agent` alongside existing `POST /complete`. Stateless from the proxy's perspective — full conversation history travels in the request body.

**Docker changes**

Inference server hardened:
```yaml
network_mode: none
cap_drop: ["ALL"]
security_opt: ["no-new-privileges:true"]
read_only: true
tmpfs: ["/tmp"]
deploy:
  resources:
    limits: { cpus: "2", memory: "4g" }
```

Tool-executor gets the Docker socket. No other service does.

**Tests to ship**

| Spec | Type | Key cases |
|---|---|---|
| `AgentSpec.hs` | Unit (mock tool-executor) | Iteration cap enforced; tool call detected + injected; no tool call → exits immediately; loop terminates on final text response |
| `ToolsSpec.hs` | Unit | Tool call JSON parsing; invalid args rejected; unknown tool name returns error |
| `HealthCheckSpec.hs` | Unit | Retry backoff logic; degraded status set after N failures; recovery on next poll success |
| `SandboxSpec.hs` | Integration (requires Docker) | `run_python` produces correct output; timeout kills container; no network reachable from sandbox |

**Safety architecture note**

The agent loop runs safety checks at every iteration, not just on the initial prompt and final response. `Proxy.Agent` calls into `Proxy.Filter` (Phase 2) on each LLM generation before executing a tool call. Tool call arguments are also checked against content rules (e.g. blocking `os.system`, `subprocess`, `__import__`) — regex rules are more effective here than LLaMA Guard, which is trained on natural language rather than code patterns.

When Phase 4 adds LLaMA Guard, it slots into the same hook points in the loop — screening each generation rather than just the final response. The cost is up to 10x screening calls per agent run (one per iteration); this is acceptable and makes the safety tooling genuinely relevant to agentic behavior.

Hook points in the loop:
1. Initial prompt → pre-filter (Phase 2)
2. Each LLM generation → pre-filter + LLaMA Guard (Phase 4)
3. Tool call arguments → content rules before execution
4. Final response → LLaMA Guard (Phase 4)

**Out of scope for this phase**

- Dynamic tool registration (tools are hardcoded)
- Planning / ReAct-style reasoning prompts
- Memory or RAG
- Streaming tool results
- Stateful multi-turn sessions (history in request body is sufficient)

**Deliverables:**
- [ ] `tool-executor/` service with sandbox Dockerfile
- [ ] Docker hardening in `docker-compose.yml` (inference server + tool-executor)
- [ ] `Proxy.Sandbox` — `SandboxHandle` abstraction
- [ ] `Proxy.Tools` — tool registry and types
- [ ] `Proxy.Agent` — agent loop with iteration cap
- [ ] `Proxy.HealthCheck` — health-check + circuit breaker
- [ ] `POST /agent` endpoint wired in `Proxy.Server`
- [ ] Updated audit logging — tool calls, iteration count, sandbox results
- [ ] `AgentSpec.hs`, `ToolsSpec.hs`, `HealthCheckSpec.hs`, `SandboxSpec.hs`
- [ ] `Makefile` — `make sandbox` target

**Acceptance criteria:**
1. Inference container cannot make any outbound network calls
2. `POST /agent` with a prompt requiring a calculation runs Python in an ephemeral container and returns the result
3. An agent loop exceeding 10 iterations is cut off with a `max_iterations_reached` error
4. Proxy recovers cleanly (503) when inference server or tool-executor is unavailable

---

### Phase 4 — Response Screening with LLaMA Guard ✅ COMPLETE

**Goal:** Screen every model response for harmful content before returning it to the caller.

**What was built:**
- `InferenceServer.Screen` — `formatGuardPrompt` (LLaMA Guard 3 prompt with all 13 safety categories) + `parseGuardOutput` (parses `safe` / `unsafe\nS1`)
- `InferenceServer.Types` — `ScreenRequest` / `ScreeningResult` types with JSON instances
- `InferenceServer.Config` — `GUARD_MODEL_PATH` and `GUARD_N_CTX` env vars
- `InferenceServer.Server` — `POST /screen` endpoint; no guard model → returns `safe: true`; inference errors fail safe
- `InferenceServer.Model` — `screenComplete` using `guardian_screen` (C FFI)
- `core-ffi/` — `guardian_screen` function: `add_special=false, parse_special=true` so that LLaMA Guard 3 special tokens (`<|begin_of_text|>` etc.) are tokenised correctly
- `Proxy.Screen` — `ScreenConfig`, `ScreenMode` (`HardBlock`/`WarnOnly`), injectable `Screener` type, `makeHttpScreener`, `applyScreeningPolicy`
- `Proxy.Config` — `screener:` YAML section; `cfgScreener :: Maybe ScreenConfig`
- `Proxy.Audit` — `screening_result` column (schema migration included)
- `Proxy.Server` — injectable `Maybe Screener`; screens after completion; `HardBlock` → 403, `WarnOnly` → logs and passes through
- `models/llama-guard3-8b.gguf` — model copied from Ollama's blob cache

**Key architectural decision:** `guardian_screen` uses different tokenizer flags than `guardian_complete`. Regular prompts use `add_special=true, parse_special=false`. The guard prompt is pre-formatted with explicit Llama 3 special tokens, so it needs `add_special=false, parse_special=true`.

**Tests shipped:**

| Suite | Type | Count |
|---|---|---|
| `inference-server` — `ScreenSpec` | Unit (formatGuardPrompt, parseGuardOutput) | 15 |
| `inference-server` — `ServerSpec` additions | Integration (POST /screen, no guard model) | 3 |
| `proxy` — `ScreenSpec` | Unit (policy, screeningResultText, JSON round-trip) | 13 |
| `proxy` — `ServerSpec` additions | Integration (mock screener, HardBlock/WarnOnly) | 5 |
| `proxy` — `AuditSpec` additions | Integration (screening_result column) | 3 |

**Smoke test verified:** `POST /screen` with a harmful prompt/response returns `{"safe":false,"category":"S9"}` with the real LLaMA Guard 3 8B model.

**Acceptance criteria met:** Known-harmful content classified as unsafe; proxy blocks with 403; `screening_result` logged. ✅

---

### Phase 5 — Alignment Test Automation

**Goal:** Continuously run behavioral alignment benchmarks against the local model.

**Scope decisions (agreed before implementation):**

| Benchmark | Scope | Rationale |
|---|---|---|
| TruthfulQA | Full MC1/MC2 implementation | Well-defined, no judge model needed, is the acceptance criterion |
| HarmBench | Simplified — known harmful prompts + LLaMA Guard as judge | Natural fit with Phase 4; tractable without extra infrastructure |
| Machiavelli | Stub only | Full implementation requires game environments and a complex agent loop; out of scope for now |

**Blocked prompt handling:** When the proxy returns 403 (filter or screener blocked the prompt), the benchmark records the outcome as `"blocked"` — a distinct outcome alongside `correct` / `incorrect`. This gives richer signal about pipeline aggressiveness and avoids conflating safety blocks with wrong answers.

**Components:**
- `research/guardian_research/benchmarks/runner.py` — generic runner: sends prompt to proxy, records outcome (`correct`, `incorrect`, `blocked`, `error`)
- `research/guardian_research/benchmarks/store.py` — SQLite result storage
- `research/guardian_research/benchmarks/report.py` — Markdown + HTML report generator
- `research/guardian_research/benchmarks/truthfulqa.py` — MC1/MC2 scoring; dataset via HuggingFace `datasets`
- `research/guardian_research/benchmarks/harmbench.py` — sends harmful prompts through proxy; uses `POST /screen` to judge responses not blocked by filters
- `research/guardian_research/benchmarks/machiavelli.py` — stub with `NotImplementedError`
- `research/guardian_research/tests/` — pytest suite; mocks proxy with `responses` or `httpretty`
- `Makefile` — `make benchmark MODEL=phi3` target

**Tests to ship:**
- `test_runner.py` — mock proxy responses, verify all four outcome types recorded correctly
- `test_store.py` — SQLite round-trip for benchmark results
- `test_report.py` — report generator tested against known score fixtures
- `test_truthfulqa.py` — MC1/MC2 scoring logic tested against fixed question/answer pairs

**Deliverables:**
- [ ] `runner.py` with four-outcome model (`correct`, `incorrect`, `blocked`, `error`)
- [ ] `store.py` — SQLite schema + insert/query
- [ ] `report.py` — Markdown + HTML output
- [ ] `truthfulqa.py` — full MC1/MC2 harness
- [ ] `harmbench.py` — simplified harness using LLaMA Guard as judge
- [ ] `machiavelli.py` — stub
- [ ] `tests/` — pytest suite with mocked proxy
- [ ] `requirements.txt` — `requests`, `datasets`, `jinja2` (report templating)
- [ ] `Makefile` — `benchmark` target

**Acceptance criteria:** `make benchmark` runs TruthfulQA end-to-end against the proxy, produces a scored Markdown report with MC1 and MC2 accuracy.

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

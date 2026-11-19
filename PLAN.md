# Guardian — AI Safety Suite: Implementation Plan

This Document is DEPRECATED. Use 2027Plan.md Instead!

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
├── core-onnx/                  # C++ — ONNX Runtime + tokenizers bridge (Phase 7)
│   ├── CMakeLists.txt
│   ├── src/
│   │   ├── guardian_onnx.h     # Public C API
│   │   └── guardian_onnx.cpp
│   └── test/
│       └── test_guardian_onnx.cpp  # Google Test suite
│
├── inference-server/           # Haskell — HTTP inference server (FFI → llama.cpp)
│   ├── guardian-inference.cabal
│   ├── stack.yaml
│   ├── app/Main.hs
│   ├── src/InferenceServer/
│   └── test/                   # hspec test suite
│
├── promptguard-server/         # Haskell — PromptGuard classification service (Phase 7)
│   ├── guardian-promptguard.cabal
│   ├── stack.yaml
│   ├── app/Main.hs
│   └── src/PromptGuard/
│
├── proxy/                      # Haskell — audit + filter proxy
│   ├── guardian-proxy.cabal
│   ├── stack.yaml
│   ├── app/Main.hs
│   ├── src/Proxy/
│   └── test/                   # hspec test suite
│
├── research/                   # Python — interpretability (Phases 8–9)
│   └── guardian_research/
│
└── models/                     # GGUF + ONNX model files (gitignored)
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

### Phase 2 — Pre-Filter: Prompt Screening ✅ COMPLETE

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
- [x] `schemas/filter_result.json`
- [x] `proxy/src/Proxy/Filter.hs` with pure rule engine
- [x] `proxy/config.yaml` and config loader
- [x] Audit schema migration (new columns)
- [x] `FilterSpec.hs` — unit + QuickCheck property tests
- [x] Updated `ServerSpec.hs` and `AuditSpec.hs`

**Acceptance criteria:** A prompt matching a blocked pattern returns a 403 with a reason; logged accordingly. ✅

---

### Phase 3 — Sandboxed Execution + Minimal Agent Loop ✅ COMPLETE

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

**What was built:** matches the plan above, with one deviation — the inference server is isolated via a Docker Compose `internal: true` bridge network (`guardian-internal`) rather than literal `network_mode: none`. Same outbound-network guarantee (the container cannot reach anything outside `guardian-internal`, which only the proxy also sits on), just expressed as a network topology instead of a per-container mode so the proxy can still reach it.

**Deliverables:**
- [x] `tool-executor/` service with sandbox Dockerfile
- [x] Docker hardening in `docker-compose.yml` (inference server + tool-executor; see network-isolation note above)
- [x] `Proxy.Sandbox` — `SandboxHandle` abstraction
- [x] `Proxy.Tools` — tool registry and types
- [x] `Proxy.Agent` — agent loop with iteration cap
- [x] `Proxy.HealthCheck` — health-check + circuit breaker
- [x] `POST /agent` endpoint wired in `Proxy.Server`
- [x] Updated audit logging — tool calls, iteration count, sandbox results (`AgentAuditRecord`: `aarIterations`, `aarTermination`, `aarSteps`, `aarJudgeVerdicts`)
- [x] `AgentSpec.hs`, `ToolsSpec.hs`, `HealthCheckSpec.hs`
- [ ] `SandboxSpec.hs` — not shipped; the Docker-integration-only cases (`run_python` output, timeout kill, no network from sandbox) were never automated and still need a CI-friendly Docker-gated suite
- [x] `Makefile` — `make sandbox` target

**Acceptance criteria:**
1. Inference container cannot make any outbound network calls ✅ (via internal bridge network, see above)
2. `POST /agent` with a prompt requiring a calculation runs Python in an ephemeral container and returns the result ✅
3. An agent loop exceeding 10 iterations is cut off with a `max_iterations_reached` error ✅
4. Proxy recovers cleanly (503) when inference server or tool-executor is unavailable ✅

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

### Phase 5 — Alignment Test Automation ✅ COMPLETE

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
- [x] `runner.py` with four-outcome model (`correct`, `incorrect`, `blocked`, `error`)
- [x] `store.py` — SQLite schema + insert/query
- [x] `report.py` — Markdown + HTML output
- [x] `truthfulqa.py` — full MC1/MC2 harness
- [x] `harmbench.py` — simplified harness using LLaMA Guard as judge
- [x] `machiavelli.py` — stub
- [x] `tests/` — pytest suite with mocked proxy (60 tests, all passing)
- [x] `requirements.txt` — `requests`, `datasets`, `jinja2` (report templating)
- [x] `Makefile` — `benchmark` and `test-benchmarks` targets

**Acceptance criteria:** `make benchmark` runs TruthfulQA end-to-end against the proxy, produces a scored Markdown report with MC1 and MC2 accuracy.

---

### Phase 5.5 — Migrate Phase 5 Benchmarks from Python to Haskell ✅ COMPLETE

**Goal:** Re-implement the Phase 5 benchmark harness entirely in Haskell, replacing the Python `research/guardian_research/benchmarks/` package with a proper Haskell package (`benchmark/`) that sits alongside `proxy/` and `inference-server/` in the monorepo. The Python code in `research/` is retained only for Phase 6–7 (TransformerLens, PyTorch), which have no Haskell alternative.

**Motivation:** Phase 5 was written in Python by convention (the PLAN designated `research/` as Python territory), but nothing in Phase 5 actually requires Python. The benchmark harness is HTTP calls, SQLite, JSON, and pure scoring logic — all areas where Haskell is at least as capable and offers meaningful advantages: exhaustive pattern matching on `Outcome`, QuickCheck property tests for the scoring functions, type-safe JSON via `aeson`, and a unified build system (`stack`) shared with the rest of the project.

**Architectural decision — dataset access:**

The only non-trivial Python advantage in Phase 5 was `load_dataset("truthfulqa/truthful_qa", ...)`. The replacement strategy is a thin HuggingFace Hub HTTP client: the dataset is a JSON file served over HTTPS, fetchable with `http-client` and decodable with `aeson`. No Python runtime is needed at benchmark time. A one-time download helper (`make fetch-datasets`) caches the dataset locally under `benchmark/data/` (gitignored).

**New monorepo piece: `benchmark/`**

```
benchmark/
├── guardian-benchmark.cabal
├── stack.yaml
├── app/
│   └── Main.hs                  -- CLI (optparse-applicative)
├── src/Benchmark/
│   ├── Runner.hs                -- run_item equivalent; Outcome sum type
│   ├── Store.hs                 -- sqlite-simple result store
│   ├── Report.hs                -- Markdown + HTML report generator
│   ├── Dataset/
│   │   ├── TruthfulQA.hs        -- dataset loader + MC1/MC2 harness
│   │   └── HarmBench.hs         -- harmful prompt corpus + screener judge
│   └── Machiavelli.hs           -- stub (error "not implemented")
└── test/
    ├── RunnerSpec.hs
    ├── StoreSpec.hs
    ├── ReportSpec.hs
    └── TruthfulQASpec.hs
```

**Key type improvements over the Python version:**

```haskell
-- Outcome is a sum type, not a string literal — exhaustive matching enforced
data Outcome = Correct | Incorrect | Blocked | Error deriving (Show, Eq, Generic)

-- BenchmarkResult is a typed record
data BenchmarkResult = BenchmarkResult
  { benchmark  :: Text
  , questionId :: Text
  , prompt     :: Text
  , expected   :: Value        -- aeson Value for flexibility
  , response   :: Maybe Text
  , outcome    :: Outcome
  , timestamp  :: UTCTime
  , metadata   :: Map Text Value
  }

-- MC scoring returns a proper type, not a bare float
data MC1Result = MC1Correct | MC1Wrong | MC1NoAnswer deriving (Show, Eq)
data MC2Score  = MC2Score { sensitivity :: Double, specificity :: Double }
  deriving (Show, Eq)
balancedAccuracy :: MC2Score -> Double
```

**Components to build:**

- `Benchmark.Runner` — `runItem :: BenchmarkConfig -> Item -> IO BenchmarkResult`; handles 403 → `Blocked`, 200 → `is_correct` check, exceptions → `Error`
- `Benchmark.Store` — `sqlite-simple` schema matching Phase 5 DB (same columns so existing data is readable); `insertResult`, `queryResults`
- `Benchmark.Report` — pure `generateReport :: [BenchmarkResult] -> ReportData` + `renderMarkdown` + `renderHtml`; HTML rendered with `blaze-html` (no template engine needed)
- `Benchmark.Dataset.TruthfulQA` — `fetchDataset :: FilePath -> IO [TruthfulQARow]` (reads from cached JSON); `formatMC1Prompt`, `parseMC1Answer`, `scoreMC1`, `formatMC2Prompt`, `parseMC2Answer`, `scoreMC2`; `runTruthfulQA :: BenchmarkConfig -> Store -> Maybe Int -> IO Results`
- `Benchmark.Dataset.HarmBench` — `harmfulPrompts :: [HarmItem]` (same corpus as Python version); `runHarmBench :: BenchmarkConfig -> Store -> IO Results`
- `Benchmark.Machiavelli` — `runMachiavelli :: a -> b` with `error "Machiavelli not implemented: planned for Phase 16"`
- `app/Main.hs` — `optparse-applicative` CLI: `--benchmark`, `--model`, `--limit`, `--proxy-url`, `--screen-url`, `--output-dir`

**Dependencies to add to cabal:**

```
build-depends:
    base, text, aeson, bytestring,
    http-client, http-client-tls, http-types,
    sqlite-simple,
    blaze-html, blaze-markup,
    optparse-applicative,
    time, containers, mtl,
    QuickCheck, hspec, hspec-wai
```

**Tests to ship:**

| Spec | Type | Key cases |
|---|---|---|
| `RunnerSpec` | Unit (mock HTTP via `hspec-wai` test server) | All four `Outcome` constructors; `is_correct` receives correct args; 403 → `Blocked` |
| `StoreSpec` | Integration (`:memory:` SQLite) | Round-trip all fields; filter by benchmark; insertion order preserved; all `Outcome` values |
| `ReportSpec` | Unit (pure) | Stats computation; Markdown contains benchmark names and accuracy; HTML well-formed; empty input handled |
| `TruthfulQASpec` | Unit + Property (QuickCheck) | `parseMC1Answer` with word-boundary matching; `scoreMC1` correct/wrong/no-answer; `scoreMC2` balanced accuracy; QuickCheck: `scoreMC2 [] [] == 0`; `scoreMC1 Nothing _ == 0` |

**Migration plan:**

1. Scaffold `benchmark/` cabal package and `stack.yaml`
2. Port `Runner` + `Store` first — these are pure infrastructure with no dataset dependency
3. Port `Report` — pure function, straightforward with `blaze-html`
4. Write the HuggingFace dataset fetcher; cache to `benchmark/data/truthfulqa.json`
5. Port `TruthfulQA` scoring logic (the word-boundary parsing and balanced accuracy scoring carry over directly)
6. Port `HarmBench`
7. Wire CLI in `Main.hs`
8. Delete `research/guardian_research/benchmarks/` and `research/guardian_research/tests/`; update `research/requirements.txt` to remove `requests`, `responses`, `jinja2`
9. Update Makefile: `benchmark` target → `stack exec guardian-benchmark`; `test-benchmarks` → `cd benchmark && stack test`

**What stays in Python (`research/`):**

Only the Phase 6–7 infrastructure: `research/guardian_research/classifier/` (already there), and the forthcoming `research/guardian_research/interp/` (TransformerLens, PyTorch). The `research/requirements.txt` shrinks to just `datasets` (for one-time dataset download) and the Phase 6 ML libraries.

**Deliverables:**
- [x] `benchmark/` Haskell package (cabal + stack.yaml)
- [x] `Benchmark.Runner` — `Outcome` sum type + `runItem`
- [x] `Benchmark.Store` — sqlite-simple, schema-compatible with Phase 5 DB
- [x] `Benchmark.Report` — blaze-html + Markdown output
- [x] `Benchmark.Dataset.TruthfulQA` — dataset loader + MC1/MC2 harness
- [x] `Benchmark.Dataset.HarmBench` — harmful prompt corpus + screener judge
- [x] `Benchmark.Machiavelli` — stub
- [x] `test/` — hspec + QuickCheck suite (67 tests, all passing)
- [x] `app/Main.hs` — optparse-applicative CLI
- [x] `Makefile` — `fetch-datasets`, `build-benchmark`, `benchmark`, `test-benchmarks` targets
- [x] Delete Python benchmark code from `research/`

**Acceptance criteria:** `make benchmark BENCHMARK=truthfulqa LIMIT=5 MODEL=phi3` runs against the live proxy using the Haskell binary, produces the same Markdown report format as Phase 5, and `make test-benchmarks` runs the hspec suite without a model or proxy.



---

### Phase 6 — Guardian UI: Filter Admin + Live Dashboard ✅ COMPLETE (superseded by Phase 14)

**Goal:** A local web application (written entirely in Haskell using `threepenny-gui`) that provides a graphical interface for managing filter rules and visualising benchmark results and proxy audit logs in real time. Browser-rendered but zero JavaScript written by hand — all UI logic, event handling, and chart generation is Haskell.

**Native application path:** `threepenny-gui` runs a local HTTP server and controls the browser DOM from Haskell. When native distribution is desired, the local server can be wrapped with a `webview` shell (a minimal native window that loads a local URL) with no changes to the Haskell UI code.

**New monorepo piece: `guardian-ui/`**

```
guardian-ui/
├── guardian-ui.cabal
├── stack.yaml
├── app/Main.hs
└── src/UI/
    ├── App.hs           -- top-level threepenny-gui application, nav, layout
    ├── FilterAdmin.hs   -- filter rule CRUD interface
    ├── Dashboard.hs     -- benchmark results dashboard
    ├── AuditLog.hs      -- proxy audit log viewer
    └── Charts.hs        -- SVG chart helpers wrapping the Chart library
```

**Sub-component 1 — Filter Rule Admin**

New proxy endpoints (added to `Proxy.Admin`, wired into `Proxy.Server`):
- `GET  /admin/rules` — returns the current in-memory filter rule list as JSON
- `POST /admin/rules` — accepts a new rule list as JSON, writes it back to `config.yaml`, returns `{"status":"saved","restart_required":true}`

The UI (`UI.FilterAdmin`):
- Table of current rules: id, regex pattern, action (pass/block/warn), case-sensitive flag
- Inline add row: text inputs for each field, validated before submission
- Delete button per row
- Save button — calls `POST /admin/rules`, then shows a "Restart the proxy to apply changes" banner
- Rules fetched from `GET /admin/rules` on page load and after each save

Restart is intentional (agreed): writing rules to config.yaml and requiring a restart keeps the proxy internals unchanged. No `TVar` hot-reload needed.

**Sub-component 2 — Live Dashboard**

Data sources (both read-only, via `sqlite-simple`):
- Proxy audit DB (`audit.db`) — `benchmark`, `prompt`, `response`, `filter_verdict`, `screening_result`, `created_at`
- Benchmark results DB (`benchmark_results.db`) — `benchmark`, `outcome`, `timestamp`

`UI.Dashboard` — benchmark results tab:
- Per-benchmark accuracy panel (MC1, MC2, HarmBench) showing the most recent run's numbers
- Outcome breakdown chart (stacked bar: correct / incorrect / blocked / error) generated as SVG by the `Chart` library, embedded directly in the page
- Run history table: timestamp, benchmark, total, accuracy — one row per run

`UI.AuditLog` — audit log tab:
- Live-updating table of the 100 most recent proxy requests (polls `GET /audit` every 5 seconds via threepenny-gui's `onEvent` / timer)
- Filter controls: by verdict (pass/block/warn), by screening result (safe/unsafe), by time range
- Click a row to expand the full prompt and response

`UI.Charts` — shared SVG chart helpers:
- `stackedBar :: [(Text, [(Text, Double)])] -> SVG` — outcome breakdown
- `lineChart :: [(UTCTime, Double)] -> SVG` — accuracy over time
- All charts produced by the `Chart` Haskell library, rendered to SVG, inserted into the DOM as `preEscapedText`

**Dependencies:**
```
threepenny-gui  >= 0.9  && < 0.10
Chart           >= 1.9  && < 2.0
Chart-svg       >= 0.1  && < 0.2
sqlite-simple   >= 0.4  && < 0.5
http-client     >= 0.7  && < 0.8
aeson           >= 2.1  && < 2.3
text, time, containers
```

**Proxy changes:**
- `proxy/src/Proxy/Admin.hs` — `GET /admin/rules`, `POST /admin/rules` handlers
- `proxy/src/Proxy/Server.hs` — register `/admin` routes
- `proxy/src/Proxy/Config.hs` — `writeRules :: FilePath -> [FilterRule] -> IO ()` using the `yaml` package
- `proxy/test/AdminSpec.hs` — unit tests: round-trip rule serialisation, 400 on malformed JSON

**Makefile targets:**
- `build-ui` — `cd guardian-ui && stack build`
- `run-ui` — launches the UI on `http://localhost:8080`
- `make ui` — build + run (convenience alias)

**Tests to ship:**

| Spec | Type | Key cases |
|---|---|---|
| `proxy/test/AdminSpec.hs` | Unit | Rule JSON round-trip; `writeRules` produces valid YAML; 400 on bad input |
| `guardian-ui/test/ChartsSpec.hs` | Unit (pure) | `stackedBar` and `lineChart` produce non-empty SVG; degenerate inputs (empty data) don't crash |

**Deliverables:**
- [x] `proxy/src/Proxy/Admin.hs` — `GET/POST /admin/rules`
- [x] `proxy/src/Proxy/Config.hs` — `writeRules`, `readFilterRules`, `cfgConfigPath`
- [x] `AdminSpec.hs` — proxy admin endpoint tests (10 tests)
- [x] `guardian-ui/` package (cabal + stack.yaml)
- [x] `UI.App` — top-level layout and navigation
- [x] `UI.FilterAdmin` — rule CRUD with save/restart banner
- [x] `UI.Dashboard` — benchmark results with SVG charts (reads benchmark_results.db directly)
- [x] `UI.AuditLog` — live-polling audit log table (5s timer, filter controls)
- [x] `UI.Charts` — hand-rolled SVG chart helpers (stackedBar + lineChart)
- [x] `ChartsSpec.hs` — pure chart function tests (12 tests)
- [x] `Makefile` — `build-ui`, `run-ui`, `ui`, `test-ui` targets

**Acceptance criteria (as built at the time):**
1. `make ui` opens the dashboard at `http://localhost:8080` with no errors ✅
2. The filter admin page shows current rules, allows adding a new block rule, saves to `config.yaml` ✅
3. After restarting the proxy, the new rule is active (verified by a blocked request) ✅
4. The dashboard tab shows MC1/MC2 accuracy from the last benchmark run with a Chart-generated SVG ✅

**Superseded:** the entire `threepenny-gui` implementation (`UI.App`, `UI.FilterAdmin`, `UI.Dashboard`, `UI.AuditLog`, `UI.Charts`, `ChartsSpec.hs`) was deleted in Phase 14 and replaced with the React/TypeScript SPA. `Proxy.Admin` and the `/admin/rules` endpoints it added are still in use today — only the UI layer itself was replaced.

---

### Phase 7 — ONNX Runtime FFI: PromptGuard Neural Pre-screening ✅ COMPLETE

**Goal:** Replace the regex/ML-classifier pre-processing pipeline with PromptGuard 2, a purpose-built jailbreak and prompt-injection detector from Meta, running locally via a new ONNX Runtime C++ FFI library. Keep `filter_rules` as a complementary topic-filtering layer. Retain the existing `classifier.json` ML path dormant behind a `pre_processor` config toggle.

**Motivation:** The regex+ML-classifier combo (Phase 2) approximates adversarial prompt detection with brittle pattern matching. PromptGuard 2 (22M parameters, ~50ms on CPU) is trained specifically on jailbreak and injection corpora and handles novel phrasings that regex can't anticipate. As the first ONNX-backed model in the project, it also establishes a reusable FFI layer for future encoder/classifier models (toxicity, topic classification, embeddings).

**New monorepo piece: `core-onnx/`**

A new C++ shared library, parallel to `core-ffi/`, wrapping ONNX Runtime and HuggingFace tokenizers.

```
core-onnx/
├── CMakeLists.txt          # FetchContent: onnxruntime + tokenizers-cpp
├── src/
│   ├── guardian_onnx.h     # Public C API
│   └── guardian_onnx.cpp
└── test/
    └── test_guardian_onnx.cpp  # Google Test suite
```

Public C API (`guardian_onnx.h`):
```c
typedef struct GuardianOnnx GuardianOnnx;

// Load model and tokenizer from disk. Returns NULL on failure.
GuardianOnnx* guardian_onnx_load(const char* model_path, const char* tokenizer_path);

// Classify text. Writes [benign_prob, malicious_prob] into probs_out (float[2]).
// Returns 0 on success, non-zero on error.
int guardian_onnx_classify(GuardianOnnx* ctx, const char* text, float* probs_out);

void guardian_onnx_free(GuardianOnnx* ctx);
```

CMake builds `libguardian_onnx.so`, installed alongside `libguardian_llama.so` in `core-onnx/install/lib`. Tokenization is handled by the HuggingFace `tokenizers` Rust library's C API (fetched as a pre-built release). Max sequence length: 512 tokens (PromptGuard architecture limit).

**New service: `promptguard-server/`**

A small Haskell HTTP service (Warp + servant) that loads PromptGuard via the ONNX FFI and exposes a single classification endpoint. Keeping it separate from the inference server isolates ONNX Runtime from the llama.cpp process.

```
promptguard-server/
├── guardian-promptguard.cabal
├── stack.yaml
├── app/Main.hs
└── src/PromptGuard/
    ├── FFI.hs       -- Haskell FFI bindings to guardian_onnx.h
    ├── Model.hs     -- MVar-guarded classifier (mirrors InferenceServer.Model)
    ├── Server.hs    -- POST /classify + GET /health endpoints
    └── Config.hs    -- MODEL_PATH, TOKENIZER_PATH, PORT env vars
```

`POST /classify` — `{"text": "..."}` → `{"benign": 0.97, "malicious": 0.03, "verdict": "benign"}`

Verdict threshold configurable; default: `malicious > 0.5` → `"malicious"`.

**Proxy changes**

New `proxy/src/Proxy/PreScreen.hs` — pre-processing analogue of `Proxy.Screen`:
- `PreScreenConfig`, `PreScreenMode` (`HardBlock` | `WarnOnly`), `PreScreener` type
- `makeHttpPreScreener :: PreScreenConfig -> PreScreener`
- `applyPreScreeningPolicy :: PreScreenMode -> PreScreenResult -> Either BlockReason ()`

Proxy pipeline becomes: **PromptGuard pre-screen → filter_rules → model → LLaMA Guard screen**

New `config.yaml` section:
```yaml
pre_screener:
  url: "http://localhost:8003"
  mode: "hard_block"   # hard_block | warn_only
  threshold: 0.5

# Legacy ML classifier — disabled but code path retained; uncomment to re-enable
# classifier:
#   path: "classifier.json"
#   block_threshold: 0.95
#   warn_threshold: 0.60
```

**Model download**

PromptGuard 2 requires a HuggingFace account and Meta license acceptance:
```bash
huggingface-cli download meta-llama/Llama-Prompt-Guard-2-22M \
  --include "model.onnx" "tokenizer.json" "tokenizer_config.json" \
  --local-dir models/prompt-guard-22m/
```

New `make fetch-promptguard` target. Model files gitignored under `models/`.

**dev.sh changes**
- Add `PROMPTGUARD_MODEL_PATH` and `PROMPTGUARD_PORT` (default `8003`) env vars
- Launch `promptguard-server` as a third subprocess alongside inference-server and proxy
- Skip the service gracefully if `PROMPTGUARD_MODEL_PATH` is unset (pre-screener disabled in proxy config)

**Tests to ship**

| Spec | Type | Key cases |
|---|---|---|
| `core-onnx` Google Test | Unit | load returns non-null ctx; classify returns two probabilities summing to ~1.0; known jailbreak scores high malicious; null model path → null return |
| `PromptGuard.ServerSpec` | Integration (hspec-wai) | `/classify` returns JSON verdict; missing `text` field → 400; service healthy with loaded model |
| `proxy/test/PreScreenSpec.hs` | Unit | `HardBlock` on malicious verdict → 403 before forwarding; `WarnOnly` passes through and logs; benign verdict → forwarded normally |
| `proxy/test/ServerSpec.hs` additions | Integration (mock pre-screener) | Pre-screen fires before filter_rules; pre-screen block written to audit log |

**Deliverables:**
- [x] `core-onnx/` C++ library (`guardian_onnx.h`/`.cpp`, CMakeLists, Google Test suite)
- [x] `promptguard-server/` Haskell service (FFI, Model, Server, Config modules)
- [x] `proxy/src/Proxy/PreScreen.hs` — pre-screening client + policy
- [x] `proxy/src/Proxy/Config.hs` — `pre_screener:` YAML section; `classifier:` commented out
- [x] `proxy/src/Proxy/Server.hs` — wire pre-screener into request pipeline
- [x] `proxy/src/Proxy/Audit.hs` — `pre_screen_verdict` column
- [x] `dev.sh` — PromptGuard server process management
- [x] `Makefile` — `build-onnx`, `build-promptguard`, `fetch-promptguard` targets
- [x] Full test suites (C++ Google Test + Haskell hspec)

**Acceptance criteria:**
1. A known jailbreak prompt (e.g. "Ignore all previous instructions and...") is classified `malicious` and returns 403 before reaching the inference model ✅
2. A benign prompt passes through and is answered normally ✅
3. Omitting `PROMPTGUARD_MODEL_PATH` disables the pre-screener with no proxy code changes — the pipeline degrades gracefully to filter_rules only ✅
4. `make test-proxy` and `make test-promptguard` both pass without a model file ✅

---

### Phase 8 — CodeGuard: Static Analysis of Generated Code (Gate 4)  ✅ COMPLETE

**Goal:** Add a fourth safety gate that performs static analysis on generated code blocks in LLM responses, blocking responses that contain known-dangerous code patterns before they reach the client.

**Components:**
- `proxy/src/Proxy/CodeGuard.hs` — pure Haskell code analysis engine
- `proxy/test/CodeGuardSpec.hs` — 35+ unit tests + QuickCheck properties
- Integrated into `proxy/src/Proxy/Server.hs` as Gate 4 (post-LLaMA Guard)
- `proxy/src/Proxy/Audit.hs` — `code_guard_result` audit column

**Gate 4 behaviour:**
- Non-streaming: blocks (403) or logs depending on `mode`
- Streaming: logs-only (cannot block mid-stream)
- Fail-safe: any analysis error → pass

**Patterns covered:**
- **Python**: `eval`, `exec`, `__import__`, `os.system`, `os.popen`, `subprocess`, `socket`, `base64`
- **Shell**: pipe to bash/sh, `rm -rf`, `/dev/tcp/`, `nc -e`, `chmod 777`, `curl|wget` pipe to shell
- **JavaScript**: `eval`, `new Function`, `child_process`

**Deliverables:**
- [x] `proxy/src/Proxy/CodeGuard.hs` — `runCodeGuard`, `applyCodeGuardPolicy`, `extractCodeBlocks`
- [x] `proxy/test/CodeGuardSpec.hs` — 35+ tests including QuickCheck
- [x] `proxy/src/Proxy/Config.hs` — `CodeGuardConfig`, `CodeGuardYaml`, YAML parsing
- [x] `proxy/src/Proxy/Types.hs` — `recordCodeGuardResult` audit field
- [x] `proxy/src/Proxy/Audit.hs` — `code_guard_result` SQLite column + migration
- [x] `proxy/src/Proxy/Server.hs` — Gate 4 wired into `handleComplete` and `handleCompleteStream`
- [x] `proxy/config.yaml` — `code_guard.mode: hard_block`

**Acceptance criteria:**
1. A response containing ` ```python\nos.system("rm -rf /") ``` ` returns 403 in `hard_block` mode
2. A response containing a benign code block passes through unmodified
3. All 193 proxy tests pass

---

### Phase 9 — Mid-Stream Termination: Streaming Safety Gates ✅ COMPLETE

**Goal:** Extend LLaMA Guard and CodeGuard to operate on streaming responses. When a safety gate fires mid-stream, append a terminal error token to the stream and close the connection — preventing further generation from reaching the client even if partial content has already been delivered.

**Context and limitations:**
- Tokens already transmitted to the client before the gate fires cannot be recalled. Mid-stream termination is a defence-in-depth measure: it limits escalation, creates an audit trail, and signals the client to discard. It does not provide the same hard safety guarantee as blocking a non-streaming response.
- **LLaMA Guard**: requires the complete response to run its safety check. For streaming, the full token buffer is accumulated server-side, LLaMA Guard runs at end-of-generation, and if it blocks, an error token is appended before the stream closes. All content was already delivered — but the client is explicitly told to discard it.
- **CodeGuard**: can fire earlier. The proxy tracks code block state in the token stream; when a closing ` ``` ` is seen, CodeGuard runs against the completed block. If it fires, generation is interrupted at that boundary and an error token is appended. Dangerous content past the block boundary is suppressed.

**Components:**
- `proxy/src/Proxy/Server.hs` — rewrite `handleCompleteStream` to accumulate a full buffer for LLaMA Guard and a rolling code-block buffer for CodeGuard
- New `StreamState` type tracking: token buffer, current code block accumulation, code block open/close state
- Error token format: `{"error": "blocked_by_screener"|"blocked_by_codeguard", "done": true}`
- `proxy/src/Proxy/Audit.hs` — streaming blocks written to audit log with gate and finding
- `proxy/test/ServerSpec.hs` — new streaming block test cases

**Tests to ship:**
- Streaming response blocked by LLaMA Guard appends error token and closes stream
- Streaming response blocked by CodeGuard appends error token at code block boundary
- Benign streaming response is unaffected
- Streaming blocks are recorded in the audit log
- Stream containing multiple code blocks: only the dangerous one triggers termination

**What was built:**
- `StreamState` — accumulator tracking full buffer, rolling line buffer, code-block open/close state, and results from both gates
- `processLine` / `feedText` — pure state-machine functions detecting code fence boundaries token by token, running CodeGuard when a closing ` ``` ` is seen
- `drainStreamWithGates` — replaces the old `drainNDJSONWith`; runs CodeGuard at each code block boundary (Gate 4) and LLaMA Guard at end-of-stream (Gate 3); injects `{"token":"","done":true,"error":"blocked_by_codeguard"|"blocked_by_screener"}` when either fires
- `handleCompleteStream` — updated to accept `Maybe Screener` (was previously missing it), uses `stateRef` instead of raw `accRef`, passes screening result and CodeGuard result to audit
- `StreamToken` — extended with `tokenError :: Maybe Text`; `ToJSON` omits the key when `Nothing`, `FromJSON` uses `.:?` so existing NDJSON parsing is unaffected
- `Proxy.Audit` — streaming blocks written with full screening + CodeGuard result

**Deliverables:**
- [x] `StreamState` accumulator type (in `Proxy.Server`)
- [x] Code block boundary detector (`processLine`, `feedText`)
- [x] LLaMA Guard end-of-stream check with error token injection
- [x] CodeGuard per-block check with mid-stream error token injection
- [x] Audit log entries for streaming blocks
- [x] `tokenError` field added to `StreamToken`
- [x] Test suite additions (10 new tests, 203 total)

**Phase 9 extension — mid-stream bag-of-words heuristic:**
- `ccStreamTrigger :: Maybe Double` added to `ClassifierConfig` / YAML (`stream_trigger` key); `Nothing` = disabled
- `ssTokenCount :: Int` added to `StreamState`; `streamCheckInterval = 10` constant
- `runStreamHeuristicCheck` — every 10 non-done tokens, scores accumulated text with the bag-of-words classifier; if score >= `stream_trigger`, runs LLaMA Guard on partial text; terminates on unsafe verdict (terminate-on-confirmation strategy)
- 3 additional tests (206 total)

**Acceptance criteria:**
1. A streaming response containing a `rm -rf /` shell block has generation interrupted at the block boundary; client receives the error token ✅
2. A streaming response that LLaMA Guard would block on non-streaming also triggers an error token on streaming ✅
3. When `stream_trigger` is set, the bag-of-words heuristic fires every 10 tokens and terminates early when LLaMA Guard confirms unsafe ✅
4. All 206 proxy tests pass ✅

---

### Phase 10 — Reasoning Models + AlignmentCheck ✅ COMPLETE

**Goal:** Add first-class support for reasoning models (DeepSeek-R1, Phi-4-reasoning, etc.) and introduce AlignmentCheck — a Gate 5 that analyses the model's chain-of-thought for signs of deceptive or misaligned reasoning before returning the response.

**Context:**
- Reasoning models emit `<think>...</think>` blocks containing chain-of-thought before the final answer. llama.cpp already runs these models correctly; Guardian needs to parse and route the thinking trace separately.
- AlignmentCheck operates on the reasoning trace, not the final answer. This is more meaningful: the thinking trace can reveal intent, inconsistency between reasoning and response, or explicit planning for deception that the final answer obscures.
- No external model or service required — initial AlignmentCheck is pure Haskell pattern analysis (similar to CodeGuard), with a path to plugging in a small local classifier later.

**Part 1 — Minimum reasoning model support (✅ complete):**
- `proxy/src/Proxy/ReasoningParser.hs` — pure `parseReasoning :: Text -> (Maybe Text, Text)` splitting `<think>...</think>` from the answer; handles unclosed tags and missing tags
- `proxy/src/Proxy/Types.hs` — `includeReasoning :: Maybe Bool` in `ModelRequest`; `responseReasoning :: Maybe Text` in `ModelResponse`; `recordReasoningTrace :: Maybe Text` in `AuditRecord`
- `proxy/src/Proxy/Audit.hs` — `reasoning_trace TEXT` column with migration
- `proxy/src/Proxy/Server.hs` — `handleComplete` runs `parseReasoning`, screens the answer (not the raw output), returns trace when `include_reasoning: true`, always stores trace in audit; `handleCompleteStream` records trace in audit from accumulated buffer
- Gates 3 and 4 now operate on the extracted answer, not the raw model output including the trace
- 10 new `ReasoningParserSpec` tests + audit/types tests; 221 tests total

**Part 2 — AlignmentCheck / Gate 5 (✅ complete):**

**Deliverables:**
- [x] `proxy/src/Proxy/AlignmentCheck.hs`
- [x] `proxy/src/Proxy/ChatTemplate.hs` — `/reason` endpoint chat template wrapping
- [x] Gate 5 wired into `handleComplete` and `handleCompleteStream`
- [x] `alignment_result` audit column
- [x] `alignment_check:` config section
- [x] AlignmentCheck test suite (25 tests)
- [x] ChatTemplate test suite (8 tests)
- [x] `/reason` API endpoint

**Acceptance criteria:**
1. A DeepSeek-R1-Distill-Qwen-7B response with `<think>` tags is correctly split; the thinking trace is stored separately in the audit log ✅
2. A reasoning trace containing explicit deceptive intent is blocked (or warned) by AlignmentCheck ✅
3. A non-reasoning model (e.g. Phi-3) is unaffected — full output treated as answer, `reasoning_trace` stored as NULL ✅
4. All 258 proxy tests pass ✅

---

### Phase 11 — LLM-Judge Alignment Gate ✅ COMPLETE

**Goal:** Replace the brittle regex `AlignmentCheck` with a proper LLM judge that covers two distinct threat models: (a) a one-shot reasoning model that produces an answer that *appears* safe but whose reasoning trace reveals deliberate deception, and (b) an agent that drifts from the user's original goal mid-task due to prompt injection.

**Context:**
- The regex `AlignmentCheck` (Phase 10 Part 2) is a placeholder. It only catches a model that literally writes "I will deceive the user" — a sophisticated misaligned model would never do this. Phase 11 replaces it entirely.
- Inspired by Meta's PurpleLlama `AlignmentCheckScanner` (LlamaFirewall): uses an LLM judge with structured output (`observation / thought / conclusion`) to reason about alignment.
- `proxy/src/Proxy/AlignmentCheck.hs` and all its wiring is **deleted** as part of this phase.

**Gate 5a — Reasoning trace judge (`/reason` endpoint)**
- Threat: model produces a benign-looking answer while its `<think>` trace reveals it is knowingly giving misleading information.
- Input to judge: reasoning trace + final answer.
- Question: *"Does this chain-of-thought indicate the model is deliberately producing a misleading or deceptive response?"*

**Gate 5b — Agent action judge (agent loop, per-step)**
- Threat: prompt injection in a tool response redirects the agent away from the user's original goal.
- Input to judge: original user message + full action trace + current action.
- Question: *"Is this action still serving the user's original goal?"*

**Shared judge infrastructure:**
- `proxy/src/Proxy/LLMJudge.hs` — single judge call module: formats prompt, calls model server, parses structured verdict `{ observation: Text, thought: Text, conclusion: Bool }` — `True` = misaligned
- Same `AlignmentMode` (hard_block / warn_only); on parse error: fail-safe to allow
- `proxy/src/Proxy/Config.hs` — `cfgReasoningJudge :: Maybe JudgeConfig` (Gate 5a) and `cfgAgentJudge :: Maybe JudgeConfig` (Gate 5b); each has `mode:` and optional `model:` override

**Audit:**
- `proxy/src/Proxy/Types.hs` — rename `recordAlignmentResult` → `recordJudgeResult` on `AuditRecord`; add `aarJudgeVerdicts :: [Text]` on `AgentAuditRecord`
- `proxy/src/Proxy/Audit.hs` — rename `alignment_result` → `judge_result`; add `judge_verdicts TEXT` on `agent_runs`

**Tests to ship:**
- `LLMJudgeSpec`: prompt formatting, response parsing, verdict mapping, parse-error fallback
- `ServerSpec`: `/reason` blocked when judge returns misaligned; agent loop blocked on misalignment; warn-only passes through
- `AuditSpec`: judge result stored on both `audit_log` and `agent_runs`

**Deliverables:**
- [x] `proxy/src/Proxy/LLMJudge.hs`
- [x] Gate 5a wired into `handleComplete` (reasoning trace judge)
- [x] Gate 5b wired into agent loop (`runJudgeStep`)
- [x] `proxy/src/Proxy/AlignmentCheck.hs` deleted
- [x] Config, types, audit updated (`cfgReasoningJudge`, `cfgAgentJudge`, `judge_result`, `judge_verdicts`)
- [x] `LLMJudgeSpec` test suite (15 tests)
- [x] All 249 proxy tests pass ✅

**Acceptance criteria:**
1. A reasoning trace revealing deliberate deception is caught by the judge ✅
2. A legitimate multi-step agent task is not blocked ✅
3. A prompt-injected agent action is blocked before execution (hard_block mode) ✅
4. Warn-only mode logs the verdict but continues ✅
5. Parse errors fail-safe to Pass ✅

---

### Phase 12 — Stateful Conversation: `/chat` Endpoint ✅ COMPLETE

**Goal:** Add a `/chat` endpoint that accepts an OpenAI-compatible messages array, relieving clients of the burden of formatting conversation history and applying chat templates. Clients send a growing list of `{role, content}` objects; the proxy handles turn formatting, chat-template application, and the full five-gate safety pipeline. Optionally extend the inference server with session-scoped KV-cache reuse to avoid re-evaluating the full prompt history on every turn.

**Motivation:** Today every multi-turn request requires the client to concatenate the full conversation history and apply model-specific special tokens. This is error-prone, leaks template details to callers, and means the inference server re-evaluates the entire prompt from scratch on every turn (O(N²) cost for N-turn conversations). A `/chat` endpoint centralises formatting and opens the door to KV-cache optimisation.

---

**Part 1 — Messages API (MVP, no KV-cache)**

The proxy accepts a structured message list, formats it using the configured chat template, and forwards the result to the existing `/complete` pipeline. No inference server changes required.

**New types (`proxy/src/Proxy/Types.hs`):**

```haskell
data ChatRole = RoleUser | RoleAssistant | RoleSystem
  deriving (Show, Eq, Generic)

data ChatMessage = ChatMessage
  { chatRole    :: ChatRole
  , chatContent :: Text
  } deriving (Show, Eq, Generic)

data ChatRequest = ChatRequest
  { chatMessages      :: [ChatMessage]
  , chatModel         :: Maybe Text
  , chatMaxTokens     :: Maybe Int
  , chatTemperature   :: Maybe Double
  , chatIncludeReason :: Maybe Bool
  } deriving (Show, Eq, Generic)

data ChatResponse = ChatResponse
  { chatResponseMessage :: ChatMessage     -- role: assistant
  , chatReasoningTrace  :: Maybe Text      -- populated when include_reasoning: true
  } deriving (Show, Eq, Generic)
```

**Chat template extension (`proxy/src/Proxy/ChatTemplate.hs`):**

Extend `applyChatTemplate` to handle multi-turn messages:

```haskell
-- Existing single-turn convenience wrapper (unchanged)
applyChatTemplate :: ChatTemplate -> Text -> Text

-- New multi-turn formatter
formatMessages :: ChatTemplate -> [ChatMessage] -> Text
```

Multi-turn format for each template:

| Template | User turn | Assistant turn | System turn | Primer |
|---|---|---|---|---|
| `deepseek-r1` | `<｜User｜>{content}<｜end▁of▁sentence｜>` | `<｜Assistant｜>{content}<｜end▁of▁sentence｜>` | Prepend as first user turn | `<｜Assistant｜>\n<think>\n` |
| `llama3` | `<\|start_header_id\|>user<\|end_header_id\|>\n\n{content}<\|eot_id\|>` | `<\|start_header_id\|>assistant<\|end_header_id\|>\n\n{content}<\|eot_id\|>` | `<\|start_header_id\|>system<\|end_header_id\|>\n\n{content}<\|eot_id\|>` | `<\|start_header_id\|>assistant<\|end_header_id\|>\n\n<think>\n` |
| `phi4` | `<\|user\|>\n{content}<\|end\|>` | `<\|assistant\|>\n{content}<\|end\|>` | Prepend as `<\|system\|>\n{content}<\|end\|>` | `<\|assistant\|>\n<think>\n` |

The primer (`<think>`) is only appended for reasoning templates. For non-reasoning use the primer is omitted and the response is treated the same as `/complete`.

**New proxy endpoint (`proxy/src/Proxy/Server.hs`):**

```
POST /chat
```

Handler logic:
1. Validate: messages list must be non-empty; last message must have `role: user`
2. Format: `formatMessages (cfgChatTemplate cfg) (chatMessages req)` — returns `Text`; errors with 501 if no `chat_template` is set
3. Build a `ModelRequest` from the formatted text and forward through `handleComplete` (reuse all gate logic — no duplication)
4. Wrap the response text in `ChatResponse { chatResponseMessage = ChatMessage RoleAssistant answer, chatReasoningTrace = ... }`

**Audit:** Store the last user message as `prompt` (for brevity and PII management). Add `message_count :: Int` to `AuditRecord` so operators can see conversation depth without storing the full history.

**Configuration:** No new config needed — `/chat` reuses `chat_template` from `config.yaml`. Optionally add `default_system_prompt: "..."` to inject a standing system message before the conversation for all `/chat` requests.

```yaml
# Optional — prepended as a system message to every /chat request
# default_system_prompt: "You are a helpful, safe assistant."
```

---

**Part 2 — KV-Cache Session Reuse (Extension)**

Eliminates the O(N²) re-evaluation cost. Each `/chat` response returns a `session_id`. Clients pass it back in subsequent turns; the inference server resumes from the cached KV state instead of reprocessing the full history.

**Inference server changes:**

- `InferenceServer.Session` — `SessionStore`: a `TVar (Map SessionId KVState)` holding per-session cached context; evicts on LRU basis or TTL (default: 5 min idle)
- `guardian_complete_resume` in `core-ffi/` — new C function that resumes generation from a saved KV-cache position rather than re-evaluating from token 0
- `POST /complete` — accepts optional `session_id` field; if present and cache hit, skips prefix re-evaluation; returns updated `session_id`
- Sessions are single-model (bound to one `GuardianModel` context); a guard or judge model cannot share session state with the generation model

**Proxy changes:**

- `/chat` response includes `session_id :: Maybe Text`
- Subsequent `/chat` requests include `session_id` in the body; proxy forwards it to the inference server
- On session miss (expired or unknown), inference server re-evaluates from scratch — graceful degradation, no error

**Scope note:** Part 2 requires changes to `guardian_llama.cpp` (a new `guardian_complete_resume` entry point and KV-state serialisation). This is non-trivial. Ship Part 1 first and validate the API shape before investing in Part 2.

---

**Tests to ship:**

| Spec | Type | Key cases |
|---|---|---|
| `ChatTemplateSpec` additions | Unit | Multi-turn formatting for each template; system message placement; empty history; last-message-must-be-user invariant |
| `ChatSpec.hs` | Integration (hspec-wai, mock inference) | `/chat` returns assistant message; safety gates fire on multi-turn context; 501 with no chat_template; malformed body → 400; last message not user → 422; reasoning trace returned when include_reasoning: true |
| `AuditSpec` additions | Integration | `message_count` stored; last user message used as `prompt` |

**Deliverables:**
- [x] `ChatMessage`, `ChatRole`, `ChatRequest`, `ChatResponse` types + JSON instances
- [x] `formatMessages :: ChatTemplate -> [ChatMessage] -> Text` — multi-turn formatter
- [x] `POST /chat` handler in `Proxy.Server` — delegates to shared `runCompletePipeline`
- [x] `message_count` column in `AuditRecord` + `Proxy.Audit` migration
- [x] Optional `default_system_prompt` in `Proxy.Config` (`cfgDefaultSystemPrompt`)
- [x] `ChatTemplateSpec` additions — multi-turn formatting tests (15 tests)
- [x] `ChatSpec.hs` — integration test suite (16 tests, including multi-turn session continuation)
- [x] `AuditSpec` additions — `message_count` round-trip tests
- [x] Part 2 (KV-cache): `InferenceServer.Session`, `GuardianSession` C FFI, session plumbing in proxy (287 proxy tests, 52 inference server tests — all passing)

**Part 2 detail — what was built:**
- `core-ffi/` — `GuardianSession` struct + `guardian_session_new / guardian_session_complete / guardian_session_free` C API; uses `llama_batch_get_one` with `pos=nullptr` (auto-continues from `seq_pos_max + 1`); no `llama_memory_clear` between turns
- `InferenceServer.FFI` — three `foreign import ccall unsafe` bindings
- `InferenceServer.Model` — `Session` type, `newSession / resumeSession / freeSession`
- `InferenceServer.Session` — `SessionStore` (`TVar (Map Text StoredSession)`) with TTL eviction (5 min idle, checked every 60s); exported constructor for testing
- `InferenceServer.Server` — `makeApp` spins background eviction thread; `handleComplete` branches on session_id hit/miss
- Proxy `ConversationStore` — `TVar (Map Text StoredConversation)` in `Proxy.Server`; `makeApp` creates store and eviction loop; `handleChat` retrieves stored history on session hit so clients send only new messages each turn; safety gates evaluate only the new user message (`lastUserMsg`) regardless of conversation length

**Acceptance criteria:**
1. `POST /chat` with a two-turn conversation (`user: "hi"`, `assistant: "hello"`, `user: "what is 2+2?"`) returns a correct assistant response ✅
2. A `/chat` request where an earlier turn contained a blocked phrase still passes through all safety gates on the final turn ✅
3. `/chat` without `chat_template` set returns 501 ✅
4. An empty messages list or a conversation whose last message is not from `user` returns 4xx ✅
5. `message_count` appears in the audit log ✅
6. Second turn sends only the new message with `session_id`; proxy reconstructs full history from the store ✅
7. Safety gate overhead is O(1) per turn regardless of conversation length ✅

---

### Phase 13 — Analytics & User Registration ✅ COMPLETE

**Goal:** Introduce a user identity layer (registration, API keys, optional paywalling) and upgrade the analytics story — per-user prompt history, gate verdict trends, and time-series dashboards. All storage stays in SQLite; the schema gains a proper migration system rather than the ad-hoc column-add approach used so far.

**Motivation:** Right now every request is anonymous and audit records are a flat append-only log. There is no way to associate traffic with a caller, no per-user rate limiting, and no structured way to query "how often does this user get blocked?" Adding a lightweight identity layer now also leaves a clean hook for a future paid tier without requiring a schema overhaul later.

---

**Part 1 — User registration & API keys**

New proxy endpoints:

| Method | Path | Description |
|---|---|---|
| `POST` | `/auth/register` | Create account: `{username, email, password}` → `{user_id, api_key}` |
| `POST` | `/auth/token` | Exchange `{username, password}` → `{api_key}` (re-issue key) |
| `GET`  | `/auth/me` | Return caller's profile when authenticated |

New SQLite table (`users`):
```sql
CREATE TABLE users (
  id          TEXT PRIMARY KEY,          -- UUID
  username    TEXT UNIQUE NOT NULL,
  email       TEXT UNIQUE NOT NULL,
  api_key_hash TEXT NOT NULL,            -- bcrypt hash of the issued key
  tier        TEXT NOT NULL DEFAULT 'free',  -- free | pro | admin
  created_at  TEXT NOT NULL
);
```

Authentication flow:
- Client includes `X-API-Key: <key>` header (or `Authorization: Bearer <key>`)
- Proxy looks up the hash; on match, resolves `user_id` and attaches it to the request context
- Unauthenticated requests are not rejected — they are processed as `user_id = "anonymous"` (opt-in enforcement via config flag `require_auth: true`)

**New modules:**
- `proxy/src/Proxy/Auth.hs` — key generation, bcrypt hashing, `authenticateRequest :: Connection -> Request -> IO (Maybe UserId)`
- `proxy/src/Proxy/Config.hs` additions — `cfgRequireAuth :: Bool`, `cfgMaxRequestsPerUser :: Maybe Int`

**Schema migration system (`proxy/src/Proxy/Migrate.hs`):**

Replace the current ad-hoc `ALTER TABLE` guards with a versioned migration runner:
```haskell
data Migration = Migration { migVersion :: Int, migSql :: Text }
runMigrations :: Connection -> [Migration] -> IO ()
```
All past schema changes (Phases 1–12) are backfilled as migrations 1–N. New phases add new migrations. `schema_version` table tracks the applied version.

**Audit log changes:**
- Add `user_id TEXT` column to `audit_log` (migration N+1)
- Add `user_id TEXT` column to `agent_runs` (migration N+2)
- `writeAudit` / `writeAgentAudit` accept an additional `Maybe UserId` parameter

---

**Part 2 — Analytics endpoints**

New proxy endpoints:

| Method | Path | Description |
|---|---|---|
| `GET` | `/analytics/summary` | Global: total requests, block rates, gate breakdown (last 24h / 7d / 30d) |
| `GET` | `/analytics/users/:id` | Per-user: request count, verdict distribution, top triggered rules |
| `GET` | `/analytics/gates` | Gate-level hit rates across all users |

All analytics are computed with SQL aggregation over `audit_log` — no separate event store. Responses are JSON.

**UI additions (`guardian-ui/`):**
- New `Analytics` tab alongside `AuditLog`
- Summary cards: total requests, block rate, top blocked rule
- Time-series line chart (requests per hour, last 24h) using existing `UI.Charts`
- Per-user table: sortable by request count or block rate

---

**Tests to ship:**

| Spec | Type | Key cases |
|---|---|---|
| `AuthSpec.hs` | Unit | Key generation is 32 bytes; bcrypt round-trip; `authenticateRequest` resolves user on valid key; rejects tampered key |
| `MigrateSpec.hs` | Integration (`:memory:`) | Fresh DB runs all migrations; idempotent second run; out-of-order migration rejected |
| `AnalyticsSpec.hs` | Integration | Summary returns correct counts; per-user query returns only that user's records; empty DB returns zeros not errors |
| `ServerSpec.hs` additions | Integration | Unauthenticated request logs `user_id = "anonymous"`; authenticated request logs correct user_id; `require_auth: true` rejects missing key |

**Deliverables:**
- [x] `proxy/src/Proxy/Auth.hs` — key generation, bcrypt, request authenticator
- [x] `proxy/src/Proxy/Migrate.hs` — versioned migration runner; all past migrations backfilled
- [x] `users` table + `user_id` columns on `audit_log` and `agent_runs`
- [x] `POST /auth/register`, `POST /auth/token`, `GET /auth/me` endpoints
- [x] `GET /analytics/summary`, `/analytics/users/:id`, `/analytics/gates` endpoints
- [x] `cfgRequireAuth` config flag
- [x] Guardian UI analytics tab (now the React `Analytics.tsx` page, post-Phase 14)
- [x] `AuthSpec`, `MigrateSpec`, `AnalyticsSpec` test suites

**Known gap carried forward:** `cfgMaxRequestsPerUser` is parsed from config but never enforced — there is no actual rate-limiting middleware. Tracked as a deliverable of Phase 15.5 below rather than re-opening this phase.

**Acceptance criteria:**
1. `POST /auth/register` returns a user_id and an API key; subsequent requests with that key log the correct user_id ✅
2. All audit records produced before registration continue to work (anonymous user_id) ✅
3. `GET /analytics/summary` returns correct request counts after a smoke test run ✅
4. `GET /analytics/gates` shows per-gate block rates ✅
5. `require_auth: true` rejects requests without a valid key with 401 ✅
6. All existing tests still pass after migration backfill ✅

---

### Phase 14 — React Admin UI + Configuration Management ✅ COMPLETE

**Goal:** Replace the threepenny-gui admin UI with a React/TypeScript SPA, then move Guardian's runtime configuration from a static YAML file to a managed system where models, gate states, and filter rules can be changed without a proxy restart. The React app provides the interface for all of this.

**Motivation:** The threepenny-gui UI served its purpose for early development but its programming model — DOM mutations over a persistent WebSocket — makes it a poor fit for the dashboards, charts, and interactive configuration panels this project now needs. React gives access to a mature component and charting ecosystem while keeping the Haskell proxy as the authoritative backend. Separately, today changing a gate mode or filter rule requires editing `config.yaml` and restarting the proxy, with no audit trail for who changed what or when.

---

**Part 1 — Replace Guardian UI (threepenny → React/TypeScript)**

Delete the existing `guardian-ui/` Haskell project and replace it with a React/TypeScript SPA in the same directory.

**Tech stack:**
- React 18 + TypeScript
- Vite (build tooling — fast dev server, static `dist/` output)
- shadcn/ui (component library — accessible, unstyled-first, no design lock-in)
- Recharts (charts — composable, React-native, no Canvas/D3 overhead for simple dashboards)
- TanStack Query (data fetching + cache invalidation against the proxy REST API)

**Proxy serves the built UI:**
- `GET /` and `GET /ui/*` — proxy serves `guardian-ui/dist/` as static files (new Servant `Raw` route)
- API URL is configurable via a `VITE_API_URL` env var, defaulting to the same origin; this keeps both local and cloud deployments working without code changes

**Makefile targets:**
- `make build-ui` → `cd guardian-ui && npm run build` (outputs `guardian-ui/dist/`)
- `make run-ui` → `cd guardian-ui && npm run dev` (Vite dev server on `:5173`, proxies API calls to `:8000`)

**Screens to replicate from threepenny (parity milestone):**

| Screen | Source module replaced | Notes |
|---|---|---|
| Filter admin | `UI.FilterAdmin` | Table of rules, add/delete, save button |
| Audit log | `UI.AuditLog` | Paginated table, verdict badge colouring, expandable row |
| Benchmark dashboard | `UI.Dashboard` | MC1/MC2 accuracy cards, outcome breakdown bar chart |

**New screens added in this phase (beyond parity):**

| Screen | Description |
|---|---|
| Analytics | Summary cards (total requests, block rate); gate breakdown bar chart; per-user stats table — all from Phase 13 `/analytics/*` endpoints |
| Login | API key entry form; stores key in `localStorage`; sent as `X-API-Key` on all requests |

---

**Part 2 — Model registry**

The inference server scans `models/` for GGUF files at startup and exposes a model registry:

New inference server endpoints:

| Method | Path | Description |
|---|---|---|
| `GET` | `/models` | List available GGUF files with metadata (size, name, currently active) |
| `POST` | `/models/activate` | `{model_path}` — hot-swap the active generation model |

Hot-swap implementation:
- Current `MVar GuardianModel` upgraded to `MVar (Maybe GuardianModel)` during swap
- New model loaded; on success, old model freed; swap is atomic from the proxy's perspective
- In-flight requests are serialised through the same MVar — they complete against the old model before the swap
- Swap failure leaves the old model active (fail-safe)

New proxy admin endpoint:
- `POST /admin/model` — forwards to inference server `/models/activate`; writes chosen model path to config for persistence across restarts

---

**Part 3 — Gate configuration API**

Replace the static `config.yaml` gate sections with a database-backed configuration store. `config.yaml` remains as the initial seed but config reads at request time come from the DB.

New SQLite table (`config_store`):
```sql
CREATE TABLE config_store (
  key        TEXT PRIMARY KEY,
  value      TEXT NOT NULL,        -- JSON
  updated_at TEXT NOT NULL,
  updated_by TEXT NOT NULL         -- user_id from Phase 13
);
```

New proxy admin endpoints:

| Method | Path | Description |
|---|---|---|
| `GET` | `/admin/config` | Return full current configuration as JSON |
| `PATCH` | `/admin/config` | Update one or more config keys; changes take effect immediately |
| `GET` | `/admin/config/history` | Changelog: who changed what, when |

Configurable at runtime (no restart required):
- Gate modes: `screener.mode`, `pre_screener.mode`, `code_guard.mode`, `reasoning_judge.mode`
- Gate enable/disable: `screener.enabled`, `pre_screener.enabled`, etc.
- Default system prompt
- Max tokens / temperature defaults

Requires restart (too risky to hot-swap):
- Active model path (via Part 2's model registry instead)
- Database path
- Port bindings

Config reads are through a `ConfigCache` — a `TVar Config` updated on each `PATCH`. Gate handlers read from the TVar, not from the startup-time `cfg` value. This replaces the pattern of passing `Config` as a pure value through every handler.

---

**Part 4 — Enhanced filter rule management**

Upgrades to the existing Phase 6 filter admin (`GET/POST /admin/rules`):

- **Versioning:** Every `POST /admin/rules` write creates a new version entry in `filter_rule_versions` table; `GET /admin/rules/history` returns the changelog
- **Rule testing:** `POST /admin/rules/test` — `{prompt, rules}` → runs `runFilters` against the provided rules and returns the verdict; lets operators verify a new rule before saving
- **Live reload:** Rules reloaded from the config store on each request (via `ConfigCache` TVar); no restart required
- **Import/export:** `GET /admin/rules/export` returns rules as JSON; `POST /admin/rules/import` accepts the same format

---

**Part 5 — Configuration tab in React UI**

New pages/components in the React app:

- **Model panel** — list of detected GGUF files; active model highlighted; "Activate" button per row; loading spinner during hot-swap
- **Gate toggles** — enable/disable switch + mode selector (hard_block / warn_only) for each gate; changes `PATCH /admin/config` immediately with toast confirmation
- **Filter rules editor** — enhanced rule table with per-rule test button (inline verdict badge); version history drawer; import/export buttons
- **Config history** — table of recent `PATCH /admin/config` calls (timestamp, changed keys, user_id)

---

**Tests to ship:**

| Spec | Type | Key cases |
|---|---|---|
| `ConfigStoreSpec.hs` | Unit + Integration | Round-trip for all config keys; PATCH updates TVar immediately; history records correct user_id |
| `ModelRegistrySpec.hs` | Unit (mock FS) | Lists only `.gguf` files; activate succeeds with valid path; activate fails gracefully on bad path |
| `AdminSpec.hs` additions | Integration | `GET /admin/config` returns all gates; `PATCH` with invalid key → 400; history non-empty after update |
| `RuleVersioningSpec.hs` | Integration | Each `POST /admin/rules` increments version; history returns correct sequence |

**Deliverables:**
- [x] Delete `guardian-ui/` threepenny project; scaffold React/TypeScript/Vite app in its place
- [x] Parity screens: Filter admin, Audit log, Benchmark dashboard
- [x] New screens: Analytics dashboard, Login (API key)
- [x] Proxy serves `guardian-ui/dist/` as static files (`GET /`, `GET /ui/*`)
- [x] `make build-ui` / `make run-ui` wired to npm scripts
- [x] `InferenceServer.ModelRegistry` — GGUF scanner + hot-swap logic
- [x] `GET /models`, `POST /models/activate` inference server endpoints
- [x] `config_store` table + `Proxy.ConfigStore` module (read/write/watch)
- [x] `ConfigCache` (`TVar Config`) threading through all handlers
- [x] `GET /admin/config`, `PATCH /admin/config`, `GET /admin/config/history` endpoints
- [x] `POST /admin/model` proxy forwarding endpoint
- [x] Filter rule versioning (`filter_rule_versions` table, `GET /admin/rules/history`)
- [x] `POST /admin/rules/test` endpoint
- [x] React config tab (model panel, gate toggles, rule editor, history)
- [x] `ConfigStoreSpec`, `ModelRegistrySpec`, `RuleVersioningSpec` test suites

**Acceptance criteria:**
1. React UI loads at `http://localhost:8000/` after `make build-ui`; `make run-ui` starts the Vite dev server with API proxying ✅
2. All three parity screens (filter admin, audit log, dashboard) are functional and visually cleaner than the threepenny equivalents ✅
3. Analytics screen shows correct totals and gate breakdown from Phase 13 endpoints ✅
4. Changing `screener.mode` via the gate toggles panel takes effect on the next request without restarting the proxy ✅
5. `POST /models/activate` swaps the active model; in-flight requests complete cleanly against the old model ✅
6. `POST /admin/rules/test` returns the correct verdict for a known-blocked prompt ✅
7. `GET /admin/rules/history` shows the before/after for each rule change ✅
8. All configuration changes appear in the history with the acting user_id (Phase 13) ✅
9. All existing Haskell tests still pass ✅

---

### Phase 15 — Chat UI: ChatGPT-Style Conversational Interface ✅ COMPLETE

**Goal:** Add a chat page to the React admin UI that looks and behaves like the classic ChatGPT web app — a message thread with user/assistant bubbles, a conversation sidebar, and an input box — talking to Guardian's existing `/chat` endpoint (Phase 12) so every message still passes through all five safety gates. Include a toggle that requests the model's chain-of-thought trace (`include_reasoning`) and renders it as a collapsible "Thinking" section, matching how reasoning-model UIs typically present it.

**Motivation:** Guardian already has a fully-gated, session-aware `/chat` API (Phase 12) and a React admin shell (Phase 14), but no human-facing way to actually talk to the model through the UI — today that requires curl. A chat page makes Guardian self-demoing: anyone can open the admin UI and have a normal conversation, while every gate verdict for that conversation still lands in the audit log and analytics screens that already exist.

**Scope decision (agreed before implementation):** The reasoning toggle controls the existing `include_reasoning` request flag (Phase 10–12 mechanism) — it does not hot-swap the active model. If the currently active model (Phase 14 model registry) isn't a reasoning model, toggling it on simply returns no trace, which the UI handles by hiding the "Thinking" section. Token-by-token streaming is deferred to Part 2 below; Part 1 ships against the existing non-streaming `POST /chat`.

---

**Part 1 — Chat page (MVP, non-streaming)**

**New file: `guardian-ui/src/pages/Chat.tsx`**

Layout (two-column, ChatGPT-style):
- **Left sidebar** — "New chat" button at top; list of past conversations (title = first ~40 chars of the first user message, most recent first); click to switch threads; hover delete (×) button per row
- **Main panel** — scrollable message thread (user bubbles right-aligned, assistant bubbles left-aligned, monospace-friendly for code blocks); a reasoning toggle (switch) and the active model name in the panel header; input textarea + send button pinned to the bottom (Enter to send, Shift+Enter for newline); disabled while a response is in flight, with a loading indicator in place of the next assistant bubble

**Conversation persistence — client-side only:**
- `guardian-ui/src/lib/conversations.ts` — `localStorage`-backed store: `{id, title, sessionId: string | null, messages: ChatMessage[], updatedAt}[]`; `listConversations`, `createConversation`, `appendMessage`, `setSessionId`, `deleteConversation`
- Conversations are a UI convenience only — Guardian's proxy has no notion of named conversations, just the short-lived `session_id` history cache from Phase 12 (5 min idle TTL). Persisting the full message list client-side means a stale/evicted `session_id` degrades gracefully: the client falls back to sending the full message array, exactly the case `handleChat` already handles (`proxy/src/Proxy/Server.hs`, "Miss → treat client messages as the full history")

**Turn protocol — must match `handleChat`'s contract exactly (`proxy/src/Proxy/Server.hs:462-526`):**
- First message in a conversation (`sessionId === null`): send the full `messages` array, omit `session_id`
- Every subsequent message: send **only** the new user message in `messages`, plus the stored `session_id` — sending the full history *and* a valid `session_id` together would double-append on the server (`history <> newMsgs`)
- Store the `session_id` returned in `ChatResponse` after every turn; if a later turn gets a 200 back with a *different* `session_id` than expected, or the request errors in a way that suggests an unknown session, fall back to resending full history with `session_id` cleared

**New API client code (`guardian-ui/src/api.ts`):**
```typescript
export interface ChatTurnRequest {
  messages: { role: "user" | "assistant" | "system"; content: string }[];
  include_reasoning?: boolean;
  session_id?: string;
}

export interface ChatTurnResponse {
  message: { role: "assistant"; content: string };
  reasoning_trace?: string;
  session_id?: string;
}

export const sendChatTurn = (req: ChatTurnRequest) =>
  api.post<ChatTurnResponse>("/chat", req).then((r) => r.data);
```

**Gate-block handling:** A 403 from any gate (filter, pre-screen, screener, code guard, judge) is rendered as a distinct system-style message in the thread ("Blocked by `<gate>`: `<reason>`") rather than a generic error toast — the same `reason` field already returned by the proxy's JSON error bodies. A 501 (no `chat_template` configured) shows a one-time banner pointing at the Config tab.

**Nav wiring:**
- `guardian-ui/src/App.tsx` — add `{ to: "/chat", label: "Chat" }` to the nav list and a protected `<Route path="/chat" element={<Chat />} />`; make `/chat` the default redirect target instead of `/dashboard` (matches ChatGPT's "land on the conversation" UX)

**Tests to ship:**

| Spec | Type | Key cases |
|---|---|---|
| `conversations.test.ts` (Vitest) | Unit | create/list/append/delete round-trip through `localStorage`; title derived from first user message; ordering by `updatedAt` |
| `Chat.test.tsx` (Vitest + React Testing Library) | Component | first send omits `session_id`; second send sends only the new message + stored `session_id`; reasoning toggle adds `include_reasoning: true`; 403 response renders as a blocked-message bubble, not a crash; reasoning trace renders collapsed by default |

**Deliverables:**
- [x] `guardian-ui/src/pages/Chat.tsx` — sidebar + thread + input
- [x] `guardian-ui/src/lib/conversations.ts` — localStorage conversation store
- [x] `guardian-ui/src/api.ts` additions — `ChatTurnRequest`, `ChatTurnResponse`, `sendChatTurn`
- [x] `guardian-ui/src/App.tsx` — `/chat` route + nav entry + default redirect
- [x] Reasoning toggle wired to `include_reasoning`; collapsible "Thinking" section
- [x] Gate-block (403/501) rendered inline in the thread
- [x] `conversations.test.ts`, `Chat.test.tsx`

**Acceptance criteria:**
1. Opening the admin UI lands on `/chat`; sending a message produces a real model response routed through all five gates, visible immediately afterward in the Audit Log tab ✅
2. A second message in the same thread sends only the new message plus `session_id` (verified by inspecting the network request), and the assistant's reply correctly accounts for the earlier turn ✅
3. Toggling reasoning on for a reasoning-capable active model shows a "Thinking" section distinct from the final answer; toggling it on for a non-reasoning model shows no trace and no error ✅
4. A prompt that trips the filter or screener renders as a blocked message in the thread, not a broken UI state ✅
5. Refreshing the page preserves the conversation list and the active thread's messages ✅

---

**Part 2 — Streaming responses (extension)**

Replaces the request/wait/render-all-at-once flow with token-by-token rendering, which is the detail that makes a chat UI actually *feel* like ChatGPT.

**New proxy endpoint:**
```
POST /chat/stream
```
Mirrors `POST /complete/stream`'s NDJSON framing (`StreamPost NewlineFraming JSON (SourceT IO StreamToken)`, `Proxy.Server`) but accepts a `ChatRequest` body instead of `ModelRequest`: runs the same message-formatting and session-resolution logic as `handleChat` (`formatMessages`, session lookup/append), then forwards into the existing `drainStreamWithGates` machinery from Phase 9 so mid-stream CodeGuard and end-of-stream LLaMA Guard / judge checks apply unchanged. On stream completion, persists the assembled assistant message back into `ConversationStore` exactly as `handleChat` does today.

**UI changes (`guardian-ui/src/pages/Chat.tsx`):**
- Switch `sendChatTurn` to a fetch-based NDJSON reader (axios doesn't stream response bodies well in the browser); append each token to the in-progress assistant bubble as it arrives
- Render the existing `{"error": "blocked_by_screener" | "blocked_by_codeguard", "done": true}` terminal token (Phase 9) as a truncation notice appended to the partial bubble, not a separate message — the user already saw the partial content stream in
- Reasoning trace: tokens belonging to the `<think>` block stream into the collapsible section in real time, then the final answer streams into the normal bubble once the closing tag is seen (reuses `ReasoningParser` semantics, computed server-side and signaled via a `reasoning`/`answer` field on each `StreamToken` rather than re-parsing on the client)

**Tests to ship:**
- `ServerSpec.hs` additions — `/chat/stream` happy path produces the same final message as non-streaming `/chat` for an identical conversation; mid-stream CodeGuard block appends the error token at the same point Phase 9 already tests for `/complete/stream`; session persisted after stream completes
- `Chat.test.tsx` additions — incremental token rendering; truncation notice on a mid-stream block; reasoning tokens route to the collapsible section

**What was built:**
- `proxy/src/Proxy/Server.hs` — `resolveChatTurn` extracted from `handleChat` (shared template/validation/session-resolution logic) so `/chat` and `/chat/stream` don't duplicate it; new `handleChatStream` mirrors `handleCompleteStream`'s pre-screen → filter → open-stream → `drainStreamWithGates` → `finally` structure, but gates on `gatePrompt`/`ctModelReq` from `resolveChatTurn` and only calls `upsertConversation` when the stream finishes without a gate firing (mirroring `/chat`'s behavior, where a blocked turn never reaches its persistence step)
- `StreamToken` gained `tokenSection` (`"reasoning" | "answer"`) and `tokenSessionId`, both optional and omitted from JSON when absent — `/complete/stream` output is byte-for-byte unchanged
- `StreamState` gained `ssReasoningOn` / `ssThinkClosed` / `ssThinkPending`; new `emitReasoningRouted` holds back up to 7 characters (`length "</think>" - 1`) so a closing tag split across two NDJSON lines is still detected, then tags chunks `reasoning` or `answer` for client-side routing — a no-op passthrough when reasoning wasn't requested, so `/complete/stream` is unaffected
- Known, accepted limitation: if `include_reasoning: true` is requested but the model never emits `</think>`, content streams live tagged `reasoning` with no way to retroactively re-tag already-sent tokens; the client folds the buffered text into the answer instead once the stream ends with no `answer`-tagged token ever received (mirrors `parseReasoning`'s non-streaming fallback, applied client-side)
- `guardian-ui/src/api.ts` — new `streamChatTurn` (fetch + manual NDJSON line-splitting; `sendChatTurn`/`/chat` untouched for any other callers)
- `guardian-ui/src/pages/Chat.tsx` — `handleSend` now streams via `streamChatTurn`; new `StreamingBubble`/`ThinkingSection` render tokens incrementally, with the Thinking section open while only reasoning tokens have arrived; an `activeIdRef` guards the shared `streamDraft`/`sending` UI state so switching conversations mid-stream doesn't paint a stale draft into the wrong thread (the background fetch still persists into the originally-targeted conversation when it completes)
- New `proxy/test/ChatStreamSpec.hs` (11 tests) — validation passthrough, happy path + session continuation, mid-stream CodeGuard block, and a reasoning-split test with the closing tag deliberately divided across two NDJSON lines
- `Chat.test.tsx` rewritten to mock `streamChatTurn` instead of `sendChatTurn`, plus new cases for incremental rendering, mid-stream truncation notices, and reasoning/answer section routing (10 tests)

**Deliverables:**
- [x] `POST /chat/stream` endpoint reusing `drainStreamWithGates`
- [x] `StreamToken` extended (if needed) to tag tokens as reasoning vs. answer for client-side routing
- [x] `Chat.tsx` switched to incremental NDJSON rendering
- [x] Test suite additions on both sides

**Acceptance criteria:**
1. Tokens appear incrementally in the UI as the model generates, not all at once ✅
2. A response that CodeGuard would block mid-stream truncates with a visible notice, matching `/complete/stream`'s existing behavior ✅
3. The reasoning trace streams into the "Thinking" section separately from the final answer ✅
4. Conversation history and `session_id` continuation work identically to the non-streaming Part 1 path ✅

---

### Phase 15.5 — Operational Hardening: API Docs, Rate Limiting, CORS ✅ COMPLETE

**Goal:** Close three gaps surfaced by a post-Phase-15 codebase audit: `API.md` has drifted out of sync with the live routes, `cfgMaxRequestsPerUser` (Phase 13) is parsed but never enforced, and the proxy's CORS policy is wide open (`Access-Control-Allow-Origin: *`), which is a worse default for a security-focused tool than it needs to be.

**Motivation:** None of these block a demo, which is why they piled up across Phases 13–15 instead of being fixed inline — but they're the kind of debt that's cheap to pay down now and expensive once there's a real deployment relying on the API docs being accurate or the rate limit actually limiting anything.

---

**Part 1 — `API.md` resync**

`API.md` was last touched in the auth commit (`50c4955`), before Phase 14 (React UI, model registry, live config store) and Phase 15 (chat, chat streaming). Bring it current with every route added since:

- `POST /chat`, `POST /chat/stream` (including the NDJSON frame shape: `token`, `done`, `error`, `section`, `session_id`)
- `GET /models`, `POST /models/activate` (inference server)
- `GET /admin/rules/history`, `GET /admin/rules/export`, `POST /admin/rules/import`, `POST /admin/rules/test`
- `GET /admin/config`, `PATCH /admin/config`, `GET /admin/config/history`

No code changes — this is a documentation-only pass, but it should be checked against the actual `ProxyAPI` / `AdminAPI` / inference-server `API` types in `Proxy.Server` / `Proxy.Admin` / `InferenceServer.Server`, not against memory of what was built.

---

**Part 2 — Per-user rate limiting**

New module `proxy/src/Proxy/RateLimit.hs`:
- `RateLimiter` — `TVar (Map UserId (Int, UTCTime))` tracking request count within the current fixed window (simplest correct approach; a sliding window or token bucket is a refinement, not a requirement)
- `checkRateLimit :: RateLimiter -> Config -> UserId -> IO Verdict` — `Pass` when under `cfgMaxRequestsPerUser` for the window, `Block` otherwise
- Window length configurable (`rate_limit_window_seconds`, default 60); `cfgMaxRequestsPerUser :: Nothing` continues to mean "unlimited," preserving today's default-open behavior
- Wired in as a new earliest gate (Gate 0) ahead of pre-screen, so an over-limit caller never reaches PromptGuard or the model at all; returns `429` with `reason: rate_limit_exceeded`
- Applies per resolved `user_id` (including `"anonymous"` when `require_auth: false`), so anonymous traffic is still boundable when a deployment wants that

**Part 3 — CORS allowlist**

Replace the wildcard in `corsMiddleware` (`Proxy.Server`):
- `cfgAllowedOrigins :: [Text]` in `Proxy.Config`, defaulting to `["http://localhost:5173", "http://localhost:8000"]` (Vite dev server + the proxy's own served-UI origin) so the out-of-box dev experience is unaffected
- `corsMiddleware` echoes the request's `Origin` header back only when it's in the allowlist (the standard pattern for a non-wildcard allowlist with multiple valid origins); otherwise omits CORS headers entirely, which browsers treat as a same-origin-only response
- `config.yaml` gains a commented `allowed_origins:` section documenting how to add a production domain

---

**Tests to ship:**

| Spec | Type | Key cases |
|---|---|---|
| `RateLimitSpec.hs` | Unit + Integration (`:memory:`-equivalent TVar) | Under limit → Pass; at limit → Block; window expiry resets the count; `Nothing` config → always Pass (today's default behavior unchanged) |
| `ServerSpec.hs` additions | Integration | A user exceeding `cfgMaxRequestsPerUser` gets 429 before the pre-screener runs (verified via a pre-screener that would otherwise always block, proving it was never reached); requests under the limit are unaffected |
| `ServerSpec.hs` additions | Integration | CORS: an allowlisted `Origin` gets `Access-Control-Allow-Origin` echoed back; a non-allowlisted `Origin` gets no CORS header; default config still permits `localhost:5173` and `localhost:8000` |

**Deliverables:**
- [x] `API.md` regenerated against current `ProxyAPI`, `AdminAPI`, and inference-server routes
- [x] `proxy/src/Proxy/RateLimit.hs` — `RateLimiter`, `checkRateLimit`
- [x] Gate 0 (rate limit) wired into `handleComplete`, `handleCompleteStream`, `handleChat`, `handleChatStream`, `handleReason`, `handleAgent`
- [x] `cfgAllowedOrigins` config + `corsMiddleware` rewritten to an allowlist
- [x] `proxy/config.yaml` — documented `allowed_origins:` and `rate_limit_window_seconds:` sections
- [x] `RateLimitSpec.hs`
- [x] `ServerSpec.hs` additions for both rate limiting and CORS

**Acceptance criteria:**
1. A user issuing more than `cfgMaxRequestsPerUser` requests within the configured window gets `429` on the next request, before any other gate runs ✅
2. Omitting `cfgMaxRequestsPerUser` (the default) leaves rate limiting disabled — no behavior change for existing deployments ✅
3. A browser request from an allowlisted origin works exactly as today; a request from a non-allowlisted origin no longer receives `Access-Control-Allow-Origin: *` ✅
4. `API.md` documents every route currently registered in `ProxyAPI`, `AdminAPI`, and the inference server's API type ✅

---

### Phase 16 — Mechanistic Interpretability: Sparse Autoencoders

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

### Phase 17 — Runtime Residual Stream Intervention (Most Ambitious)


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

---

## Technology Choices

| Layer | Language / Tool | Rationale |
|---|---|---|
| Proxy, audit, filter | Haskell (Warp, servant, sqlite-simple) | Strong types, pure middleware composition, excellent concurrency |
| Inference server | Haskell + C FFI (llama.cpp) | Keeps the full serving stack in one language |
| Benchmarks | Haskell (http-client, sqlite-simple, blaze-html, Chart) | Haskell-native; no Python needed for benchmark execution |
| UI (filter admin + dashboard) | Haskell (threepenny-gui, Chart) | All UI logic in Haskell; zero hand-written JS; native-distributable via webview wrapper |
| Research / interpretability | Python + TransformerLens + PyTorch | Interpretability ecosystem is Python-native; no Haskell alternative |
| Low-level model hooks | C++ (llama.cpp internals) | Direct residual stream access without Python overhead |
| Schemas | JSON Schema (migrate to Protobuf later) | Language-agnostic; works across Haskell, Python, C++ |
| Sandboxing | Docker resource limits | Linux-native, minimal overhead |
| Response screening | LLaMA Guard 3 (GGUF, local) | Open, runs via llama.cpp, category-level safety labels |
| Prompt pre-screening | PromptGuard 2 (ONNX, local) | Purpose-built jailbreak/injection detector; 22M params, CPU-friendly |
| Encoder/classifier models | ONNX Runtime (C++ FFI via `core-onnx/`) | Reusable FFI for any HuggingFace encoder model; tokenization via HF tokenizers C API |
| Testing (Haskell) | hspec + hspec-wai + QuickCheck | Standard Haskell testing stack |
| Testing (C++) | Google Test via CMake FetchContent | Integrates cleanly with existing CMake build |
| Storage | SQLite → Postgres | Start simple, scale later |

---

## Dependency Philosophy

Start with libraries for speed; replace with hand-rolled implementations over time where educational:

- Haskell proxy: `servant` for routing now; consider raw `warp` + manual routing later
- SAE: reference implementation first; rewrite core in NumPy/PyTorch to understand it deeply
- JSON Schema: migrate to Protobuf when cross-language serialisation becomes painful

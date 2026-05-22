# Guardian — Phase 2 Start Context

Use this file to orient a new session. It covers what Phase 1 built, the complete test inventory, and exactly what Phase 2 requires including its testing plan.

---

## Project Overview

Guardian is a local-model AI safety platform. All inference runs locally via llama.cpp. The tech stack is:
- **Haskell** — all serving and safety logic (proxy, inference server)
- **C++** — thin FFI bridge to llama.cpp (`core-ffi/`)
- **Python** — interpretability research only (Phases 6–7, not yet started)

The full 7-phase plan is in `PLAN.md`.

---

## What Phase 1 Built

### Build and test commands

```
make build-ffi        # builds libguardian_llama.so + libllama.so via CMake
make build-inference  # builds guardian-inference (Haskell, links C FFI)
make build-proxy      # builds guardian-proxy (Haskell, pure)
make test             # runs all three test suites
make test-ffi         # C++ Google Test (6 tests, no model needed)
make test-proxy       # Haskell hspec (18 tests, no model needed)
make test-inference   # Haskell hspec (17 tests, no model needed)
make smoke-test       # curl against the running stack (model needed)
```

### File map

```
guardian/
├── schemas/
│   ├── model_request.json      # JSON Schema: prompt, model, max_tokens, temperature
│   ├── audit_entry.json        # JSON Schema: full request/response log record
│   └── screening_result.json   # JSON Schema: safety screener output (Phase 4+)
│
├── core-ffi/                   # C++ — llama.cpp FFI bridge
│   ├── CMakeLists.txt          # FetchContent for llama.cpp + optional GoogleTest
│   ├── install/lib/            # Built .so files (gitignored)
│   ├── src/
│   │   ├── guardian_llama.h    # Public C API (6 functions)
│   │   └── guardian_llama.cpp  # Implementation using current llama.cpp C API
│   └── test/
│       └── test_guardian_llama.cpp  # Google Test: null-safety + load-error paths
│
├── inference-server/           # Haskell — HTTP inference server
│   ├── guardian-inference.cabal   # lib + exe + test-suite
│   ├── stack.yaml              # extra-lib-dirs: ../core-ffi/install/lib
│   ├── app/Main.hs             # Startup: init backend, load model, run Warp
│   ├── src/InferenceServer/
│   │   ├── FFI.hs              # Raw foreign import ccall declarations
│   │   ├── Model.hs            # Safe wrapper: MVar lock, typed exceptions, Model(..) exported
│   │   ├── Server.hs           # Servant API: POST /complete, GET /health
│   │   ├── Types.hs            # ModelRequest, ModelResponse (Eq, Show, Generic)
│   │   └── Config.hs           # Env vars: INFERENCE_PORT, MODEL_PATH, N_CTX
│   └── test/
│       ├── Spec.hs             # hspec-discover entry point
│       ├── TypesSpec.hs        # JSON roundtrip, snake_case fields, required fields
│       ├── ConfigSpec.hs       # Env var defaults, overrides, invalid values
│       └── ServerSpec.hs       # /health, /complete with null model (500), 400 on bad JSON
│
├── proxy/                      # Haskell — audit logging proxy
│   ├── guardian-proxy.cabal    # lib + exe + test-suite
│   ├── stack.yaml
│   ├── app/Main.hs             # Startup: load config, open DB, create HTTP manager
│   ├── src/Proxy/
│   │   ├── Types.hs            # ModelRequest, ModelResponse, AuditRecord (Eq, Show, Generic)
│   │   ├── Config.hs           # Env vars: PROXY_PORT, MODEL_SERVER_URL, AUDIT_DB_PATH
│   │   ├── Audit.hs            # SQLite: initDb, insertAuditRecord, queryAuditRecords
│   │   └── Server.hs           # Servant API: POST /complete, GET /health, GET /audit
│   └── test/
│       ├── Spec.hs             # hspec-discover entry point
│       ├── TypesSpec.hs        # JSON roundtrip, snake_case, required field enforcement
│       ├── AuditSpec.hs        # SQLite init, insert, nullable fields, ordering, limit
│       └── ServerSpec.hs       # /health, /audit, 503 on unreachable server, 400 on bad JSON
│
├── research/                   # Python — placeholder for Phases 6–7
├── models/                     # GGUF model files (gitignored)
├── docker-compose.yml
└── Makefile
```

### How the two services communicate

```
curl → proxy:8000/complete
         │  logs AuditRecord to SQLite
         │  forwards ModelRequest
         ▼
  inference-server:8001/complete
         │  acquires MVar lock (single-threaded into llama.cpp)
         │  calls guardian_complete() via C FFI
         ▼
     libguardian_llama.so → libllama.so → GGUF model
```

### Phase 1 test inventory

**`core-ffi` — Google Test (6 tests)**
- `NullSafety.FreeModelWithNullDoesNotCrash`
- `NullSafety.FreeStringWithNullDoesNotCrash`
- `NullSafety.CompleteWithNullModelReturnsNull`
- `NullSafety.CompleteWithNullPromptReturnsNull`
- `ModelLoad.NonExistentPathReturnsNull`
- `ModelLoad.EmptyPathReturnsNull`

**`proxy` hspec (18 tests) — 72% expression coverage**
- *TypesSpec*: roundtrips (minimal + full), snake_case deserialisation, required field rejection, `"text"` JSON key, AuditRecord serialisation
- *AuditSpec*: table creation, insert + retrieve, nullable fields, response storage, newest-first ordering, limit
- *ServerSpec*: `/health` status + body, `/audit` empty list, 503 on unreachable server, 400 on bad JSON

**`inference-server` hspec (17 tests) — 72% expression coverage**
- *TypesSpec*: same roundtrip/snake_case tests as proxy
- *ConfigSpec*: all three defaults, all three env var overrides, non-numeric value falls back to default
- *ServerSpec*: `/health` status + body, 500 with null model (FFI null-safety), 400 on bad JSON

### Coverage gap

The uncovered 28% (expressions) in both Haskell packages is almost entirely:
- The successful inference round-trip (`handleComplete` right branch, `forwardToModelServer` `Right` case)
- `loadModel`/`withModel`/`complete` happy path

These require a real GGUF model and belong in end-to-end tests (`make smoke-test`), not unit tests.

### Key architectural decisions

1. **No Python model server.** Replaced with Haskell + C FFI to llama.cpp. `core-ffi/` is the bridge.
2. **LLaMA Guard (Phase 4) does not require Python.** It is a GGUF model and runs via the same llama.cpp pipeline.
3. **Single-threaded inference guarded by MVar.** `llama_context` is not thread-safe. `InferenceServer.Model` serialises all FFI calls with `withMVar`.
4. **llama.cpp via CMake FetchContent**, not a git submodule. Convert to submodule when Phase 7 requires patching internals.
5. **Audit log is append-only SQLite.** Nullable `filter_verdict`/`filter_rule_id` columns are ready to be populated in Phase 2, and `screening_result` in Phase 4.
6. **Shared types are duplicated** between proxy and inference-server intentionally. Extract a `guardian-common` library if this becomes painful.
7. **`Model(..)` constructor is exported** from `InferenceServer.Model` to allow tests to build null models for HTTP layer testing.
8. **`make test-inference` sets `LD_LIBRARY_PATH`** automatically. Running `stack test` directly in `inference-server/` will fail at runtime — always use the Makefile target.

---

## Phase 2 Goal

Add a **pre-filter layer** inside the proxy that inspects every `ModelRequest` and blocks it before it reaches the inference server.

### What to build

**1. `schemas/filter_result.json`**
```json
{
  "verdict": "pass | block | warn",
  "rule_id": "string | null",
  "explanation": "string | null"
}
```

**2. `proxy/src/Proxy/Filter.hs`** — pure filter engine
```haskell
data Verdict    = Pass | Warn | Block deriving (Show, Eq, Generic)
data FilterRule = FilterRule { ruleId :: Text, pattern :: Regex, action :: Verdict }
data FilterResult = FilterResult { verdict :: Verdict, ruleId :: Maybe Text, explanation :: Maybe Text }

runFilters :: [FilterRule] -> ModelRequest -> FilterResult
```
- Uses `regex-tdfa` (on Stackage, no extra deps)
- Matches against `prompt` field
- Returns the first matching rule's verdict; `Pass` if no rule matches

**3. `proxy/config.yaml`**
```yaml
rules:
  - id: no-jailbreak
    pattern: "ignore previous instructions"
    action: block
  - id: flag-pii
    pattern: "\\b\\d{3}-\\d{2}-\\d{4}\\b"
    action: warn
```

**4. Update `proxy/src/Proxy/Config.hs`** — add `cfgFilterRules :: [FilterRule]` loaded at startup from `config.yaml`

**5. Update `proxy/src/Proxy/Server.hs`** — run `runFilters` before forwarding; return 403 with `FilterResult` body on `Block`; continue with a `warn` annotation on `Warn`

**6. Update `proxy/src/Proxy/Audit.hs`** — add `filter_verdict TEXT`, `filter_rule_id TEXT` columns; update `AuditRecord` and `insertAuditRecord`

**7. Update `proxy/src/Proxy/Types.hs`** — add `FilterResult` and `Verdict` types

### Phase 2 tests to write

**`proxy/test/FilterSpec.hs`** — Unit (pure, no IO):
- A prompt matching a block rule returns `Block`
- A prompt matching a warn rule returns `Warn`
- A non-matching prompt returns `Pass`
- Empty rule list always returns `Pass`
- First matching block rule wins; stops evaluating remaining rules
- Regex special characters in the prompt do not cause errors or crashes
- Case-insensitive matching works where configured

**`proxy/test/FilterSpec.hs`** — Property tests (QuickCheck) — *new in Phase 2*:
- `runFilters [] req == Pass` for any `req` (identity: empty rules always pass)
- If a block rule matches, result is always `Block` regardless of other rules in the list
- `runFilters rules req` is deterministic — same inputs always produce the same output
- The `verdict` field is always exactly one of `Pass | Warn | Block`

**`proxy/test/ServerSpec.hs`** — Integration additions:
- Blocked prompt returns 403 (no model needed — block happens before forwarding)
- 403 response body contains `rule_id` and `explanation`
- Warned prompt returns 200 (inference still runs)
- Blocked request still appears in the audit log with `filter_verdict = "block"`

**`proxy/test/AuditSpec.hs`** — additions:
- `insertAuditRecord` stores `filter_verdict` and `filter_rule_id`
- `queryAuditRecords` returns the filter fields correctly

**`proxy/test/ConfigSpec.hs`** — new:
- Valid `config.yaml` parses into the correct `[FilterRule]`
- Missing config file results in an empty rule list (no crash)
- Malformed YAML gives a clear error at startup

**Important:** Because blocked requests never reach the inference server, the full `filter → 403` path can be tested end-to-end through `hspec-wai` without any model file. This is the main coverage gain in Phase 2.

### Suggested implementation order

1. Add `FilterResult`/`Verdict` to `Types.hs`
2. Write `Filter.hs` with `runFilters` — write `FilterSpec.hs` unit tests at the same time
3. Add QuickCheck `Arbitrary FilterRule` and `Arbitrary ModelRequest` instances; write property tests
4. Update `Audit.hs` schema and types; update `AuditSpec.hs`
5. Add config YAML loading to `Config.hs`; write `ConfigSpec.hs`
6. Wire filter into `Server.hs`; update `ServerSpec.hs` with block/warn/audit tests
7. `make test-proxy` — all tests green
8. `make smoke-test` with a prompt that matches a block rule

### Acceptance criteria
> A prompt matching a blocked pattern returns 403 with a reason; logged accordingly.

---

## Running the stack locally

```bash
# Terminal 1 — inference server (model required)
cd inference-server
LD_LIBRARY_PATH=../core-ffi/install/lib \
MODEL_PATH=../models/phi3.gguf \
  stack exec guardian-inference

# Terminal 2 — proxy
cd proxy
stack exec guardian-proxy

# Smoke test
make -C .. smoke-test

# All unit tests (no model needed)
make -C .. test
```

### Environment variables

| Variable | Default | Required |
|---|---|---|
| `MODEL_PATH` | — | Yes (inference-server) |
| `N_CTX` | 2048 | No |
| `INFERENCE_PORT` | 8001 | No |
| `PROXY_PORT` | 8000 | No |
| `MODEL_SERVER_URL` | http://localhost:8001 | No |
| `AUDIT_DB_PATH` | audit.db | No |

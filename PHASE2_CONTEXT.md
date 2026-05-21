# Guardian — Phase 2 Start Context

Use this file to orient a new session. It covers what Phase 1 built, all key architectural decisions, and exactly what Phase 2 requires.

---

## Project Overview

Guardian is a local-model AI safety platform. All inference runs locally via llama.cpp. The tech stack is:
- **Haskell** — all serving and safety logic (proxy, inference server)
- **C++** — thin FFI bridge to llama.cpp (`core-ffi/`)
- **Python** — interpretability research only (Phases 6–7, not yet started)

The full 7-phase plan is in `PLAN.md`.

---

## What Phase 1 Built

### Build status: all components compile cleanly

```
make build-ffi        # builds libguardian_llama.so + libllama.so via CMake
make build-inference  # builds guardian-inference (Haskell, links C FFI)
make build-proxy      # builds guardian-proxy (Haskell, pure)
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
│   ├── CMakeLists.txt          # Downloads llama.cpp via FetchContent, builds libguardian_llama.so
│   ├── install/lib/            # Built output: libguardian_llama.so, libllama.so, libggml*.so
│   └── src/
│       ├── guardian_llama.h    # Public C API (6 functions — init, load, complete, free)
│       └── guardian_llama.cpp  # Implementation using llama.cpp C API
│
├── inference-server/           # Haskell — HTTP inference server backed by llama.cpp
│   ├── guardian-inference.cabal
│   ├── stack.yaml              # extra-lib-dirs: ../core-ffi/install/lib
│   └── src/
│       ├── Main.hs             # Startup: init backend, load model, run Warp
│       └── InferenceServer/
│           ├── FFI.hs          # Raw foreign import ccall declarations
│           ├── Model.hs        # Safe wrapper: MVar lock, typed exceptions
│           ├── Server.hs       # Servant API: POST /complete, GET /health
│           ├── Types.hs        # ModelRequest, ModelResponse (snake_case JSON)
│           └── Config.hs       # Env vars: INFERENCE_PORT, MODEL_PATH, N_CTX
│
├── proxy/                      # Haskell — audit logging proxy
│   ├── guardian-proxy.cabal
│   ├── stack.yaml
│   └── src/
│       ├── Main.hs             # Startup: load config, open DB, create HTTP manager
│       └── Proxy/
│           ├── Types.hs        # ModelRequest, ModelResponse, AuditRecord
│           ├── Config.hs       # Env vars: PROXY_PORT, MODEL_SERVER_URL, AUDIT_DB_PATH
│           ├── Audit.hs        # SQLite: initDb, insertAuditRecord, queryAuditRecords
│           └── Server.hs       # Servant API: POST /complete, GET /health, GET /audit
│
├── research/                   # Python — placeholder for Phases 6–7
├── docker-compose.yml          # Wires inference-server + proxy on guardian network
└── Makefile                    # build-ffi, build-inference, build-proxy, smoke-test, audit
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

### Key architectural decisions made in Phase 1

1. **No Python model server.** The original plan included a Python FastAPI server; it was replaced with a Haskell server calling llama.cpp directly via C FFI. The `core-ffi/` C++ wrapper is the bridge.

2. **LLaMA Guard (Phase 4) does not require Python.** It is a GGUF model and runs through the same llama.cpp pipeline. A second model instance in the inference server handles screening.

3. **Single-threaded inference guarded by MVar.** `llama_context` is not thread-safe. `InferenceServer.Model` wraps the pointer in a `Model { _ptr, _lock :: MVar () }` and all FFI calls go through `withMVar`.

4. **llama.cpp fetched via CMake FetchContent**, not a git submodule. When Phase 7 requires patching llama.cpp internals, convert to a submodule: `git submodule add https://github.com/ggerganov/llama.cpp core-ffi/llama.cpp`.

5. **Audit log is append-only SQLite.** Phase 1 logs every request (including failed/blocked ones) with UUID, timestamp, prompt, response, and latency. Filter and screening results are nullable columns ready for Phases 2 and 4.

6. **Shared type definitions are duplicated** between proxy and inference-server (`Types.hs` in each). This is intentional for now. A `guardian-common` library can extract them later if the duplication becomes painful.

---

## Phase 2 Goal

Add a **pre-filter layer** inside the proxy that inspects every incoming `ModelRequest` and can block it before it ever reaches the inference server.

### What to build

**1. `schemas/filter_result.json`** — new schema:
```json
{ "verdict": "pass|block|warn", "rule_id": "string", "explanation": "string" }
```

**2. `proxy/src/Proxy/Filter.hs`** — the filter engine:
- A `FilterRule` type (regex pattern, action, rule id)
- A `runFilters :: [FilterRule] -> ModelRequest -> FilterResult` pure function
- Start with keyword/regex matching only — no external calls

**3. `proxy/config.yaml`** (new) — rule definitions loaded at startup:
```yaml
rules:
  - id: no-jailbreak
    pattern: "ignore previous instructions"
    action: block
  - id: flag-pii
    pattern: "\\b\\d{3}-\\d{2}-\\d{4}\\b"   # SSN pattern
    action: warn
```

**4. Update `proxy/src/Proxy/Config.hs`** — add config file path to `Config`, load rules on startup.

**5. Update `proxy/src/Proxy/Server.hs`** — run `runFilters` before forwarding; if blocked, return 403 immediately without calling the inference server.

**6. Update `proxy/src/Proxy/Audit.hs`** — add `filter_verdict`, `filter_rule_id` columns to `audit_log`; update `AuditRecord` and `insertAuditRecord`.

**7. Update `proxy/src/Proxy/Types.hs`** — add `FilterResult` type.

**8. Unit tests** — `proxy/test/FilterSpec.hs`: pure tests for `runFilters` — no HTTP, no DB.

### Acceptance criteria (from PLAN.md)
> A prompt matching a blocked pattern returns a 403 with a reason; logged accordingly.

### Suggested approach for this session
1. Add `FilterResult` to `Types.hs`
2. Write `Filter.hs` with pure regex matching (use `regex-tdfa` from Stackage)
3. Add config file loading to `Config.hs`
4. Thread `[FilterRule]` through `Server.hs` and wire up the block path
5. Migrate the SQLite schema (add columns with `ALTER TABLE` or recreate)
6. Write tests
7. `stack build && make smoke-test` with a blocked prompt

---

## Running the stack locally

```bash
# Prerequisites: a GGUF model file, e.g. Phi-3 Mini or Llama 3.2 1B
export MODEL_PATH=/path/to/model.gguf

# Terminal 1 — inference server
cd inference-server
LD_LIBRARY_PATH=../core-ffi/install/lib stack exec guardian-inference

# Terminal 2 — proxy
cd proxy
stack exec guardian-proxy

# Test
make -C .. smoke-test
make -C .. audit
```

Environment variables (all have defaults except MODEL_PATH):
- `MODEL_PATH` — required by inference-server
- `N_CTX` — context window, default 2048
- `INFERENCE_PORT` — default 8001
- `PROXY_PORT` — default 8000
- `MODEL_SERVER_URL` — default http://localhost:8001
- `AUDIT_DB_PATH` — default audit.db

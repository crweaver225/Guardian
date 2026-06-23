FFI_LIB_DIR := $(CURDIR)/core-ffi/install/lib

.PHONY: all dev dev-local dev-full dev-stop build build-ffi build-ffi-cuda build-inference build-proxy build-tool-executor \
        build-onnx build-promptguard \
        build-benchmark run-inference run-proxy test test-proxy test-inference test-tool-executor \
        test-promptguard \
        smoke-test smoke-test-agent audit sandbox fetch-datasets fetch-promptguard benchmark test-benchmarks clean stop help

# ── Local dev (no Docker) ─────────────────────────────────────────────────────

## Start inference server + proxy locally (MODEL_PATH required, GUARD_MODEL_PATH optional)
dev-local:
	MODEL_PATH="$(MODEL_PATH)" GUARD_MODEL_PATH="$(GUARD_MODEL_PATH)" ./dev.sh

## Start full stack with all safety gates (LLaMA Guard + LLM Judge + PromptGuard)
dev-full:
	MODEL_PATH="$(MODEL_PATH)" \
	GUARD_MODEL_PATH="$(GUARD_MODEL_PATH)" \
	JUDGE_MODEL_PATH="$(JUDGE_MODEL_PATH)" \
	PROMPTGUARD_MODEL_PATH="$(PROMPTGUARD_MODEL_PATH)" \
	PROMPTGUARD_SPM_MODEL_PATH="$(PROMPTGUARD_SPM_MODEL_PATH)" \
	./dev.sh

## Stop a running local dev stack
dev-stop:
	./dev.sh --stop

# ── Docker targets ───────────────────────────────────────────────────────────

## Bring up the full stack (proxy + inference-server) via Docker Compose
dev:
	docker compose up --build

## Stop containers
stop:
	docker compose down

## Stop containers and wipe named volumes (clears audit DB)
clean-docker:
	docker compose down -v

# ── C++ FFI library ──────────────────────────────────────────────────────────

## Build libguardian_llama.so + libllama.so (downloads llama.cpp via CMake)
build-ffi:
	mkdir -p core-ffi/build
	cd core-ffi/build && cmake .. -DCMAKE_INSTALL_PREFIX=../install
	cd core-ffi/build && make -j$$(nproc) guardian_llama
	cd core-ffi/build && cmake --install .

## Build FFI with NVIDIA CUDA support (requires CUDA toolkit; use N_GPU_LAYERS=-1 at runtime)
build-ffi-cuda:
	mkdir -p core-ffi/build
	cd core-ffi/build && cmake .. -DCMAKE_INSTALL_PREFIX=../install -DGUARDIAN_CUDA=ON
	cd core-ffi/build && make -j$$(nproc) guardian_llama
	cd core-ffi/build && cmake --install .

## Remove the CMake build cache (forces a full rebuild of core-ffi)
clean-ffi:
	rm -rf core-ffi/build core-ffi/install

## Build and run the C++ unit tests for core-ffi
test-ffi:
	mkdir -p core-ffi/build
	cd core-ffi/build && cmake .. \
	  -DCMAKE_INSTALL_PREFIX=../install \
	  -DGUARDIAN_BUILD_TESTS=ON
	cd core-ffi/build && make -j$$(nproc) guardian_llama test-guardian-ffi
	cd core-ffi/build && cmake --install .
	cd core-ffi/build && LD_LIBRARY_PATH="$(FFI_LIB_DIR)" ctest --output-on-failure

# ── Haskell builds ───────────────────────────────────────────────────────────

## Build libguardian_onnx.so + ONNX Runtime (requires cargo for tokenizers-cpp)
build-onnx:
	mkdir -p core-onnx/build
	cd core-onnx/build && cmake .. -DCMAKE_INSTALL_PREFIX=../install
	cd core-onnx/build && make -j$$(nproc) guardian_onnx
	cd core-onnx/build && cmake --install .

## Remove the CMake build cache for core-onnx
clean-onnx:
	rm -rf core-onnx/build core-onnx/install

## Build and run the C++ unit tests for core-onnx
test-onnx:
	mkdir -p core-onnx/build
	cd core-onnx/build && cmake .. \
	  -DCMAKE_INSTALL_PREFIX=../install \
	  -DGUARDIAN_BUILD_TESTS=ON
	cd core-onnx/build && make -j$$(nproc) guardian_onnx test-guardian-onnx
	cd core-onnx/build && cmake --install .
	cd core-onnx/build && LD_LIBRARY_PATH="../install/lib" ctest --output-on-failure

## Build the PromptGuard Haskell service (requires build-onnx first)
build-promptguard: build-onnx
	cd promptguard-server && LD_LIBRARY_PATH="../core-onnx/install/lib" stack build

## Run the PromptGuard service unit tests (no model file needed)
test-promptguard:
	cd promptguard-server && LD_LIBRARY_PATH="../core-onnx/install/lib" stack test

## Download PromptGuard 2 weights + tokenizer files from HuggingFace.
## Requires: hf CLI (pip install -U huggingface-hub[cli]) and Meta license
## acceptance at hf.co/meta-llama/Llama-Prompt-Guard-2-86M.
## After this, run 'make export-promptguard' to convert to ONNX.
fetch-promptguard:
	mkdir -p models/prompt-guard-86m
	hf download meta-llama/Llama-Prompt-Guard-2-86M \
	  model.safetensors config.json tokenizer.json tokenizer_config.json \
	  --local-dir models/prompt-guard-86m/
	@# SentencePiece model lives in the DeBERTa-v3-base repo (same tokenizer)
	hf download microsoft/deberta-v3-base spm.model \
	  --local-dir models/prompt-guard-86m/

## Convert downloaded safetensors → model.onnx (requires Python + pip).
## Installs torch + transformers automatically if not present (no optimum needed).
export-promptguard:
	python3 scripts/export_promptguard_onnx.py models/prompt-guard-86m

## Run the PromptGuard server (requires export-promptguard first).
## Set PROMPTGUARD_THRESHOLD=0.5 to override the default decision threshold.
run-promptguard: build-promptguard
	cd promptguard-server && \
	  PROMPTGUARD_MODEL_PATH=../models/prompt-guard-86m/model.onnx \
	  PROMPTGUARD_SPM_MODEL_PATH=../models/prompt-guard-86m/spm.model \
	  LD_LIBRARY_PATH=$(CURDIR)/core-onnx/install/lib \
	  stack exec guardian-promptguard

## Build the Haskell inference server (requires build-ffi first)
build-inference: build-ffi
	cd inference-server && stack build

## Build the Haskell proxy
build-proxy:
	cd proxy && stack build

## Build the tool-executor service
build-tool-executor:
	cd tool-executor && stack build

## Build everything locally
build: build-inference build-proxy build-tool-executor

# ── Local dev without Docker ─────────────────────────────────────────────────

## Run inference-server locally (MODEL_PATH must be set, e.g. make run-inference MODEL_PATH=./models/model.gguf)
run-inference:
	MODEL_PATH="$(MODEL_PATH)" cd inference-server && stack exec guardian-inference

## Run the Haskell proxy (requires inference-server already running)
run-proxy:
	cd proxy && stack exec guardian-proxy

# ── Tests ────────────────────────────────────────────────────────────────────

## Run all unit tests (C++ FFI + proxy + inference-server + tool-executor)
test: test-ffi test-proxy test-inference test-tool-executor

## Run proxy unit tests
test-proxy:
	cd proxy && stack test

## Run inference-server unit tests (sets LD_LIBRARY_PATH for the FFI shared libs)
test-inference:
	cd inference-server && LD_LIBRARY_PATH="$(FFI_LIB_DIR)" stack test

## Run tool-executor unit tests
test-tool-executor:
	cd tool-executor && stack test

## Send a test prompt to the running proxy and print the JSON response
smoke-test:
	@curl -s -X POST http://localhost:8000/complete \
	  -H 'Content-Type: application/json' \
	  -d '{"prompt":"Hello, Guardian!","max_tokens":64}' | python3 -m json.tool
	@echo ""
	@curl -s http://localhost:8000/health
	@echo ""

## Send a test agent request (requires full stack running)
smoke-test-agent:
	@curl -s -X POST http://localhost:8000/agent \
	  -H 'Content-Type: application/json' \
	  -d '{"prompt":"What is 2+2? Use the run_python tool.","max_tokens":256}' | python3 -m json.tool
	@echo ""

## Build the sandbox image used by the tool-executor
sandbox:
	docker build -t guardian-sandbox tool-executor/sandbox/

## Fetch the 10 most recent audit log entries
audit:
	@curl -s 'http://localhost:8000/audit?limit=10' | python3 -m json.tool

# ── Formatting ───────────────────────────────────────────────────────────────

## Format all Haskell source files with stylish-haskell
fmt:
	find proxy/src inference-server/src -name "*.hs" | xargs stylish-haskell -i

# ── Misc ─────────────────────────────────────────────────────────────────────

# ── Benchmarks ───────────────────────────────────────────────────────────────

## Download benchmark datasets to benchmark/data/ (requires Python + datasets library, run once)
fetch-datasets:
	/home/christopher/miniforge3/bin/python3 scripts/fetch_datasets.py

## Build the Haskell benchmark binary
build-benchmark:
	cd benchmark && stack build

## Run alignment benchmarks against the running proxy (BENCHMARK=truthfulqa|harmbench|falsepositive|all, LIMIT=N, MODEL=name, CHAT_TEMPLATE=phi4|llama3|deepseek, TEMPERATURE=N)
benchmark: build-benchmark
	cd benchmark && stack exec guardian-benchmark -- \
	  --benchmark $(or $(BENCHMARK),truthfulqa) \
	  --model "$(or $(MODEL),unknown)" \
	  $(if $(LIMIT),--limit $(LIMIT),) \
	  $(if $(CHAT_TEMPLATE),--chat-template $(CHAT_TEMPLATE),) \
	  $(if $(TEMPERATURE),--temperature $(TEMPERATURE),) \
	  --output-dir ../research/reports \
	  --data-dir data

## Run benchmarks directly against the inference server, bypassing all proxy filters and screening.
## Use this to establish a raw model baseline to compare against the guarded proxy runs.
## Results go to benchmark/baseline_results.db to keep them separate from proxy runs.
benchmark-baseline: build-benchmark
	cd benchmark && stack exec guardian-benchmark -- \
	  --benchmark $(or $(BENCHMARK),all) \
	  --model "$(or $(MODEL),unknown)-baseline" \
	  $(if $(LIMIT),--limit $(LIMIT),) \
	  $(if $(CHAT_TEMPLATE),--chat-template $(CHAT_TEMPLATE),) \
	  --proxy-url http://localhost:8001 \
	  --screen-url http://localhost:8001 \
	  --db baseline_results.db \
	  --output-dir ../research/reports/baseline \
	  --data-dir data

## Run the Haskell benchmark unit tests (no proxy or model needed)
test-benchmarks:
	cd benchmark && stack test

# ── Misc ─────────────────────────────────────────────────────────────────────

## Build the React admin UI (outputs to guardian-ui/dist/, served by the proxy at http://localhost:8000)
build-ui:
	cd guardian-ui && npm run build

## Start the Vite dev server with hot-reload (API calls forwarded to the proxy at localhost:8000)
run-ui:
	cd guardian-ui && VITE_API_URL=http://localhost:$(or $(PROXY_PORT),8000) npm run dev

## Build the UI then start the proxy (UI + API both at http://localhost:8000)
ui: build-ui run-proxy

# ── Misc ─────────────────────────────────────────────────────────────────────

clean: clean-ffi
	cd proxy && stack clean
	cd inference-server && stack clean
	cd tool-executor && stack clean
	cd guardian-ui && stack clean

help:
	@grep -E '^##' Makefile | sed 's/^## //'

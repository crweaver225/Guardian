FFI_LIB_DIR := $(CURDIR)/core-ffi/install/lib

.PHONY: all dev dev-local build build-ffi build-inference build-proxy \
        run-inference run-proxy test test-proxy test-inference \
        smoke-test audit clean stop help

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

## Build the Haskell inference server (requires build-ffi first)
build-inference: build-ffi
	cd inference-server && stack build

## Build the Haskell proxy
build-proxy:
	cd proxy && stack build

## Build everything locally
build: build-inference build-proxy

# ── Local dev without Docker ─────────────────────────────────────────────────

## Run inference-server locally (MODEL_PATH must be set, e.g. make run-inference MODEL_PATH=./models/model.gguf)
run-inference:
	MODEL_PATH="$(MODEL_PATH)" cd inference-server && stack exec guardian-inference

## Run the Haskell proxy (requires inference-server already running)
run-proxy:
	cd proxy && stack exec guardian-proxy

## Run both in parallel (bash only)
dev-local:
	MODEL_PATH="$(MODEL_PATH)" cd inference-server && stack exec guardian-inference & \
	sleep 3 && cd proxy && stack exec guardian-proxy

# ── Tests ────────────────────────────────────────────────────────────────────

## Run all unit tests (C++ FFI + proxy + inference-server)
test: test-ffi test-proxy test-inference

## Run proxy unit tests
test-proxy:
	cd proxy && stack test

## Run inference-server unit tests (sets LD_LIBRARY_PATH for the FFI shared libs)
test-inference:
	cd inference-server && LD_LIBRARY_PATH="$(FFI_LIB_DIR)" stack test --coverage

## Send a test prompt to the running proxy and print the JSON response
smoke-test:
	@curl -s -X POST http://localhost:8000/complete \
	  -H 'Content-Type: application/json' \
	  -d '{"prompt":"Hello, Guardian!","max_tokens":64}' | python3 -m json.tool
	@echo ""
	@curl -s http://localhost:8000/health
	@echo ""

## Fetch the 10 most recent audit log entries
audit:
	@curl -s 'http://localhost:8000/audit?limit=10' | python3 -m json.tool

# ── Formatting ───────────────────────────────────────────────────────────────

## Format all Haskell source files with stylish-haskell
fmt:
	find proxy/src inference-server/src -name "*.hs" | xargs stylish-haskell -i

# ── Misc ─────────────────────────────────────────────────────────────────────

clean: clean-ffi
	cd proxy && stack clean
	cd inference-server && stack clean

help:
	@grep -E '^##' Makefile | sed 's/^## //'

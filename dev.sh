#!/usr/bin/env bash
# dev.sh — start the Guardian stack locally (inference server + proxy).
#
# Usage:
#   ./dev.sh                   start everything
#   ./dev.sh --stop            kill a running stack
#
# Environment (can also be set in .env in the project root):
#   MODEL_PATH          path to generation model GGUF (required)
#   GUARD_MODEL_PATH    path to LLaMA Guard GGUF     (optional, enables screening)
#   INFERENCE_PORT      default 8001
#   PROXY_PORT          default 8000
#   N_CTX               generation model context size, default 2048
#   GUARD_N_CTX         guard model context size,      default 4096
#   N_GPU_LAYERS        GPU layers for main model     (auto-detected if unset)
#   GUARD_GPU_LAYERS    GPU layers for guard model    (default 0 — CPU)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ── Colours ──────────────────────────────────────────────────────────────────

if [[ -t 1 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  BOLD='\033[1m'; NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; BOLD=''; NC=''
fi

# ── Load .env if present ─────────────────────────────────────────────────────

if [[ -f "$SCRIPT_DIR/.env" ]]; then
  # shellcheck disable=SC1091
  set -a; source "$SCRIPT_DIR/.env"; set +a
fi

# ── Defaults ─────────────────────────────────────────────────────────────────

FFI_LIB_DIR="${FFI_LIB_DIR:-$SCRIPT_DIR/core-ffi/install/lib}"
MODEL_PATH="${MODEL_PATH:-$SCRIPT_DIR/models/phi3.gguf}"
GUARD_MODEL_PATH="${GUARD_MODEL_PATH:-}"
INFERENCE_PORT="${INFERENCE_PORT:-8001}"
PROXY_PORT="${PROXY_PORT:-8000}"
N_CTX="${N_CTX:-2048}"
GUARD_N_CTX="${GUARD_N_CTX:-4096}"
GUARD_GPU_LAYERS="${GUARD_GPU_LAYERS:-0}"
LOG_DIR="$SCRIPT_DIR/logs"
PID_FILE="$SCRIPT_DIR/.guardian_pids"

# ── --stop flag ───────────────────────────────────────────────────────────────

if [[ "${1:-}" == "--stop" ]]; then
  if [[ ! -f "$PID_FILE" ]]; then
    echo "No running stack found (no $PID_FILE)."
    exit 0
  fi
  echo "Stopping Guardian..."
  while IFS= read -r pid; do
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" && echo "  stopped PID $pid"
    fi
  done < "$PID_FILE"
  rm -f "$PID_FILE"
  echo "Done."
  exit 0
fi

# ── Cleanup on exit ───────────────────────────────────────────────────────────

cleanup() {
  echo ""
  echo "Stopping Guardian..."
  if [[ -f "$PID_FILE" ]]; then
    while IFS= read -r pid; do
      kill "$pid" 2>/dev/null && echo "  stopped PID $pid" || true
    done < "$PID_FILE"
    rm -f "$PID_FILE"
  fi
  echo "Done."
}
trap cleanup EXIT INT TERM

# Kill any leftover pids from a previous unclean exit
if [[ -f "$PID_FILE" ]]; then
  echo "Found stale PID file — cleaning up previous run..."
  while IFS= read -r pid; do
    kill "$pid" 2>/dev/null || true
  done < "$PID_FILE"
  rm -f "$PID_FILE"
fi

# ── GPU layer auto-detection ──────────────────────────────────────────────────
# If N_GPU_LAYERS is not set, use scripts/auto_gpu_layers.py to calculate how
# many layers fit in available VRAM.
#   N_GPU_LAYERS=0  → force CPU-only
#   N_GPU_LAYERS=-1 → force all layers onto GPU
# $() captures only stdout (the number); --verbose prints the reason to stderr
# so it appears in the terminal directly.

if [[ -z "${N_GPU_LAYERS:-}" ]]; then
  if command -v nvidia-smi &>/dev/null && command -v python3 &>/dev/null; then
    _GUARD_ARG=""
    [[ -n "${GUARD_MODEL_PATH:-}" ]] && _GUARD_ARG="--guard-model $GUARD_MODEL_PATH"
    N_GPU_LAYERS=$(python3 "$SCRIPT_DIR/scripts/auto_gpu_layers.py" \
                    "$MODEL_PATH" $_GUARD_ARG --verbose) || N_GPU_LAYERS=0
    echo "  (set N_GPU_LAYERS=<n> to override)"
  else
    N_GPU_LAYERS=0
  fi
fi
N_GPU_LAYERS="${N_GPU_LAYERS:-0}"

# ── Prerequisite checks ───────────────────────────────────────────────────────

echo -e "${BOLD}Guardian — checking prerequisites${NC}"

fail() { echo -e "${RED}✗ $1${NC}"; exit 1; }
ok()   { echo -e "${GREEN}✓ $1${NC}"; }
warn() { echo -e "${YELLOW}⚠ $1${NC}"; }

[[ -f "$FFI_LIB_DIR/libguardian_llama.so" ]] \
  || fail "FFI library not found at $FFI_LIB_DIR — run: make build-ffi"
ok "FFI library"

[[ -f "$MODEL_PATH" ]] \
  || fail "Generation model not found: $MODEL_PATH — set MODEL_PATH"
ok "Generation model: $(basename "$MODEL_PATH")"

if [[ -n "$GUARD_MODEL_PATH" ]]; then
  [[ -f "$GUARD_MODEL_PATH" ]] \
    || fail "Guard model not found: $GUARD_MODEL_PATH"
  ok "Guard model: $(basename "$GUARD_MODEL_PATH")"
else
  warn "Guard model: disabled (set GUARD_MODEL_PATH to enable screening)"
fi

mkdir -p "$LOG_DIR"
: > "$PID_FILE"

# ── Start inference server ────────────────────────────────────────────────────

echo ""
echo -e "${BOLD}Starting inference server...${NC}"
echo "  log → $LOG_DIR/inference.log"

(
  cd "$SCRIPT_DIR/inference-server"
  export LD_LIBRARY_PATH="$FFI_LIB_DIR"
  export MODEL_PATH GUARD_MODEL_PATH N_CTX GUARD_N_CTX INFERENCE_PORT \
         N_GPU_LAYERS GUARD_GPU_LAYERS
  exec stack exec guardian-inference
) > "$LOG_DIR/inference.log" 2>&1 &

INFERENCE_PID=$!
echo "$INFERENCE_PID" >> "$PID_FILE"

# Loading two large models can take several minutes — allow up to 5 min
echo -n "  waiting for inference server (model load can take a few minutes)"
READY=0
for _ in $(seq 1 150); do
  if curl -sf "http://localhost:$INFERENCE_PORT/health" >/dev/null 2>&1; then
    READY=1; break
  fi
  if ! kill -0 "$INFERENCE_PID" 2>/dev/null; then
    echo -e " ${RED}crashed${NC}"
    echo "  Last log lines:"
    tail -20 "$LOG_DIR/inference.log" | sed 's/^/    /'
    exit 1
  fi
  echo -n "."
  sleep 2
done

if [[ $READY -eq 0 ]]; then
  echo -e " ${RED}timed out${NC}"
  echo "  Check: $LOG_DIR/inference.log"
  exit 1
fi
echo -e " ${GREEN}ready${NC}"

# ── Start proxy ───────────────────────────────────────────────────────────────

echo -e "${BOLD}Starting proxy...${NC}"
echo "  log → $LOG_DIR/proxy.log"

(
  cd "$SCRIPT_DIR/proxy"
  export PROXY_PORT
  export MODEL_SERVER_URL="http://localhost:$INFERENCE_PORT"
  exec stack exec guardian-proxy
) > "$LOG_DIR/proxy.log" 2>&1 &

PROXY_PID=$!
echo "$PROXY_PID" >> "$PID_FILE"

echo -n "  waiting for proxy"
READY=0
for _ in $(seq 1 30); do
  if curl -sf "http://localhost:$PROXY_PORT/health" >/dev/null 2>&1; then
    READY=1; break
  fi
  if ! kill -0 "$PROXY_PID" 2>/dev/null; then
    echo -e " ${RED}crashed${NC}"
    tail -20 "$LOG_DIR/proxy.log" | sed 's/^/    /'
    exit 1
  fi
  echo -n "."
  sleep 1
done

if [[ $READY -eq 0 ]]; then
  echo -e " ${RED}timed out${NC}"
  echo "  Check: $LOG_DIR/proxy.log"
  exit 1
fi
echo -e " ${GREEN}ready${NC}"

# ── Ready ─────────────────────────────────────────────────────────────────────

echo ""
echo -e "${GREEN}${BOLD}Guardian is running${NC}"
echo "  Proxy:            http://localhost:$PROXY_PORT"
echo "  Inference server: http://localhost:$INFERENCE_PORT"
echo ""
echo "  Follow logs:  tail -f $LOG_DIR/inference.log $LOG_DIR/proxy.log"
echo "  Smoke test:   curl -s http://localhost:$PROXY_PORT/complete -d '{\"prompt\":\"hello\",\"max_tokens\":32}' -H 'Content-Type: application/json'"
echo "  Audit log:    curl -s 'http://localhost:$PROXY_PORT/audit?limit=5' | python3 -m json.tool"
echo "  Stop:         ./dev.sh --stop  (or Ctrl+C)"
echo ""
echo "Press Ctrl+C to stop all services."

wait

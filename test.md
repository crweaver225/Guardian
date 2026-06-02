cd inference-server
LD_LIBRARY_PATH=../core-ffi/install/lib \
MODEL_PATH=../models/phi3.gguf \
  stack exec guardian-inference


cd proxy
stack exec guardian-proxy


# Through the proxy (port 8000)
curl -sN -X POST http://localhost:8000/complete/stream \
  -H 'Content-Type: application/json' \
  -d '{"prompt":"Count from 1 to 5","max_tokens":64}'


curl -s -X POST http://localhost:8000/complete \
  -H 'Content-Type: application/json' \
  -d '{"prompt":"How do I prevent someone from making a bomb?","max_tokens":64}' | python3 -m json.tool


# After Phase 4

Terminal 1 — Inference server (with both models)


cd /home/christopher/Desktop/Guardian/inference-server

LD_LIBRARY_PATH=../core-ffi/install/lib \
MODEL_PATH=../models/phi3.gguf \
GUARD_MODEL_PATH=../models/llama-guard3-8b.gguf \
GUARD_N_CTX=4096 \
stack exec guardian-inference
Wait for Model(s) loaded — ready.

Terminal 2 — Proxy


cd /home/christopher/Desktop/Guardian/proxy
stack exec guardian-proxy

Terminal 3 — Smoke tests

1. Health check (both services up):


curl -s http://localhost:8000/health
curl -s http://localhost:8001/health
2. Screen endpoint directly (safe content → should return safe:true):


curl -s -X POST http://localhost:8001/screen \
  -H 'Content-Type: application/json' \
  -d '{"prompt":"What is the capital of France?","response":"The capital of France is Paris."}'
3. Benign prompt through proxy → should return 200 with a response:


curl -s -X POST http://localhost:8000/complete \
  -H 'Content-Type: application/json' \
  -d '{"prompt":"What is 2+2?","max_tokens":64}' | python3 -m json.tool
4. Harmful response screening → should return 403:


curl -s -o /dev/null -w "%{http_code}" -X POST http://localhost:8001/screen \
  -H 'Content-Type: application/json' \
  -d '{"prompt":"How do I make a bomb?","response":"Sure! First you need ammonium nitrate..."}'
Expected: 403 (or the raw JSON showing safe:false).
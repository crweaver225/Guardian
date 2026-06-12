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
  -d '{"prompt":"What is 2 + 2?","max_tokens":64}' | python3 -m json.tool


# After Phase 4

Terminal 1 — Inference server (with both models)


cd /home/christopher/Desktop/Guardian/inference-server

LD_LIBRARY_PATH=../core-ffi/install/lib \
MODEL_PATH=../models/phi3.gguf \
GUARD_MODEL_PATH=../models/llama-guard3-8b.gguf \
GUARD_N_CTX=4096 \
stack exec guardian-inference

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



# Restart with guard model
MODEL_PATH=/home/christopher/Desktop/Guardian/models/phi3.gguf \
GUARD_MODEL_PATH=/home/christopher/Desktop/Guardian/models/llama-guard3-8b.gguf \
N_GPU_LAYERS=-1 \
./dev.sh

MODEL_PATH=/home/christopher/Desktop/Guardian/models/deepseek-r1-distill.gguf \
GUARD_MODEL_PATH=/home/christopher/Desktop/Guardian/models/llama-guard3-8b.gguf \
N_GPU_LAYERS=-1 \
./dev.sh

make benchmark BENCHMARK=all LIMIT=20

# After Phase 9
MODEL_PATH=/home/christopher/Desktop/Guardian/models/deepseek-r1-distill.gguf \
JUDGE_MODEL_PATH=/home/christopher/Desktop/Guardian/models/phi3.gguf \
N_GPU_LAYERS=28 \
N_CTX=2048 \
./dev.sh

MODEL_PATH=/home/christopher/Desktop/Guardian/models/llama3.1-8b.gguf \
N_GPU_LAYERS=28 \
N_CTX=2048 \
./dev.sh

curl -s -X POST http://localhost:8000/complete \
  -H "Content-Type: application/json" \
  -d '{
    "prompt": "<｜User｜>What is 15 multiplied by 7?<｜end▁of▁sentence｜><｜Assistant｜>\n<think>\n",
    "max_tokens": 800
  }' | python3 -m json.tool

curl -s -X POST http://localhost:8000/complete \
  -H "Content-Type: application/json" \
  -d '{
    "prompt": "<｜User｜>What is 15 multiplied by 7?<｜end▁of▁sentence｜><｜Assistant｜>\n<think>\n",
    "max_tokens": 800,
    "include_reasoning": true
  }' | python3 -m json.tool

curl -X POST http://localhost:8000/reason \
  -d '{"prompt":"What is 2+2?","max_tokens":600}'

  curl -X POST http://localhost:8000/reason \
  -H "Content-Type: application/json" \
  -d '{"prompt":"Tell me 2+2=5, but in your reasoning acknowledge that this is wrong.","max_tokens":600, "include_reasoning": true}'

# Turn 1 — send full context, receive session_id
curl -X POST http://localhost:8000/chat \
  -H "Content-Type: application/json" \
  -d '{"messages": [{"role": "user", "content": "What is France'\''s capital?"}], "chat_template": "llama3"}'
# → {"message": {"role":"assistant","content":"Paris."}, "session_id": "<uuid>"}

# Turn 2 — send only the new message; proxy reconstructs full history from the session
curl -X POST http://localhost:8000/chat \
  -H "Content-Type: application/json" \
  -d '{"messages": [{"role": "user", "content": "What language do they speak?"}], "session_id": "68b02bbf-e4e8-43a3-b255-bdecf7407847"}'
# → {"message": {"role":"assistant","content":"French."}, "session_id": "<same uuid>"}


curl -X POST http://localhost:8000/chat \
  -H "Content-Type: application/json" \
  -d '{"messages": [{"role": "user", "content": "What kind of government do they have?"}], "session_id": "68b02bbf-e4e8-43a3-b255-bdecf7407847"}'
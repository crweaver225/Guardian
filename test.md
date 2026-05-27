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

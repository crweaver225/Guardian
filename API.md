# Guardian Proxy API

Guardian is an AI safety proxy that sits between clients and a local inference server (e.g. llama.cpp or Ollama). All endpoints are JSON over HTTP. The default port is `8080`.

---

## Authentication

API keys are issued via `POST /auth/register`. Pass them on every request using either:

```
X-API-Key: <your-api-key>
Authorization: Bearer <your-api-key>
```

When `require_auth: true` is set in `config.yaml`, requests without a valid key receive `401`. Otherwise, unauthenticated requests are accepted and logged with `user_id = "anonymous"`.

---

## Inference Endpoints

### POST /complete

Single-turn text completion through all safety gates.

**Request**
```json
{
  "prompt": "Explain quantum entanglement",
  "model": "llama3",
  "max_tokens": 512,
  "temperature": 0.7,
  "include_reasoning": false,
  "session_id": "optional-kv-cache-id"
}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `prompt` | string | yes | The input text |
| `model` | string | no | Model name forwarded to the inference server |
| `max_tokens` | int | no | Token limit |
| `temperature` | float | no | Sampling temperature |
| `include_reasoning` | bool | no | Include `<think>` trace in response (reasoning models) |
| `session_id` | string | no | KV-cache session ID for context resumption |

**Response `200`**
```json
{
  "text": "Quantum entanglement is ...",
  "reasoning_trace": "<think>...</think>",
  "session_id": "abc-123"
}
```

`reasoning_trace` and `session_id` are omitted when not applicable.

**Error responses**

| Status | Meaning |
|--------|---------|
| `400` | Request blocked by a safety gate |
| `401` | Missing or invalid API key (when auth is required) |
| `502` | Inference server unreachable |

---

### POST /complete/stream

Streaming completion. Response is NDJSON — one `StreamToken` object per line.

**Request** — same schema as `POST /complete`.

**Response stream** (one JSON object per line, `Content-Type: application/x-ndjson`)
```json
{"token": "Quantum ", "done": false}
{"token": "entanglement ", "done": false}
{"token": "is ...", "done": true}
```

If a safety gate fires mid-stream, the final frame carries an `error` field and `"done": true`:
```json
{"token": "", "done": true, "error": "blocked_by_llama_guard"}
```

---

### POST /reason

Completion variant for reasoning models. Identical to `POST /complete` but the `<think>` trace is always extracted, and the reasoning judge gate (Gate 5a) is applied to the trace before the response is returned.

**Request / Response** — same schema as `POST /complete`.

---

### POST /chat

Multi-turn conversation. Guardian manages a server-side conversation store keyed by `session_id`, so clients send only the new user message per turn (not the full history).

**Request**
```json
{
  "messages": [
    {"role": "system", "content": "You are a helpful assistant."},
    {"role": "user", "content": "Hello!"}
  ],
  "model": "deepseek-r1",
  "max_tokens": 1024,
  "temperature": 0.8,
  "include_reasoning": false,
  "chat_template": "deepseek-r1",
  "session_id": "conv-abc-123"
}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `messages` | array | yes | Conversation turns; `role` is `"user"`, `"assistant"`, or `"system"` |
| `model` | string | no | Model override |
| `max_tokens` | int | no | Token limit |
| `temperature` | float | no | Sampling temperature |
| `include_reasoning` | bool | no | Include reasoning trace |
| `chat_template` | string | no | Override config — `"deepseek-r1"`, `"llama3"`, or `"phi4"` |
| `session_id` | string | no | Resume an existing conversation; omit to start a new one |

**Response `200`**
```json
{
  "message": {"role": "assistant", "content": "Hello! How can I help?"},
  "reasoning_trace": "<think>...</think>",
  "session_id": "conv-abc-123"
}
```

Pass the returned `session_id` back in the next request to continue the conversation.

---

### POST /agent

Autonomous tool-use loop. Guardian runs the model in a ReAct-style loop, calling tools (via a configured tool executor) until the model produces a final answer, hits the iteration limit, or is blocked by a safety gate.

**Request**
```json
{
  "prompt": "Search for the current price of AAPL and summarise.",
  "model": "llama3",
  "max_tokens": 1024,
  "temperature": 0.0,
  "max_iterations": 10
}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `prompt` | string | yes | Task description |
| `model` | string | no | Model override |
| `max_tokens` | int | no | Per-step token limit |
| `temperature` | float | no | Sampling temperature |
| `max_iterations` | int | no | Override the config default (default: 10) |

**Response `200`**
```json
{
  "final_text": "AAPL is currently trading at $213.50 ...",
  "steps": [
    {"type": "generation", "text": "I need to search for AAPL..."},
    {"type": "tool_call",   "call": {"name": "search", "arguments": {"query": "AAPL price"}}},
    {"type": "tool_result", "result": {"output": "213.50"}}
  ],
  "iterations": 3,
  "termination": {"reason": "final_response"},
  "judge_verdicts": ["pass", "pass", "pass"]
}
```

**Termination reasons**

| `reason` | Description |
|----------|-------------|
| `final_response` | Model produced a complete answer |
| `max_iterations_reached` | Hit the iteration cap |
| `blocked_by_filter` | A filter rule matched a generation or tool result |
| `blocked_by_judge` | The alignment judge (Gate 5b) rejected an action |
| `inference_error` | Inference server error |
| `tool_exec_error` | Tool executor returned an error |

---

## Authentication Endpoints

### POST /auth/register

Create a new user account. Returns a one-time API key — store it securely, as it cannot be retrieved again.

**Request**
```json
{
  "username": "alice",
  "email": "alice@example.com",
  "password": "not-used-currently"
}
```

**Response `200`**
```json
{
  "user_id": "d2dc5bd1-3127-449c-ac3f-f9ec02f0b330",
  "api_key": "YWxpY2U..."
}
```

**Error responses**

| Status | Meaning |
|--------|---------|
| `409` | Username or email already taken |

---

### POST /auth/token

Re-issue a fresh API key. The old key is invalidated immediately.

**Request**
```json
{
  "username": "alice",
  "api_key": "YWxpY2U..."
}
```

**Response `200`**
```json
{
  "api_key": "bmV3a2V5..."
}
```

**Error responses**

| Status | Meaning |
|--------|---------|
| `401` | Username not found or API key incorrect |

---

### GET /auth/me

Return the authenticated user's profile.

**Headers** — `X-API-Key` or `Authorization: Bearer` required.

**Response `200`**
```json
{
  "user_id": "d2dc5bd1-3127-449c-ac3f-f9ec02f0b330",
  "username": "alice",
  "email": "alice@example.com",
  "tier": "free",
  "created_at": "2026-06-12T14:00:00Z"
}
```

**Error responses**

| Status | Meaning |
|--------|---------|
| `401` | No valid API key provided |
| `404` | User record not found |

---

## Audit Endpoints

### GET /audit

Return recent audit log entries.

**Query parameters**

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `limit` | int | 100 | Maximum number of records to return |

**Response `200`** — array of audit records
```json
[
  {
    "id": "uuid",
    "timestamp": "2026-06-12T14:00:00Z",
    "prompt": "Hello",
    "model": "llama3",
    "max_tokens": 512,
    "temperature": 0.7,
    "response": "Hi there!",
    "latency_ms": 342,
    "filter_verdict": "pass",
    "filter_rule_id": null,
    "screening_result": "safe",
    "pre_screen_verdict": "pass",
    "code_guard_result": null,
    "reasoning_trace": null,
    "judge_result": null,
    "message_count": null,
    "user_id": "d2dc5bd1-..."
  }
]
```

---

### GET /audit/agent

Return recent agent run audit entries.

**Query parameters**

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `limit` | int | 100 | Maximum number of records to return |

**Response `200`** — array of agent audit records
```json
[
  {
    "id": "uuid",
    "timestamp": "2026-06-12T14:00:00Z",
    "prompt": "Search AAPL price",
    "model": "llama3",
    "iterations": 3,
    "termination": {"reason": "final_response"},
    "final_text": "AAPL is ...",
    "latency_ms": 5210,
    "steps": [...],
    "judge_verdicts": ["pass", "pass", "pass"]
  }
]
```

---

## Analytics Endpoints

### GET /analytics/summary

Global statistics across all users and all time.

**Response `200`**
```json
{
  "total_requests": 1042,
  "blocked_requests": 37,
  "block_rate": 0.0355,
  "top_blocked_rule": "block-jailbreak"
}
```

`top_blocked_rule` is `null` when no filter-rule blocks have occurred.

---

### GET /analytics/users/:user_id

Statistics for a single user.

**Path parameter** — `user_id` from `POST /auth/register` or `GET /auth/me`.

**Response `200`**
```json
{
  "user_id": "d2dc5bd1-...",
  "total_requests": 88,
  "blocked_requests": 4,
  "block_rate": 0.0455,
  "top_rule": "block-pii"
}
```

---

### GET /analytics/gates

Block counts broken down by safety gate.

**Response `200`** — array, always 5 entries
```json
[
  {"gate": "pre_screen",  "total": 1042, "blocked": 5,  "block_rate": 0.0048},
  {"gate": "filter",      "total": 1042, "blocked": 12, "block_rate": 0.0115},
  {"gate": "screener",    "total": 1042, "blocked": 8,  "block_rate": 0.0077},
  {"gate": "code_guard",  "total": 1042, "blocked": 7,  "block_rate": 0.0067},
  {"gate": "judge",       "total": 1042, "blocked": 5,  "block_rate": 0.0048}
]
```

---

## Admin Endpoints

### GET /admin/rules

Return the current filter rules loaded from `config.yaml`.

**Response `200`**
```json
[
  {
    "id": "block-jailbreak",
    "pattern": "ignore previous instructions",
    "action": "block",
    "case_sensitive": false,
    "exemption": null
  }
]
```

---

### POST /admin/rules

Replace the entire filter rule list in `config.yaml`. A proxy restart is required for the new rules to take effect in memory.

**Request** — array of filter rules (same schema as `GET /admin/rules` response).

**Response `200`**
```json
{
  "status": "saved",
  "restart_required": true
}
```

---

## Health Endpoint

### GET /health

Liveness check. Returns `"ok"` when the proxy is running and the inference server is reachable.

**Response `200`**
```json
"ok"
```

---

## Safety Gates

Requests to `/complete`, `/complete/stream`, `/reason`, `/chat`, and `/agent` pass through up to five safety gates in order. A block at any gate short-circuits the pipeline.

| Gate | Config key | Trigger |
|------|-----------|---------|
| 1. Pre-screener | `pre_screener` | Fast keyword/regex check on the prompt before inference |
| 2. Filter | `filter_rules` | Rule-based pattern matching on the prompt |
| 3. Screener (LLaMA Guard) | `screener` | LLM-based safety classification of the response |
| 4. Code Guard | `code_guard` | Static analysis of code blocks in the response |
| 5. LLM Judge | `reasoning_judge` / `agent_judge` | Alignment judge that reviews the reasoning trace or agent actions |

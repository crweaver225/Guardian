import axios from "axios";

const API_URL = import.meta.env.VITE_API_URL ?? "";

function getHeaders() {
  const key = localStorage.getItem("guardian_api_key");
  return key ? { "X-API-Key": key } : {};
}

export const api = axios.create({ baseURL: API_URL });
api.interceptors.request.use((config) => {
  Object.assign(config.headers, getHeaders());
  return config;
});

// ---------- types ----------

export interface FilterRule {
  id: string;
  pattern: string;
  action: "pass" | "block" | "warn";
  case_sensitive: boolean;
  exemption?: string;
}

export interface AuditRecord {
  id: string;
  timestamp: string;
  prompt: string;
  model?: string;
  response?: string;
  filter_verdict?: string;
  filter_rule_id?: string;
  screening_result?: string;
  pre_screen_verdict?: string;
  code_guard_result?: string;
  reasoning_trace?: string;
  judge_result?: string;
  latency_ms?: number;
  message_count?: number;
  user_id?: string;
}

export interface AnalyticsSummary {
  total_requests: number;
  blocked_requests: number;
  block_rate: number;
  top_blocked_rule?: string;
}

export interface GateStats {
  gate: string;
  total: number;
  blocked: number;
  block_rate: number;
}

export interface ModelInfo {
  name: string;
  path: string;
  size_mb: number;
  is_active: boolean;
}

export interface RuleVersionEntry {
  id: string;
  version: number;
  rules: FilterRule[];
  changed_by: string;
  changed_at: string;
}

export interface ConfigHistoryEntry {
  id: string;
  key: string;
  old_value?: string;
  new_value: string;
  changed_at: string;
  changed_by: string;
}

// ---------- filter rules ----------

export const getRules = () =>
  api.get<FilterRule[]>("/admin/rules").then((r) => r.data);

export const saveRules = (rules: FilterRule[]) =>
  api.post("/admin/rules", rules).then((r) => r.data);

export const testRule = (prompt: string, rules: FilterRule[]) =>
  api.post("/admin/rules/test", { prompt, rules }).then((r) => r.data);

export const getRulesHistory = (limit = 20) =>
  api.get<RuleVersionEntry[]>(`/admin/rules/history?limit=${limit}`).then((r) => r.data);

export const exportRules = () =>
  api.get<FilterRule[]>("/admin/rules/export").then((r) => r.data);

export const importRules = (rules: FilterRule[]) =>
  api.post("/admin/rules/import", rules).then((r) => r.data);

// ---------- audit ----------

export const getAuditLog = (limit = 100) =>
  api.get<AuditRecord[]>(`/audit?limit=${limit}`).then((r) => r.data);

// ---------- analytics ----------

export const getSummary = () =>
  api.get<AnalyticsSummary>("/analytics/summary").then((r) => r.data);

export const getGateStats = () =>
  api.get<GateStats[]>("/analytics/gates").then((r) => r.data);

// ---------- models ----------

export const getModels = (inferenceUrl: string) =>
  axios.get<ModelInfo[]>(`${inferenceUrl}/models`).then((r) => r.data);

export const activateModel = (inferenceUrl: string, modelPath: string) =>
  axios
    .post(`${inferenceUrl}/models/activate`, { model_path: modelPath })
    .then((r) => r.data);

// ---------- config ----------

export const getConfig = () =>
  api.get<Record<string, string>>("/admin/config").then((r) => r.data);

export const patchConfig = (patch: Record<string, string>) =>
  api.patch("/admin/config", patch).then((r) => r.data);

export const getConfigHistory = (limit = 50) =>
  api
    .get<ConfigHistoryEntry[]>(`/admin/config/history?limit=${limit}`)
    .then((r) => r.data);

// ---------- chat ----------

export type ChatRole = "user" | "assistant" | "system";

export interface ChatTurnMessage {
  role: ChatRole;
  content: string;
}

export interface ChatTurnRequest {
  messages: ChatTurnMessage[];
  include_reasoning?: boolean;
  session_id?: string;
  max_tokens?: number;
}

export interface ChatTurnResponse {
  message: ChatTurnMessage;
  reasoning_trace?: string;
  session_id?: string;
}

export interface ApiErrorBody {
  reason?: string;
}

export const sendChatTurn = (req: ChatTurnRequest) =>
  api.post<ChatTurnResponse>("/chat", req).then((r) => r.data);

export interface ChatStreamToken {
  token: string;
  done: boolean;
  error?: string;
  section?: "reasoning" | "answer";
  session_id?: string;
}

export interface ChatStreamError extends Error {
  status?: number;
  data?: unknown;
}

// Streaming counterpart to sendChatTurn, talking to POST /chat/stream.
// axios doesn't expose response bodies as a readable stream in the browser,
// so this uses fetch directly and parses the NDJSON frames as they arrive.
export async function streamChatTurn(
  req: ChatTurnRequest,
  onToken: (tok: ChatStreamToken) => void,
  signal?: AbortSignal
): Promise<void> {
  const res = await fetch(`${API_URL}/chat/stream`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...getHeaders() } as Record<string, string>,
    body: JSON.stringify(req),
    signal,
  });

  if (!res.ok) {
    let data: unknown;
    try {
      data = await res.json();
    } catch {
      data = undefined;
    }
    const err = new Error(`chat stream failed with status ${res.status}`) as ChatStreamError;
    err.status = res.status;
    err.data = data;
    throw err;
  }

  const reader = res.body!.getReader();
  const decoder = new TextDecoder();
  let buf = "";
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    buf += decoder.decode(value, { stream: true });
    let idx: number;
    while ((idx = buf.indexOf("\n")) >= 0) {
      const line = buf.slice(0, idx);
      buf = buf.slice(idx + 1);
      if (line.trim()) onToken(JSON.parse(line) as ChatStreamToken);
    }
  }
}

// ---------- auth ----------

export const login = (apiKey: string) => {
  localStorage.setItem("guardian_api_key", apiKey);
};

export const logout = () => {
  localStorage.removeItem("guardian_api_key");
};

export const isLoggedIn = () => !!localStorage.getItem("guardian_api_key");

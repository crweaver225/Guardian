import { useEffect, useRef, useState } from "react";
import { isAxiosError } from "axios";
import { sendChatTurn, type ChatTurnMessage } from "../api";
import {
  appendMessage,
  createConversation,
  deleteConversation,
  excludeLastMessageFromContext,
  getActiveConversationId,
  getConversation,
  listConversations,
  setActiveConversationId,
  setSessionId,
  type Conversation,
  type StoredChatMessage,
} from "../lib/conversations";

function describeBlock(status: number | undefined, data: unknown): string {
  const body = (data ?? {}) as Record<string, unknown>;
  if (typeof body.rule_id === "string") {
    return `Blocked by filter rule \`${body.rule_id}\`${
      typeof body.explanation === "string" ? `: ${body.explanation}` : ""
    }`;
  }
  if (typeof body.reason === "string") {
    const pretty = body.reason.replace(/_/g, " ");
    const extra = [
      typeof body.category === "string" ? `category ${body.category}` : null,
      typeof body.finding === "string" ? `finding: ${body.finding}` : null,
    ]
      .filter(Boolean)
      .join(", ");
    return `Blocked — ${pretty}${extra ? ` (${extra})` : ""}`;
  }
  if (status === 503) return "Inference server is unavailable right now.";
  return "The request was blocked.";
}

function toApiMessages(messages: StoredChatMessage[]): ChatTurnMessage[] {
  return messages
    .filter((m) => !m.blocked && !m.excludeFromContext)
    .map((m) => ({ role: m.role, content: m.content }));
}

function MessageBubble({ message }: { message: StoredChatMessage }) {
  if (message.blocked) {
    return (
      <div className="flex justify-center">
        <div className="max-w-2xl text-xs text-red-300 bg-red-950 border border-red-800 rounded px-3 py-2">
          {message.content}
        </div>
      </div>
    );
  }

  const isUser = message.role === "user";
  return (
    <div className={`flex ${isUser ? "justify-end" : "justify-start"}`}>
      <div
        className={`max-w-2xl rounded-lg px-4 py-2 text-sm whitespace-pre-wrap break-words ${
          isUser
            ? "bg-indigo-600 text-white"
            : "bg-gray-800 text-gray-100 border border-gray-700"
        }`}
      >
        {message.reasoningTrace && (
          <details className="mb-2 text-xs text-gray-400">
            <summary className="cursor-pointer text-gray-400 hover:text-gray-200">
              Thinking
            </summary>
            <pre className="mt-1 whitespace-pre-wrap break-words text-gray-400">
              {message.reasoningTrace}
            </pre>
          </details>
        )}
        {message.content}
      </div>
    </div>
  );
}

export default function Chat() {
  const [conversations, setConversations] = useState<Conversation[]>([]);
  const [activeId, setActiveId] = useState<string | null>(null);
  const [input, setInput] = useState("");
  const [reasoning, setReasoning] = useState(false);
  const [sending, setSending] = useState(false);
  const [bannerError, setBannerError] = useState<string | null>(null);
  const bottomRef = useRef<HTMLDivElement>(null);

  function refreshConversations() {
    setConversations(listConversations());
  }

  useEffect(() => {
    const existing = listConversations();
    const savedActiveId = getActiveConversationId();
    const found = savedActiveId
      ? existing.find((c) => c.id === savedActiveId)
      : undefined;
    const active = found ?? existing[0] ?? createConversation();
    setConversations(listConversations());
    setActiveId(active.id);
    setActiveConversationId(active.id);
  }, []);

  useEffect(() => {
    bottomRef.current?.scrollIntoView({ behavior: "smooth" });
  }, [conversations, activeId]);

  const activeConversation = conversations.find((c) => c.id === activeId);

  function handleNewChat() {
    const conversation = createConversation();
    refreshConversations();
    setActiveId(conversation.id);
    setActiveConversationId(conversation.id);
    setBannerError(null);
  }

  function handleSelect(id: string) {
    setActiveId(id);
    setActiveConversationId(id);
    setBannerError(null);
  }

  function handleDelete(id: string, e: React.MouseEvent) {
    e.stopPropagation();
    deleteConversation(id);
    const remaining = listConversations();
    setConversations(remaining);
    if (activeId === id) {
      const next = remaining[0] ?? createConversation();
      setActiveId(next.id);
      setActiveConversationId(next.id);
      refreshConversations();
    }
  }

  async function handleSend() {
    const content = input.trim();
    if (!content || sending || !activeId) return;

    const before = getConversation(activeId);
    if (!before) return;

    setInput("");
    setBannerError(null);
    setSending(true);

    const isFirstTurn = !before.sessionId;
    const userMessage: StoredChatMessage = { role: "user", content };
    const afterUserAppend = appendMessage(activeId, userMessage);
    refreshConversations();

    const requestMessages = isFirstTurn
      ? toApiMessages(afterUserAppend?.messages ?? [userMessage])
      : [{ role: "user" as const, content }];

    try {
      const resp = await sendChatTurn({
        messages: requestMessages,
        include_reasoning: reasoning || undefined,
        session_id: before.sessionId ?? undefined,
        // The inference server defaults to 256 tokens when unset, which a
        // reasoning model's <think> trace alone can blow through, leaving
        // the response truncated with no closing tag (see
        // Proxy.ReasoningParser — an unclosed trace falls back to treating
        // the whole raw blob as the answer).
        max_tokens: reasoning ? 2048 : 1024,
      });
      appendMessage(activeId, {
        role: "assistant",
        content: resp.message.content,
        reasoningTrace: resp.reasoning_trace,
      });
      setSessionId(activeId, resp.session_id ?? null);
    } catch (err) {
      if (isAxiosError(err)) {
        const status = err.response?.status;
        if (status === 501) {
          setBannerError(
            "No chat_template configured — set one in the Config tab before chatting."
          );
        } else {
          // A gate block never establishes a session, so without a real
          // session_id the next turn would resend the full local history —
          // including this message — and get blocked again forever. Only
          // exclude on an actual gate block (403); a transient 503/network
          // failure isn't content-based and the message should still be
          // sent as context once a retry succeeds.
          if (status === 403) {
            excludeLastMessageFromContext(activeId);
          }
          appendMessage(activeId, {
            role: "system",
            content: describeBlock(status, err.response?.data),
            blocked: true,
          });
        }
      } else {
        appendMessage(activeId, {
          role: "system",
          content: "Network error — could not reach the proxy.",
          blocked: true,
        });
      }
    } finally {
      refreshConversations();
      setSending(false);
    }
  }

  function handleKeyDown(e: React.KeyboardEvent<HTMLTextAreaElement>) {
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      handleSend();
    }
  }

  return (
    <div className="flex h-[calc(100vh-8rem)] gap-4 max-w-7xl">
      <aside className="w-64 flex-shrink-0 flex flex-col gap-2">
        <button
          onClick={handleNewChat}
          className="w-full bg-indigo-600 hover:bg-indigo-500 text-white text-sm font-medium py-2 rounded transition-colors"
        >
          + New chat
        </button>
        <div className="flex-1 overflow-y-auto space-y-1">
          {conversations.map((c) => (
            <div
              key={c.id}
              onClick={() => handleSelect(c.id)}
              className={`group flex items-center justify-between px-3 py-2 rounded text-sm cursor-pointer transition-colors ${
                c.id === activeId
                  ? "bg-gray-800 text-white"
                  : "text-gray-400 hover:bg-gray-800/60 hover:text-gray-200"
              }`}
            >
              <span className="truncate">{c.title}</span>
              <button
                onClick={(e) => handleDelete(c.id, e)}
                className="opacity-0 group-hover:opacity-100 text-gray-500 hover:text-red-400 transition-opacity px-1"
                aria-label="Delete conversation"
              >
                ×
              </button>
            </div>
          ))}
        </div>
      </aside>

      <section className="flex-1 flex flex-col border border-gray-700 rounded-lg overflow-hidden">
        <header className="flex items-center justify-between px-4 py-3 border-b border-gray-700 bg-gray-900">
          <h1 className="text-sm font-medium text-gray-200 truncate">
            {activeConversation?.title ?? "Chat"}
          </h1>
          <label className="flex items-center gap-2 text-xs text-gray-400 cursor-pointer">
            <input
              type="checkbox"
              checked={reasoning}
              onChange={(e) => setReasoning(e.target.checked)}
              className="accent-indigo-500"
            />
            Show reasoning
          </label>
        </header>

        {bannerError && (
          <div className="px-4 py-2 bg-yellow-950 border-b border-yellow-800 text-yellow-300 text-xs">
            {bannerError}
          </div>
        )}

        <div className="flex-1 overflow-y-auto p-4 space-y-3 bg-gray-950">
          {(activeConversation?.messages.length ?? 0) === 0 && (
            <p className="text-center text-gray-600 text-sm mt-10">
              Send a message to start the conversation.
            </p>
          )}
          {activeConversation?.messages.map((m, i) => (
            <MessageBubble key={i} message={m} />
          ))}
          {sending && (
            <div className="flex justify-start">
              <div className="bg-gray-800 border border-gray-700 rounded-lg px-4 py-2 text-sm text-gray-500">
                …
              </div>
            </div>
          )}
          <div ref={bottomRef} />
        </div>

        <div className="border-t border-gray-700 bg-gray-900 p-3 flex gap-2">
          <textarea
            value={input}
            onChange={(e) => setInput(e.target.value)}
            onKeyDown={handleKeyDown}
            disabled={sending}
            placeholder="Message Guardian…"
            rows={1}
            className="flex-1 resize-none bg-gray-800 border border-gray-600 rounded px-3 py-2 text-sm text-white placeholder-gray-500 focus:outline-none focus:border-indigo-500 disabled:opacity-50"
          />
          <button
            onClick={handleSend}
            disabled={sending || !input.trim()}
            className="bg-indigo-600 hover:bg-indigo-500 disabled:opacity-50 disabled:hover:bg-indigo-600 text-white text-sm font-medium px-4 rounded transition-colors"
          >
            Send
          </button>
        </div>
      </section>
    </div>
  );
}

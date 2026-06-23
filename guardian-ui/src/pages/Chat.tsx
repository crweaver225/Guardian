import { useEffect, useRef, useState } from "react";
import {
  streamChatTurn,
  type ChatStreamError,
  type ChatStreamToken,
  type ChatTurnMessage,
} from "../api";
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
    .filter((m, i) => {
      if (m.blocked || m.excludeFromContext) return false;
      // Structural fallback for the same exclusion, independent of the
      // excludeFromContext flag: a user message immediately followed by a
      // blocked notice is the one that triggered it. This matters because
      // conversations persisted in localStorage before excludeFromContext
      // existed never got the flag backfilled — without this check, those
      // older threads would resend their original blocked message as
      // context forever and re-trigger the same gate on every later turn,
      // regardless of what the new message actually says.
      if (messages[i + 1]?.blocked) return false;
      return true;
    })
    .map((m) => ({ role: m.role, content: m.content }));
}

function ThinkingSection({ trace, open }: { trace: string; open?: boolean }) {
  return (
    <details className="mb-2 text-xs text-gray-400" open={open}>
      <summary className="cursor-pointer text-gray-400 hover:text-gray-200">
        Thinking
      </summary>
      <pre className="mt-1 whitespace-pre-wrap break-words text-gray-400">{trace}</pre>
    </details>
  );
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
        {message.reasoningTrace && <ThinkingSection trace={message.reasoningTrace} />}
        {message.content}
      </div>
    </div>
  );
}

// In-progress assistant reply, rendered token-by-token while a /chat/stream
// response is still arriving. The "Thinking" section is open by default
// while only reasoning tokens have arrived, and reverts to closed (matching
// the persisted MessageBubble) once answer tokens start streaming in.
function StreamingBubble({ draft }: { draft: { reasoning: string; answer: string } }) {
  const showPlaceholder = !draft.reasoning && !draft.answer;
  return (
    <div className="flex justify-start">
      <div className="max-w-2xl rounded-lg px-4 py-2 text-sm whitespace-pre-wrap break-words bg-gray-800 text-gray-100 border border-gray-700">
        {draft.reasoning && <ThinkingSection trace={draft.reasoning} open={!draft.answer} />}
        {showPlaceholder ? <span className="text-gray-500">…</span> : draft.answer}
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
  const [streamDraft, setStreamDraft] = useState<{ reasoning: string; answer: string } | null>(
    null
  );
  const bottomRef = useRef<HTMLDivElement>(null);

  // Mirrors `activeId` for use inside the streamChatTurn token callback,
  // which closes over the conversation it was sent for (`targetId`) but
  // needs the *live* active conversation to decide whether to update the
  // shared `streamDraft`/`sending` UI state — switching away mid-stream
  // must not let a stale callback paint into the conversation now in view.
  const activeIdRef = useRef<string | null>(null);
  activeIdRef.current = activeId;

  function refreshConversations() {
    setConversations(listConversations());
  }

  // Switching conversations while a stream is in flight leaves the
  // background fetch running (it still persists into localStorage when it
  // completes, gated by activeIdRef inside handleSend), but the shared
  // sending/streamDraft UI state belongs to whichever conversation is about
  // to become active, not the one being left.
  function resetSendingUi() {
    setSending(false);
    setStreamDraft(null);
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
  }, [conversations, activeId, streamDraft]);

  const activeConversation = conversations.find((c) => c.id === activeId);

  function handleNewChat() {
    resetSendingUi();
    const conversation = createConversation();
    refreshConversations();
    setActiveId(conversation.id);
    setActiveConversationId(conversation.id);
    setBannerError(null);
  }

  function handleSelect(id: string) {
    resetSendingUi();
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
      resetSendingUi();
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
    setStreamDraft({ reasoning: "", answer: "" });

    const isFirstTurn = !before.sessionId;
    const userMessage: StoredChatMessage = { role: "user", content };
    const afterUserAppend = appendMessage(activeId, userMessage);
    refreshConversations();

    const requestMessages = isFirstTurn
      ? toApiMessages(afterUserAppend?.messages ?? [userMessage])
      : [{ role: "user" as const, content }];

    // Captured once: the conversation this turn belongs to, regardless of
    // what the user navigates to while the response is still streaming in.
    const targetId = activeId;
    let reasoningBuf = "";
    let answerBuf = "";
    let sawAnswerToken = false;
    let finalSessionId: string | null = null;
    let truncationNotice = "";

    try {
      await streamChatTurn(
        {
          messages: requestMessages,
          include_reasoning: reasoning || undefined,
          session_id: before.sessionId ?? undefined,
          // The inference server defaults to 256 tokens when unset, which a
          // reasoning model's <think> trace alone can blow through, leaving
          // the response truncated with no closing tag (see
          // Proxy.ReasoningParser — an unclosed trace falls back to treating
          // the whole raw blob as the answer).
          max_tokens: reasoning ? 2048 : 1024,
        },
        (tok: ChatStreamToken) => {
          if (tok.section === "reasoning") {
            reasoningBuf += tok.token;
          } else {
            answerBuf += tok.token;
            if (tok.token) sawAnswerToken = true;
          }
          if (tok.done) {
            finalSessionId = tok.session_id ?? null;
            if (tok.error) {
              truncationNotice = `\n\n[Response truncated — blocked by ${tok.error.replace(
                /_/g,
                " "
              )}]`;
            }
          } else if (activeIdRef.current === targetId) {
            setStreamDraft({ reasoning: reasoningBuf, answer: answerBuf });
          }
        }
      );

      // Non-reasoning-model fallback: every token came back tagged
      // "reasoning" (or untagged) and none as "answer" — treat the whole
      // buffer as the answer, matching parseReasoning's non-streaming
      // behaviour when no </think> tag is ever seen.
      let finalAnswer = answerBuf;
      let finalReasoning: string | undefined = reasoningBuf || undefined;
      if (!sawAnswerToken && reasoningBuf) {
        finalAnswer = reasoningBuf;
        finalReasoning = undefined;
      }
      finalAnswer += truncationNotice;

      appendMessage(targetId, {
        role: "assistant",
        content: finalAnswer,
        reasoningTrace: finalReasoning,
      });
      setSessionId(targetId, finalSessionId);
    } catch (err) {
      const streamErr = err as ChatStreamError;
      const status = streamErr.status;
      if (status === 501) {
        setBannerError(
          "No chat_template configured — set one in the Config tab before chatting."
        );
      } else if (status !== undefined) {
        // A gate block never establishes a session, so without a real
        // session_id the next turn would resend the full local history —
        // including this message — and get blocked again forever. Only
        // exclude on an actual gate block (403); a transient 503/network
        // failure isn't content-based and the message should still be
        // sent as context once a retry succeeds.
        if (status === 403) {
          excludeLastMessageFromContext(targetId);
        }
        appendMessage(targetId, {
          role: "system",
          content: describeBlock(status, streamErr.data),
          blocked: true,
        });
      } else {
        appendMessage(targetId, {
          role: "system",
          content: "Network error — could not reach the proxy.",
          blocked: true,
        });
      }
    } finally {
      refreshConversations();
      if (activeIdRef.current === targetId) {
        setStreamDraft(null);
        setSending(false);
      }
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
          {streamDraft && <StreamingBubble draft={streamDraft} />}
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

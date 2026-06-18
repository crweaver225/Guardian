import { beforeEach, describe, expect, it } from "vitest";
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
} from "./conversations";

beforeEach(() => {
  localStorage.clear();
});

describe("conversations store", () => {
  it("creates a conversation with sensible defaults", () => {
    const c = createConversation();
    expect(c.title).toBe("New chat");
    expect(c.sessionId).toBeNull();
    expect(c.messages).toEqual([]);
  });

  it("lists conversations most-recently-updated first", () => {
    const a = createConversation();
    const b = createConversation();
    appendMessage(a.id, { role: "user", content: "hi again" });

    const list = listConversations();
    expect(list[0].id).toBe(a.id);
    expect(list[1].id).toBe(b.id);
  });

  it("derives the title from the first user message", () => {
    const c = createConversation();
    appendMessage(c.id, { role: "user", content: "what is the capital of France?" });
    expect(getConversation(c.id)?.title).toBe("what is the capital of France?");
  });

  it("truncates long first messages for the title", () => {
    const c = createConversation();
    const long = "x".repeat(80);
    appendMessage(c.id, { role: "user", content: long });
    const title = getConversation(c.id)!.title;
    expect(title.length).toBeLessThan(long.length);
    expect(title.endsWith("…")).toBe(true);
  });

  it("does not retitle on later messages", () => {
    const c = createConversation();
    appendMessage(c.id, { role: "user", content: "first" });
    appendMessage(c.id, { role: "assistant", content: "reply" });
    appendMessage(c.id, { role: "user", content: "second" });
    expect(getConversation(c.id)?.title).toBe("first");
  });

  it("round-trips the session id", () => {
    const c = createConversation();
    setSessionId(c.id, "sess-123");
    expect(getConversation(c.id)?.sessionId).toBe("sess-123");
  });

  it("deletes a conversation", () => {
    const c = createConversation();
    deleteConversation(c.id);
    expect(getConversation(c.id)).toBeUndefined();
  });

  it("clears the active id when the active conversation is deleted", () => {
    const c = createConversation();
    setActiveConversationId(c.id);
    deleteConversation(c.id);
    expect(getActiveConversationId()).toBeNull();
  });

  it("marks the most recently appended message as excluded from context", () => {
    const c = createConversation();
    appendMessage(c.id, { role: "user", content: "is this a burger king?" });
    excludeLastMessageFromContext(c.id);
    expect(getConversation(c.id)?.messages[0].excludeFromContext).toBe(true);
  });

  it("does not affect earlier messages when excluding the latest one", () => {
    const c = createConversation();
    appendMessage(c.id, { role: "user", content: "first" });
    appendMessage(c.id, { role: "assistant", content: "reply" });
    appendMessage(c.id, { role: "user", content: "blocked one" });
    excludeLastMessageFromContext(c.id);
    const msgs = getConversation(c.id)!.messages;
    expect(msgs[0].excludeFromContext).toBeUndefined();
    expect(msgs[1].excludeFromContext).toBeUndefined();
    expect(msgs[2].excludeFromContext).toBe(true);
  });
});

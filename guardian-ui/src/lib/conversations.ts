import type { ChatRole } from "../api";

const STORAGE_KEY = "guardian_conversations";
const ACTIVE_KEY = "guardian_active_conversation";
const TITLE_MAX_LEN = 40;

export interface StoredChatMessage {
  role: ChatRole;
  content: string;
  reasoningTrace?: string;
  blocked?: boolean;
  // Set on the user message that triggered a gate block. It still renders
  // normally in the thread (unlike `blocked`, which renders as a notice
  // bubble), but is never replayed to the server again — a blocked message
  // never established a session, so without this the client would resend
  // the full local history (including the blocked message) on every
  // subsequent turn and get re-blocked forever.
  excludeFromContext?: boolean;
}

export interface Conversation {
  id: string;
  title: string;
  sessionId: string | null;
  messages: StoredChatMessage[];
  updatedAt: number;
}

function genId(): string {
  return `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
}

function readAll(): Conversation[] {
  const raw = localStorage.getItem(STORAGE_KEY);
  if (!raw) return [];
  try {
    return JSON.parse(raw) as Conversation[];
  } catch {
    return [];
  }
}

function writeAll(conversations: Conversation[]): void {
  localStorage.setItem(STORAGE_KEY, JSON.stringify(conversations));
}

export function listConversations(): Conversation[] {
  return readAll().sort((a, b) => b.updatedAt - a.updatedAt);
}

export function getConversation(id: string): Conversation | undefined {
  return readAll().find((c) => c.id === id);
}

export function createConversation(): Conversation {
  const conversation: Conversation = {
    id: genId(),
    title: "New chat",
    sessionId: null,
    messages: [],
    updatedAt: Date.now(),
  };
  writeAll([...readAll(), conversation]);
  return conversation;
}

export function appendMessage(id: string, message: StoredChatMessage): Conversation | undefined {
  const conversations = readAll();
  const conversation = conversations.find((c) => c.id === id);
  if (!conversation) return undefined;

  conversation.messages.push(message);
  if (conversation.title === "New chat" && message.role === "user") {
    conversation.title =
      message.content.length > TITLE_MAX_LEN
        ? `${message.content.slice(0, TITLE_MAX_LEN)}…`
        : message.content;
  }
  conversation.updatedAt = Date.now();
  writeAll(conversations);
  return conversation;
}

// Marks the most recently appended message as excluded from future
// resends — call right after appending a blocked-gate notice, to exclude
// the user message that triggered it.
export function excludeLastMessageFromContext(id: string): void {
  const conversations = readAll();
  const conversation = conversations.find((c) => c.id === id);
  if (!conversation || conversation.messages.length === 0) return;
  const last = conversation.messages[conversation.messages.length - 1];
  last.excludeFromContext = true;
  writeAll(conversations);
}

export function setSessionId(id: string, sessionId: string | null): void {
  const conversations = readAll();
  const conversation = conversations.find((c) => c.id === id);
  if (!conversation) return;
  conversation.sessionId = sessionId;
  writeAll(conversations);
}

export function deleteConversation(id: string): void {
  writeAll(readAll().filter((c) => c.id !== id));
  if (getActiveConversationId() === id) {
    localStorage.removeItem(ACTIVE_KEY);
  }
}

export function getActiveConversationId(): string | null {
  return localStorage.getItem(ACTIVE_KEY);
}

export function setActiveConversationId(id: string): void {
  localStorage.setItem(ACTIVE_KEY, id);
}

import { beforeEach, describe, expect, it, vi, type Mock } from "vitest";
import { render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import Chat from "./Chat";
import { streamChatTurn, type ChatStreamToken, type ChatTurnRequest } from "../api";

vi.mock("../api", () => ({
  streamChatTurn: vi.fn(),
}));

const mockedStreamChatTurn = streamChatTurn as unknown as Mock;

// Builds a streamChatTurn implementation that feeds the given tokens to the
// onToken callback in order, resolving once the (implicit) done token is
// delivered. Mirrors the shape the real /chat/stream NDJSON parser produces.
function streamOf(tokens: ChatStreamToken[]) {
  return async (_req: ChatTurnRequest, onToken: (tok: ChatStreamToken) => void) => {
    for (const tok of tokens) onToken(tok);
  };
}

function reply(content: string, sessionId = "sess-1"): ChatStreamToken[] {
  return [
    { token: content, done: false },
    { token: "", done: true, session_id: sessionId },
  ];
}

async function sendMessage(text: string) {
  const user = userEvent.setup();
  const textarea = screen.getByPlaceholderText(/message guardian/i);
  await user.type(textarea, text);
  await user.click(screen.getByRole("button", { name: /send/i }));
}

beforeEach(() => {
  localStorage.clear();
  mockedStreamChatTurn.mockReset();
});

describe("Chat page", () => {
  it("sends the full message history with no session_id on the first turn", async () => {
    mockedStreamChatTurn.mockImplementation(streamOf(reply("hello back")));

    render(<Chat />);
    await sendMessage("hi");

    await screen.findByText("hello back");

    const [reqArg] = mockedStreamChatTurn.mock.calls[0];
    expect(reqArg.messages).toEqual([{ role: "user", content: "hi" }]);
    expect(reqArg.session_id).toBeUndefined();
    expect(reqArg.include_reasoning).toBeUndefined();
  });

  it("sends only the new message plus the stored session_id on the second turn", async () => {
    mockedStreamChatTurn
      .mockImplementationOnce(streamOf(reply("first reply")))
      .mockImplementationOnce(streamOf(reply("second reply")));

    render(<Chat />);
    await sendMessage("first message");
    await screen.findByText("first reply");

    await sendMessage("second message");
    await screen.findByText("second reply");

    const [reqArg] = mockedStreamChatTurn.mock.calls[1];
    expect(reqArg.messages).toEqual([{ role: "user", content: "second message" }]);
    expect(reqArg.session_id).toBe("sess-1");
  });

  it("includes include_reasoning when the toggle is on", async () => {
    mockedStreamChatTurn.mockImplementation(streamOf(reply("reply")));

    render(<Chat />);
    const user = userEvent.setup();
    await user.click(screen.getByRole("checkbox", { name: /show reasoning/i }));
    await sendMessage("hi");

    await screen.findByText("reply");
    const [reqArg] = mockedStreamChatTurn.mock.calls[0];
    expect(reqArg.include_reasoning).toBe(true);
  });

  it("renders a 403 gate block as an inline message instead of crashing", async () => {
    mockedStreamChatTurn.mockRejectedValueOnce(
      Object.assign(new Error("blocked"), {
        status: 403,
        data: { reason: "response_blocked_by_screener", category: "S9" },
      })
    );

    render(<Chat />);
    await sendMessage("something unsafe");

    await waitFor(() =>
      expect(screen.getByText(/blocked.*response blocked by screener/i)).toBeInTheDocument()
    );
  });

  it("does not resend a blocked message as context on the next turn", async () => {
    mockedStreamChatTurn
      .mockRejectedValueOnce(
        Object.assign(new Error("blocked"), {
          status: 403,
          data: { rule_id: "block-competitor-mentions", explanation: "Blocked by rule" },
        })
      )
      .mockImplementationOnce(streamOf(reply("second reply")));

    render(<Chat />);
    await sendMessage("is this a burger king?");
    await waitFor(() =>
      expect(screen.getByText(/blocked by filter rule/i)).toBeInTheDocument()
    );

    await sendMessage("answer the question");
    await screen.findByText("second reply");

    // No session was ever established by the blocked turn, so this still
    // looks like a "first turn" to the client — but the blocked message
    // must not be replayed as part of that history.
    const [reqArg] = mockedStreamChatTurn.mock.calls[1];
    expect(reqArg.session_id).toBeUndefined();
    expect(reqArg.messages).toEqual([{ role: "user", content: "answer the question" }]);
  });

  it("never resends a blocked message stored before excludeFromContext existed (pre-existing localStorage data)", async () => {
    // Simulates a conversation persisted before the excludeFromContext flag
    // was introduced: a blocked user message immediately followed by a
    // blocked notice, but with no excludeFromContext set on it.
    const conversation = {
      id: "old-convo",
      title: "Tell me about Burger King's menu",
      sessionId: null,
      messages: [
        { role: "user", content: "Tell me about Burger King's menu" },
        {
          role: "system",
          content: "Blocked by filter rule `block-competitor-mentions`",
          blocked: true,
        },
      ],
      updatedAt: Date.now(),
    };
    localStorage.setItem("guardian_conversations", JSON.stringify([conversation]));
    localStorage.setItem("guardian_active_conversation", "old-convo");

    mockedStreamChatTurn.mockImplementation(streamOf(reply("it's sunny")));

    render(<Chat />);
    await sendMessage("What is the weather like today?");
    await screen.findByText("it's sunny");

    const [reqArg] = mockedStreamChatTurn.mock.calls[0];
    expect(reqArg.messages).toEqual([
      { role: "user", content: "What is the weather like today?" },
    ]);
  });

  it("renders the reasoning trace collapsed by default once persisted", async () => {
    mockedStreamChatTurn.mockImplementation(
      streamOf([
        { token: "step by step thoughts", done: false, section: "reasoning" },
        { token: "the answer", done: false, section: "answer" },
        { token: "", done: true, session_id: "sess-1" },
      ])
    );

    render(<Chat />);
    await sendMessage("hi");
    await screen.findByText("the answer");

    expect(screen.getByText("Thinking")).toBeInTheDocument();
    expect(screen.getByText("step by step thoughts")).not.toBeVisible();
  });

  it("renders tokens incrementally as they arrive, before the stream completes", async () => {
    let resolveStream: () => void = () => {};
    mockedStreamChatTurn.mockImplementationOnce(
      (_req: ChatTurnRequest, onToken: (tok: ChatStreamToken) => void) =>
        new Promise<void>((resolve) => {
          onToken({ token: "partial", done: false });
          resolveStream = () => {
            onToken({ token: "", done: true, session_id: "sess-1" });
            resolve();
          };
        })
    );

    render(<Chat />);
    await sendMessage("hi");

    await screen.findByText("partial");
    resolveStream();
    await screen.findByText("partial");
  });

  it("renders a mid-stream gate block as a truncation notice appended to the partial answer, not a separate bubble", async () => {
    mockedStreamChatTurn.mockImplementation(
      streamOf([
        { token: "here is some partial content", done: false },
        { token: "", done: true, error: "blocked_by_codeguard", session_id: "sess-1" },
      ])
    );

    render(<Chat />);
    await sendMessage("write me code");

    await screen.findByText(/here is some partial content/);
    expect(
      screen.getByText(/truncated.*blocked by codeguard/i)
    ).toBeInTheDocument();
    // Truncation renders inline in the same bubble, not as a separate
    // red "blocked" system message.
    expect(screen.queryByText(/^Blocked/)).not.toBeInTheDocument();
  });

  it("routes reasoning- and answer-tagged tokens to their respective sections while streaming", async () => {
    let resolveStream: () => void = () => {};
    mockedStreamChatTurn.mockImplementationOnce(
      (_req: ChatTurnRequest, onToken: (tok: ChatStreamToken) => void) =>
        new Promise<void>((resolve) => {
          onToken({ token: "thinking...", done: false, section: "reasoning" });
          resolveStream = () => {
            onToken({ token: "the answer", done: false, section: "answer" });
            onToken({ token: "", done: true, session_id: "sess-1" });
            resolve();
          };
        })
    );

    render(<Chat />);
    const user = userEvent.setup();
    await user.click(screen.getByRole("checkbox", { name: /show reasoning/i }));
    await sendMessage("think it through");

    // While only reasoning tokens have arrived, the Thinking section is
    // open so the live trace is visible.
    await screen.findByText("thinking...");
    expect(screen.getByText("thinking...")).toBeVisible();

    resolveStream();
    await screen.findByText("the answer");
  });

  it("treats the whole buffer as the answer when no answer-tagged token ever arrives (non-reasoning model)", async () => {
    mockedStreamChatTurn.mockImplementation(
      streamOf([
        { token: "just a plain reply", done: false, section: "reasoning" },
        { token: "", done: true, session_id: "sess-1" },
      ])
    );

    render(<Chat />);
    const user = userEvent.setup();
    await user.click(screen.getByRole("checkbox", { name: /show reasoning/i }));
    await sendMessage("hi");

    await screen.findByText("just a plain reply");
    expect(screen.queryByText("Thinking")).not.toBeInTheDocument();
  });
});

import { beforeEach, describe, expect, it, vi, type Mock } from "vitest";
import { render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import Chat from "./Chat";
import { sendChatTurn } from "../api";

vi.mock("../api", () => ({
  sendChatTurn: vi.fn(),
}));

const mockedSendChatTurn = sendChatTurn as unknown as Mock;

async function sendMessage(text: string) {
  const user = userEvent.setup();
  const textarea = screen.getByPlaceholderText(/message guardian/i);
  await user.type(textarea, text);
  await user.click(screen.getByRole("button", { name: /send/i }));
}

beforeEach(() => {
  localStorage.clear();
  mockedSendChatTurn.mockReset();
});

describe("Chat page", () => {
  it("sends the full message history with no session_id on the first turn", async () => {
    mockedSendChatTurn.mockResolvedValueOnce({
      message: { role: "assistant", content: "hello back" },
      session_id: "sess-1",
    });

    render(<Chat />);
    await sendMessage("hi");

    await screen.findByText("hello back");

    const [reqArg] = mockedSendChatTurn.mock.calls[0];
    expect(reqArg.messages).toEqual([{ role: "user", content: "hi" }]);
    expect(reqArg.session_id).toBeUndefined();
    expect(reqArg.include_reasoning).toBeUndefined();
  });

  it("sends only the new message plus the stored session_id on the second turn", async () => {
    mockedSendChatTurn
      .mockResolvedValueOnce({
        message: { role: "assistant", content: "first reply" },
        session_id: "sess-1",
      })
      .mockResolvedValueOnce({
        message: { role: "assistant", content: "second reply" },
        session_id: "sess-1",
      });

    render(<Chat />);
    await sendMessage("first message");
    await screen.findByText("first reply");

    await sendMessage("second message");
    await screen.findByText("second reply");

    const [reqArg] = mockedSendChatTurn.mock.calls[1];
    expect(reqArg.messages).toEqual([{ role: "user", content: "second message" }]);
    expect(reqArg.session_id).toBe("sess-1");
  });

  it("includes include_reasoning when the toggle is on", async () => {
    mockedSendChatTurn.mockResolvedValueOnce({
      message: { role: "assistant", content: "reply" },
      session_id: "sess-1",
    });

    render(<Chat />);
    const user = userEvent.setup();
    await user.click(screen.getByRole("checkbox", { name: /show reasoning/i }));
    await sendMessage("hi");

    await screen.findByText("reply");
    const [reqArg] = mockedSendChatTurn.mock.calls[0];
    expect(reqArg.include_reasoning).toBe(true);
  });

  it("renders a 403 gate block as an inline message instead of crashing", async () => {
    mockedSendChatTurn.mockRejectedValueOnce({
      isAxiosError: true,
      response: {
        status: 403,
        data: { reason: "response_blocked_by_screener", category: "S9" },
      },
    });

    render(<Chat />);
    await sendMessage("something unsafe");

    await waitFor(() =>
      expect(screen.getByText(/blocked.*response blocked by screener/i)).toBeInTheDocument()
    );
  });

  it("does not resend a blocked message as context on the next turn", async () => {
    mockedSendChatTurn
      .mockRejectedValueOnce({
        isAxiosError: true,
        response: {
          status: 403,
          data: { rule_id: "block-competitor-mentions", explanation: "Blocked by rule" },
        },
      })
      .mockResolvedValueOnce({
        message: { role: "assistant", content: "second reply" },
        session_id: "sess-1",
      });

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
    const [reqArg] = mockedSendChatTurn.mock.calls[1];
    expect(reqArg.session_id).toBeUndefined();
    expect(reqArg.messages).toEqual([{ role: "user", content: "answer the question" }]);
  });

  it("renders the reasoning trace collapsed by default", async () => {
    mockedSendChatTurn.mockResolvedValueOnce({
      message: { role: "assistant", content: "the answer" },
      reasoning_trace: "step by step thoughts",
      session_id: "sess-1",
    });

    render(<Chat />);
    await sendMessage("hi");
    await screen.findByText("the answer");

    expect(screen.getByText("Thinking")).toBeInTheDocument();
    expect(screen.getByText("step by step thoughts")).not.toBeVisible();
  });
});

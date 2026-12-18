// @vitest-environment jsdom
import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { Message } from "@/types";
import { MessageBubble } from "./message-bubble";

vi.mock("next-intl", () => ({ useTranslations: () => (key: string) => key }));

const base: Message = {
  id: "msg-1", conversation_id: "conv-1", sender_type: "customer",
  content_type: "interactive", content_text: "Permiso de llamada concedido automáticamente",
  status: "delivered", created_at: "2026-12-13T04:00:00Z",
};

afterEach(cleanup);

describe("MessageBubble call permission notice", () => {
  it("renders the notice instead of a button reply", () => {
    render(<MessageBubble message={{ ...base, interactive_reply_id: "call_permission:automatic" }} />);
    expect(screen.getByText("callPermission.automatic")).toBeTruthy();
    expect(screen.queryByText("buttonReply")).toBeNull();
  });

  it("keeps a real button tap as a button reply", () => {
    render(<MessageBubble message={{ ...base, content_text: "Sí", interactive_reply_id: "opt_yes" }} />);
    expect(screen.getByText("buttonReply")).toBeTruthy();
    expect(screen.getByText("Sí")).toBeTruthy();
  });
});

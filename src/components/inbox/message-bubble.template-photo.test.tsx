// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Message } from "@/types";
import { MessageBubble } from "./message-bubble";

vi.mock("next-intl", () => ({ useTranslations: () => (key: string) => key }));
vi.mock("./message-media", () => ({
  MediaImageBubble: ({ message, onOpen }: { message: Message; onOpen?: () => void }) => (
    onOpen
      ? <button type="button" onClick={onOpen}><img alt="header photo" src={message.media_url} /></button>
      : <img alt="header photo" src={message.media_url} />
  ),
  MediaAudioBubble: () => null,
  MediaDocumentBubble: () => null,
  MediaUnavailable: () => null,
  MediaVideoBubble: () => null,
}));
vi.mock("@/components/ui/tooltip", () => ({
  Tooltip: ({ children }: { children: React.ReactNode }) => <>{children}</>,
  TooltipTrigger: ({ children }: { children: React.ReactNode }) => <>{children}</>,
  TooltipContent: () => null,
}));

const root = "https://storage.test/storage/v1/object/public/chat-media/account-a/";
const photo = root + "template-headers/1700000000000-evidence.jpg";
const base: Message = {
  id: "msg-1", conversation_id: "conv-1", sender_type: "agent",
  content_type: "template", content_text: "Adjuntamos la fotografía de evidencia.",
  template_name: "foto_derivacion_pedido", status: "sent",
  created_at: "2026-12-13T04:00:00Z",
};

beforeEach(() => vi.stubEnv("NEXT_PUBLIC_SUPABASE_URL", "https://storage.test"));
afterEach(() => { cleanup(); vi.unstubAllEnvs(); });

describe("MessageBubble template header photo", () => {
  it.each(["sending", "sent", "delivered", "read"] as const)("renders the same photo and body in status %s", (status) => {
    render(<MessageBubble message={{ ...base, status, media_url: photo }} />);
    expect(screen.getByAltText("header photo")).toHaveAttribute("src", photo);
    expect(screen.getByText(base.content_text!)).toBeTruthy();
    expect(screen.getByText("template")).toBeTruthy();
  });

  it("opens the existing viewer using the template message id", () => {
    const onOpenMedia = vi.fn();
    render(<MessageBubble message={{ ...base, media_url: photo }} onOpenMedia={onOpenMedia} />);
    fireEvent.click(screen.getByAltText("header photo"));
    expect(onOpenMedia).toHaveBeenCalledExactlyOnceWith(base.id);
  });

  it("renders an uploaded image without an ordinary filename extension", () => {
    render(<MessageBubble message={{ ...base, media_url: root + "template-headers/1700000000000-photo.bin" }} />);
    expect(screen.getByAltText("header photo")).toBeTruthy();
  });

  it("accepts a previously persisted JPG in the same bucket", () => {
    render(<MessageBubble message={{ ...base, media_url: root + "old.jpg" }} />);
    expect(screen.getByAltText("header photo")).toBeTruthy();
  });

  it.each([undefined, root + "document.pdf", root + "video.mp4", "https://foreign.test/storage/v1/object/public/chat-media/account-a/a.jpg"])("preserves text-only rendering for %s", (media_url) => {
    render(<MessageBubble message={{ ...base, media_url }} />);
    expect(screen.queryByAltText("header photo")).toBeNull();
    expect(screen.getByText(base.content_text!)).toBeTruthy();
  });
});

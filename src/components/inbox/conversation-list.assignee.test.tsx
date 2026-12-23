// @vitest-environment jsdom
import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { render, screen, cleanup, fireEvent, waitFor } from "@testing-library/react";
import { useState } from "react";

import { ConversationList } from "./conversation-list";
import type { Conversation } from "@/types";

vi.mock("next-intl", () => ({ useTranslations: () => (key: string) => key, useLocale: () => "en" }));

const h = vi.hoisted(() => ({
  rows: [] as unknown[],
  sources: [] as string[],
  filters: [] as [string, unknown][],
}));

vi.mock("@/lib/supabase/client", () => ({
  createClient: () => {
    const builder = (source: string) => {
      const b: Record<string, unknown> = {};
      for (const m of ["select", "in", "not", "gt", "order", "or", "ilike", "abortSignal"]) b[m] = () => b;
      b.eq = (column: string, value: unknown) => (source === "conversation_routing" || h.filters.push([column, value]), b);
      b.is = (column: string, value: unknown) => (h.filters.push([column, value]), b);
      b.range = () => Promise.resolve({ data: [], error: null });
      b.then = (resolve: (v: unknown) => unknown) => resolve({ data: source === "conversations" || source === "unassigned" ? h.rows : [], error: null });
      return b;
    };
    return {
      rpc: (name: string) => {
        if (name === "inbox_assignees") {
          return Promise.resolve({ data: [
            { user_id: "u1", full_name: "Ana Ventas", eligible: true },
            { user_id: "u2", full_name: "Luis Almacen", eligible: false },
          ], error: null });
        }
        if (name === "inbox_unassigned_conversations") { h.sources.push("unassigned"); return builder("unassigned"); }
        return { abortSignal: () => Promise.resolve({ data: false, error: null }) };
      },
      from: (table: string) => {
        if (table === "conversations") h.sources.push("conversations");
        return builder(table);
      },
    };
  },
}));

const row = (id: string, name: string, assignee: string | null) => ({
  id, account_id: "a1", user_id: "owner", contact_id: `c-${id}`, status: "open", unread_count: 0,
  last_message_at: "2026-01-01T00:00:00Z", created_at: "2026-01-01T00:00:00Z", updated_at: "2026-01-01T00:00:00Z",
  assigned_agent_id: assignee,
  contact: { id: `c-${id}`, name, phone: "1", blocked: false, contact_tags: [] },
});

function Harness({ role }: { role: "supervisor" | "logistics" }) {
  const [conversations, setConversations] = useState<Conversation[]>([]);
  return (
    <ConversationList accountId="a1" activeConversationId={null} onSelect={() => {}} conversations={conversations}
      onConversationsLoaded={setConversations} operationalRole={role} />
  );
}

beforeEach(() => {
  h.rows = [row("1", "Cliente Ana", "u1"), row("2", "Cliente libre", null)];
  h.sources = [];
  h.filters = [];
});
afterEach(cleanup);

async function choose(label: string) {
  fireEvent.click(await screen.findByRole("button", { name: "bySeller" }));
  fireEvent.click(await screen.findByRole("menuitem", { name: label }));
}

describe("Inbox assignee", () => {
  it("labels the owner and offers only eligible sellers", async () => {
    render(<Harness role="supervisor" />);
    expect(await screen.findByText("Ana")).toBeTruthy();
    fireEvent.click(await screen.findByRole("button", { name: "bySeller" }));
    expect(await screen.findByRole("menuitem", { name: "Ana Ventas" })).toBeTruthy();
    expect(screen.queryByRole("menuitem", { name: "Luis Almacen" })).toBeNull();
  });

  it("filters by seller in the database query", async () => {
    render(<Harness role="supervisor" />);
    await choose("Ana Ventas");
    await waitFor(() => expect(h.filters).toContainEqual(["assigned_agent_id", "u1"]));
    await waitFor(() => expect(screen.queryByText("Cliente libre")).toBeNull());
    expect(screen.getByText("Cliente Ana")).toBeTruthy();
  });

  it("asks the unassigned function, which leaves the logistics stage out", async () => {
    render(<Harness role="supervisor" />);
    await choose("unassigned");
    await waitFor(() => expect(h.sources).toContain("unassigned"));
    await waitFor(() => expect(screen.queryByText("Cliente Ana")).toBeNull());
    expect(screen.getByText("Cliente libre")).toBeTruthy();
  });

  it("shows logistics neither the filter nor the label", async () => {
    render(<Harness role="logistics" />);
    expect(await screen.findByText("Cliente Ana")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "bySeller" })).toBeNull();
    expect(screen.queryByText("Ana")).toBeNull();
  });
});

"use client";

import { useEffect, useState } from "react";
import { createClient } from "@/lib/supabase/client";

export interface InboxAssignee {
  user_id: string;
  full_name: string | null;
  /** Can own a chat; the database decides (inbox_assignees). */
  eligible: boolean;
}

const NONE: InboxAssignee[] = [];

/** Members of the account for the assignee filter, labels and picker. Empty while unknown or unavailable: callers keep their old behaviour. */
export function useInboxAssignees(accountId: string | null): InboxAssignee[] {
  const [loaded, setLoaded] = useState<{ accountId: string; rows: InboxAssignee[] } | null>(null);
  useEffect(() => {
    if (!accountId) return;
    let cancelled = false;
    void (async () => {
      try {
        const response = await createClient().rpc("inbox_assignees", { p_account: accountId });
        const rows: unknown = response?.data;
        if (!cancelled && Array.isArray(rows)) setLoaded({ accountId, rows: rows as InboxAssignee[] });
      } catch {
        // Without the roster there is no filter and no label; the Inbox works as before.
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [accountId]);
  return loaded && loaded.accountId === accountId ? loaded.rows : NONE;
}

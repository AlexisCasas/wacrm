"use client";

import { useEffect, useState } from "react";

import { useAuth } from "@/hooks/use-auth";

/**
 * Whether the CURRENT user sees "Auditoría logística". Fail-closed like useConfirmedOrdersAccess: false for any error or non-yes answer, null
 * while unknown, and an answer is never reused for another account or user. The endpoints enforce the same rules again.
 */
export function useIncidentsInboxAccess(): boolean | null {
  const { user, accountId } = useAuth();
  const key = user?.id && accountId ? `${accountId}:${user.id}` : null;
  const [answer, setAnswer] = useState<{ key: string; allowed: boolean } | null>(null);

  useEffect(() => {
    if (!key) return;
    let cancelled = false;
    void (async () => {
      let allowed = false;
      try {
        const res = await fetch("/api/orders/incidents/access", { cache: "no-store" });
        if (res.ok) allowed = ((await res.json()) as { inbox?: unknown }).inbox === true;
      } catch {
        allowed = false;
      }
      if (!cancelled) setAnswer({ key, allowed });
    })();
    return () => {
      cancelled = true;
    };
  }, [key]);

  return key && answer?.key === key ? answer.allowed : null;
}

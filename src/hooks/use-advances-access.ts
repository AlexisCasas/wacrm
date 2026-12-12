"use client";

import { useEffect, useState } from "react";

import { useAuth } from "@/hooks/use-auth";

/** Whether to offer «Adelantos» in the sidebar. Fail-closed; the endpoints enforce the same rules again. */
export function useAdvancesAccess(): boolean | null {
  const { user, accountId } = useAuth();
  const key = user?.id && accountId ? `${accountId}:${user.id}` : null;
  const [answer, setAnswer] = useState<{ key: string; allowed: boolean } | null>(null);

  useEffect(() => {
    if (!key) return;
    let cancelled = false;
    void (async () => {
      let allowed = false;
      try {
        const res = await fetch("/api/orders/advances/access", { cache: "no-store" });
        if (res.ok) allowed = ((await res.json()) as { allowed?: unknown }).allowed === true;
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

"use client";

import { useEffect, useState } from "react";
import Link from "next/link";
import { CalendarClock } from "lucide-react";
import { useTranslations } from "next-intl";

// F3-02: way into the non-pickup tray from «Pedidos confirmados». The sidebar entry of the audit area depends on the incidents module, so an
// account with only this tray enabled would have no path to it. Renders nothing unless the server accepts this person for the tray
// (switch on + Logistics / Supervisor); it changes nothing in the list.
export function NonPickupTrayLink() {
  const t = useTranslations("LogisticsIncidents");
  const [allowed, setAllowed] = useState(false);

  useEffect(() => {
    let alive = true;
    void (async () => {
      try {
        const response = await fetch("/api/orders/non-pickup/assignees", { cache: "no-store" });
        if (alive) setAllowed(response?.ok === true);
      } catch {
        // No link is the safe answer.
      }
    })();
    return () => { alive = false; };
  }, []);

  if (!allowed) return null;
  return (
    <Link
      href="/logistics-audit/non-pickup-aging"
      className="inline-flex h-10 items-center gap-2 rounded-lg border border-border bg-card px-3 text-sm font-medium text-foreground hover:border-primary/50 hover:bg-muted"
    >
      <CalendarClock className="size-4" aria-hidden="true" />
      {t("nonPickupTrackingLink")}
    </Link>
  );
}

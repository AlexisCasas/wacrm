"use client";

import Link from "next/link";
import { useTranslations } from "next-intl";
import { Ban, Banknote, CalendarClock, BellRing, ClipboardList, PackageCheck, PackageSearch, ShieldAlert, SlidersHorizontal } from "lucide-react";

import { useAuth } from "@/hooks/use-auth";

type Section = "incidents" | "no-pickup" | "tracking" | "late-cancellations" | "candidates" | "advances" | "recovered-units" | "rules" | "notices";

// UX only: navigation does not change feature flags, account access or business actions.
const sections = [
  { id: "incidents", href: "/logistics-audit", label: "allIncidentsLink", Icon: ShieldAlert },
  { id: "no-pickup", href: "/logistics-audit/no-pickup", label: "noPickupLink", Icon: PackageSearch },
  { id: "tracking", href: "/logistics-audit/non-pickup-aging", label: "nonPickupTrackingLink", Icon: CalendarClock },
  { id: "notices", href: "/logistics-audit/pickup-notices", label: "pickupNoticesLink", Icon: BellRing },
  { id: "late-cancellations", href: "/logistics-audit/late-cancellations", label: "lateCancellationsLink", Icon: Ban },
  { id: "candidates", href: "/logistics-audit/candidates", label: "recoveryCandidatesLink", Icon: ClipboardList },
  { id: "advances", href: "/logistics-audit/advances", label: "advancesLink", Icon: Banknote },
  { id: "recovered-units", href: "/logistics-audit/recovered-units", label: "recoveredUnitsLink", Icon: PackageCheck },
  { id: "rules", href: "/logistics-audit/rules", label: "policyRulesLink", Icon: SlidersHorizontal },
] as const;

export function PhaseThreeNav({ active }: { active: Section }) {
  const t = useTranslations("LogisticsIncidents");
  const { accountRole } = useAuth();
  // Hiding is a convenience: the page and its routes refuse anyone else on their own.
  const canConfigure = accountRole === "owner" || accountRole === "admin";

  return (
    <nav aria-label={t("navigation")} className="flex flex-wrap gap-2">
      {sections.filter(({ id }) => id !== "rules" || canConfigure).map(({ id, href, label, Icon }) => {
        const selected = id === active;
        return (
          <Link
            key={id}
            href={href}
            aria-current={selected ? "page" : undefined}
            className={`inline-flex min-h-10 items-center gap-2 rounded-lg border px-3 py-2 text-sm font-medium transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ring ${selected ? "border-primary bg-primary/15 text-primary" : "border-border bg-card text-foreground hover:border-primary/50 hover:bg-muted"}`}
          >
            <Icon className="size-4 shrink-0" aria-hidden="true" />
            <span>{t(label)}</span>
          </Link>
        );
      })}
    </nav>
  );
}

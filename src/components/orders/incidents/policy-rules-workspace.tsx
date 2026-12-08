"use client";

import { useCallback, useEffect, useState } from "react";
import { useLocale, useTranslations } from "next-intl";
import { Loader2, SlidersHorizontal } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import {
  criterionKind,
  POLICY_MAX_HOURS,
  POLICY_REQUIRED_FIELDS,
  POLICY_SIGNALS,
  POLICY_STAGES,
  type EngineRuleView,
  type PolicyRulesOverview,
  type PolicyRuleView,
  type PolicySimulation,
} from "@/lib/orders/incidents/policy-rules-types";

import { limaDateTime, shortReference } from "./format";
import { PhaseThreeNav } from "./phase-three-nav";

// Criteria of the six rules that wait for a business decision. No field comes pre-filled: whoever configures writes what was approved.
// The server and the database enforce the same conditions as the disabled controls here.

type LoadState = "loading" | "ready" | "disabled" | "forbidden" | "error";

interface Draft {
  hours: string;
  fields: Record<string, string>;
  signals: string[];
  approvedBy: string;
  reference: string;
}

const draftOf = (rule: PolicyRuleView): Draft => ({
  hours: rule.threshold_hours?.toString() ?? "",
  fields: rule.required_from ?? {},
  signals: rule.signals ?? [],
  approvedBy: rule.approved_by_name ?? "",
  reference: rule.approval_reference ?? "",
});

/** The criterion as the API expects it, or null while it is incomplete. */
function criterionBody(rule: PolicyRuleView, draft: Draft): Record<string, unknown> | null {
  const kind = criterionKind(rule.code);
  if (kind === "hours") {
    const hours = Number(draft.hours);
    return /^\d+$/.test(draft.hours) && hours >= 1 && hours <= POLICY_MAX_HOURS ? { threshold_hours: hours } : null;
  }
  if (kind === "fields") return Object.keys(draft.fields).length ? { required_from: draft.fields } : null;
  return draft.signals.length ? { signals: draft.signals } : null;
}

export function PolicyRulesWorkspace() {
  const t = useTranslations("LogisticsPolicyRules");
  const [overview, setOverview] = useState<PolicyRulesOverview | null>(null);
  const [state, setState] = useState<LoadState>("loading");
  const [reload, setReload] = useState(0);
  const refresh = useCallback(() => setReload((n) => n + 1), []);

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        const res = await fetch("/api/orders/incidents/policy-rules", { cache: "no-store" });
        const body = (await res.json().catch(() => ({}))) as PolicyRulesOverview & { error?: string };
        if (cancelled) return;
        if (res.ok) {
          setOverview(body);
          setState("ready");
        } else setState(body.error === "feature_disabled" ? "disabled" : res.status === 403 || res.status === 401 ? "forbidden" : "error");
      } catch {
        if (!cancelled) setState("error");
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [reload]);

  return (
    <section className="w-full min-w-0 max-w-full space-y-4" aria-labelledby="policy-rules-title">
      <div className="flex items-center gap-3">
        <span className="flex size-10 shrink-0 items-center justify-center rounded-lg bg-primary/10 text-primary" aria-hidden>
          <SlidersHorizontal className="size-5" />
        </span>
        <div className="min-w-0 flex-1">
          <h2 id="policy-rules-title" className="text-xl font-semibold leading-tight text-foreground">{t("title")}</h2>
          <p className="text-sm text-muted-foreground">{t("subtitle")}</p>
        </div>
      </div>
      <PhaseThreeNav active="rules" />

      {state === "loading" && (
        <div className="flex justify-center py-12" role="status" aria-label={t("loading")}>
          <Loader2 className="size-6 animate-spin text-primary" />
        </div>
      )}
      {(state === "disabled" || state === "forbidden" || state === "error") && (
        <p role="alert" className="rounded-xl border border-border bg-card px-4 py-6 text-center text-sm text-muted-foreground">{t(`states.${state}`)}</p>
      )}

      {state === "ready" && overview && (
        <>
          <ul className="rounded-xl border border-border bg-card px-4 py-3 text-sm text-muted-foreground">
            <li>{overview.runner.server_enabled && overview.runner.account_enabled ? t("runnerOn") : t("runnerOff")}</li>
            <li>{overview.detect_from ? t("detectFrom", { date: overview.detect_from.slice(0, 10) }) : t("detectFromMissing")}</li>
          </ul>
          {overview.rules.map((rule) => (
            <RuleCard key={`${rule.code}:${rule.updated_at ?? "new"}`} rule={rule} onSaved={refresh} />
          ))}
          <div>
            <h3 className="text-base font-semibold text-foreground">{t("engineTitle")}</h3>
            <p className="text-sm text-muted-foreground">
              {t(overview.runner.server_enabled && overview.runner.account_enabled && overview.runner.engine_enabled ? "engineRunnerOn" : "engineRunnerOff")}
            </p>
          </div>
          {overview.engine_rules.map((rule) => <EngineRuleCard key={rule.code} rule={rule} />)}
        </>
      )}
    </section>
  );
}

function RuleCard({ rule, onSaved }: { rule: PolicyRuleView; onSaved: () => void }) {
  const t = useTranslations("LogisticsPolicyRules");
  const names = useTranslations("LogisticsIncidents");
  const locale = useLocale();
  const [draft, setDraft] = useState<Draft>(() => draftOf(rule));
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [simulation, setSimulation] = useState<PolicySimulation | null>(null);

  const kind = criterionKind(rule.code);
  const criterion = criterionBody(rule, draft);
  const approved = criterion !== null && draft.approvedBy.trim() !== "" && draft.reference.trim() !== "";
  const name = names(`typeNames.${rule.code}`);
  const change = (patch: Partial<Draft>) => {
    setDraft((d) => ({ ...d, ...patch }));
    setSimulation(null);
    setMessage(null);
  };

  const send = async (path: string, method: "PUT" | "POST", body: unknown) => {
    setBusy(true);
    setMessage(null);
    try {
      const res = await fetch(`/api/orders/incidents/policy-rules/${rule.code}${path}`, {
        method,
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
      });
      const answer = (await res.json().catch(() => ({}))) as { error?: string };
      if (res.ok) return answer;
      setMessage(t.has(`errors.${answer.error}`) ? t(`errors.${answer.error}`) : t("errors.internal_error"));
      return null;
    } catch {
      setMessage(t("errors.internal_error"));
      return null;
    } finally {
      setBusy(false);
    }
  };

  const save = async (enabled: boolean) => {
    const saved = await send("", "PUT", {
      enabled,
      ...(criterion ?? {}),
      approved_by_name: draft.approvedBy.trim() || null,
      approval_reference: draft.reference.trim() || null,
      expected_updated_at: rule.updated_at,
    });
    if (saved) onSaved();
  };

  const simulate = async () => {
    if (!criterion) return;
    setSimulation(null);
    const result = await send("/simulate", "POST", criterion);
    if (result) setSimulation(result as unknown as PolicySimulation);
  };

  return (
    <Card className="gap-0 rounded-xl py-0">
      <CardContent className="p-4">
        <section aria-label={name} className="space-y-3">
          <div className="flex flex-wrap items-baseline justify-between gap-2">
            <h3 className="text-base font-semibold text-foreground">{rule.code} · {name}</h3>
            <span className="rounded-md border border-border px-2 py-0.5 text-xs font-medium">{t(`status.${rule.status}`)}</span>
          </div>
          <p className="text-sm text-muted-foreground">{t(`describe.${rule.code}`)}</p>

          {kind === "hours" && (
            <label className="block max-w-xs text-sm">
              {t("hours")}
              <Input inputMode="numeric" value={draft.hours} onChange={(e) => change({ hours: e.target.value.trim() })} placeholder={t("undecided")} />
            </label>
          )}
          {kind === "fields" && (
            <div className="grid gap-2 sm:grid-cols-2">
              {POLICY_REQUIRED_FIELDS.map((field) => (
                <label key={field} className="block text-sm">
                  {t(`fields.${field}`)}
                  <select
                    className="mt-1 h-10 w-full rounded-lg border border-border bg-background px-2 text-sm"
                    value={draft.fields[field] ?? ""}
                    onChange={(e) => {
                      const fields = { ...draft.fields };
                      if (e.target.value) fields[field] = e.target.value;
                      else delete fields[field];
                      change({ fields });
                    }}
                  >
                    <option value="">{t("notRequired")}</option>
                    {POLICY_STAGES.filter((stage) => !(stage === "confirmed" && (field === "dni" || field === "shalom_guide"))).map((stage) => (
                      <option key={stage} value={stage}>{t(`stages.${stage}`)}</option>
                    ))}
                  </select>
                </label>
              ))}
              <p className="text-xs text-muted-foreground sm:col-span-2">{t("immutableNote")}</p>
            </div>
          )}
          {kind === "signals" && (
            <div className="space-y-1">
              {POLICY_SIGNALS.map((signal) => (
                <label key={signal} className="flex items-center gap-2 text-sm">
                  <input
                    type="checkbox"
                    checked={draft.signals.includes(signal)}
                    onChange={(e) => change({ signals: e.target.checked ? [...draft.signals, signal] : draft.signals.filter((s) => s !== signal) })}
                  />
                  {t(`signals.${signal}`)}
                </label>
              ))}
            </div>
          )}

          <div className="grid gap-2 sm:grid-cols-2">
            <label className="block text-sm">
              {t("approvedBy")}
              <Input value={draft.approvedBy} maxLength={120} onChange={(e) => change({ approvedBy: e.target.value })} />
            </label>
            <label className="block text-sm">
              {t("reference")}
              <Input value={draft.reference} maxLength={200} onChange={(e) => change({ reference: e.target.value })} />
            </label>
          </div>

          <div className="flex flex-wrap items-center gap-2">
            <Button type="button" variant="outline" size="sm" disabled={busy || !criterion} onClick={simulate}>{t("simulate")}</Button>
            {rule.enabled ? (
              <>
                <Button type="button" variant="outline" size="sm" disabled={busy || !approved} onClick={() => save(true)}>{t("saveActive")}</Button>
                <Button type="button" size="sm" disabled={busy} onClick={() => save(false)}>{t("deactivate")}</Button>
              </>
            ) : (
              <>
                <Button type="button" variant="outline" size="sm" disabled={busy} onClick={() => save(false)}>{t("saveOff")}</Button>
                <Button type="button" size="sm" disabled={busy || !approved} onClick={() => save(true)}>{t("activate")}</Button>
              </>
            )}
            {!approved && !rule.enabled && <span className="text-xs text-muted-foreground">{t("needsApproval")}</span>}
          </div>
          {message && <p role="alert" className="text-sm text-destructive">{message}</p>}

          {rule.last_run && (
            <p className="text-xs text-muted-foreground">
              {t("lastRun", {
                time: rule.last_run.at ? limaDateTime(rule.last_run.at, locale) : "—",
                outcome: rule.last_run.outcome ?? "—",
                failures: rule.last_run.consecutive_failures,
              })}
            </p>
          )}

          {simulation && <SimulationResult simulation={simulation} />}
        </section>
      </CardContent>
    </Card>
  );
}

function SimulationResult({ simulation }: { simulation: PolicySimulation }) {
  const t = useTranslations("LogisticsPolicyRules");
  return (
    <div role="status" aria-label={t("simulationTitle")} className="space-y-2 rounded-lg border border-border bg-muted/30 p-3 text-sm">
      <p className="font-medium">{t("simulationTitle")}</p>
      <p>{t("simulationTotals", { create: simulation.would_create, reopen: simulation.would_reopen, link: simulation.would_link, clear: simulation.would_clear })}</p>
      <p className="text-xs text-muted-foreground">
        {t("simulationOther", { tracked: simulation.already_tracked, notDue: simulation.not_due, before: simulation.before_detect_from, ms: simulation.duration_ms })}
      </p>
      {simulation.blockers.map((blocker) => (
        <p key={blocker} className="text-xs text-amber-600 dark:text-amber-400">{t(`blockers.${blocker}`)}</p>
      ))}
      {simulation.sample.length > 0 && (
        <ul className="space-y-1 text-xs">
          {simulation.sample.map((row) => (
            <li key={`${row.subject_id ?? row.order_id}:${row.cause_key}`}>
              {shortReference(row.order_id ?? row.subject_id ?? "")} · {row.customer_name ?? "—"} · {t(`outcomes.${row.outcome}`)}{row.note ? ` · ${row.note}` : ""}
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

// An existing detector: watch and simulate. There is no switch here on purpose.
function EngineRuleCard({ rule }: { rule: EngineRuleView }) {
  const t = useTranslations("LogisticsPolicyRules");
  const names = useTranslations("LogisticsIncidents");
  const locale = useLocale();
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [simulation, setSimulation] = useState<PolicySimulation | null>(null);
  const name = names(`typeNames.${rule.code}`);

  const simulate = async () => {
    setBusy(true);
    setMessage(null);
    setSimulation(null);
    try {
      // the origin guard of the server only takes JSON
      const res = await fetch(`/api/orders/incidents/engine-rules/${rule.code}/simulate`, { method: "POST", headers: { "Content-Type": "application/json" }, body: "{}" });
      const answer = (await res.json().catch(() => ({}))) as { error?: string };
      if (res.ok) setSimulation(answer as unknown as PolicySimulation);
      else setMessage(t.has(`errors.${answer.error}`) ? t(`errors.${answer.error}`) : t("errors.internal_error"));
    } catch {
      setMessage(t("errors.internal_error"));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Card className="gap-0 rounded-xl py-0">
      <CardContent className="p-4">
        <section aria-label={name} className="space-y-3">
          <div className="flex flex-wrap items-baseline justify-between gap-2">
            <h4 className="text-sm font-semibold text-foreground">{rule.code} · {name}</h4>
            <span className="rounded-md border border-border px-2 py-0.5 text-xs font-medium">{t(rule.enabled ? "status.active" : "engineOff")}</span>
          </div>
          <Button type="button" variant="outline" size="sm" disabled={busy} onClick={simulate}>{t("simulate")}</Button>
          {message && <p role="alert" className="text-sm text-destructive">{message}</p>}
          {rule.last_run && (
            <p className="text-xs text-muted-foreground">
              {t("lastRun", {
                time: rule.last_run.at ? limaDateTime(rule.last_run.at, locale) : "—",
                outcome: rule.last_run.outcome ?? "—",
                failures: rule.last_run.consecutive_failures,
              })}
            </p>
          )}
          {simulation && <SimulationResult simulation={simulation} />}
        </section>
      </CardContent>
    </Card>
  );
}

"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { AlertTriangle, Loader2, Truck } from "lucide-react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { api, notifyLogisticsChanged, postJson } from "@/components/orders/logistics/api";

// Standalone component for the EXISTING drawer, not mounted until manual
// packaging, status, media and Shalom isolation are fully wired + QA passed.
// Default is READ ONLY even if someone mounts it accidentally.
type ModeView = { tracking_mode: "shalom" | "manual"; manual_agency_name: string | null };
type State = "loading" | "ready" | "hidden" | "error";

export function ManualTrackingSelector({
  orderId,
  allowWrite = false,
  onChanged,
}: {
  orderId: string;
  allowWrite?: boolean;
  onChanged?: (mode: ModeView) => void;
}) {
  const [mode, setMode] = useState<ModeView>({ tracking_mode: "shalom", manual_agency_name: null });
  const [state, setState] = useState<State>("loading");
  const [selected, setSelected] = useState<"shalom" | "manual">("shalom");
  const [agency, setAgency] = useState("");
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState("");
  const sequence = useRef(0);

  const load = useCallback(async () => {
    const run = ++sequence.current;
    const res = await api<ModeView>(`/api/orders/logistics/orders/${orderId}/tracking-mode`);
    if (sequence.current !== run) return;
    if ([401, 403, 404].includes(res.status)) return void setState("hidden");
    if (!res.ok) return void setState("error");
    if (res.body.tracking_mode !== "shalom" && res.body.tracking_mode !== "manual") {
      return void setState("error");
    }
    if (res.body.tracking_mode === "manual" &&
        (typeof res.body.manual_agency_name !== "string" || !res.body.manual_agency_name.trim())) {
      return void setState("error");
    }
    const fresh: ModeView = {
      tracking_mode: res.body.tracking_mode,
      manual_agency_name: res.body.tracking_mode === "manual" ? res.body.manual_agency_name : null,
    };
    setMode(fresh);
    setSelected(fresh.tracking_mode);
    setAgency(fresh.manual_agency_name ?? "");
    setNotice("");
    setState("ready");
    onChanged?.(fresh);
  }, [orderId, onChanged]);

  useEffect(() => {
    const timer = setTimeout(() => void load(), 0);
    return () => { clearTimeout(timer); sequence.current += 1; };
  }, [load]);

  const changed = selected !== mode.tracking_mode ||
    (selected === "manual" && agency.trim() !== (mode.manual_agency_name ?? ""));
  const agencyValid = selected !== "manual" || (
    agency.trim().length > 0 && agency.trim().length <= 120 &&
    !/[\u0000-\u001f\u007f-\u009f]/u.test(agency)
  );

  const save = async () => {
    if (!allowWrite || busy || !changed || !agencyValid) return;
    if (!window.confirm("¿Confirmar el cambio de seguimiento de este pedido?")) return;
    setBusy(true);
    setNotice("");
    const r = await postJson<{ tracking_mode: string; changed: boolean }>(
      `/api/orders/logistics/orders/${orderId}/tracking-mode/configure`,
      { tracking_mode: selected, manual_agency_name: selected === "manual" ? agency.trim() : null },
    );
    setBusy(false);
    if (!r.ok) {
      const reason = r.body.error ?? "No se pudo guardar";
      setNotice(reason);
      toast.error("No se cambió la modalidad del pedido");
      return;
    }
    await load();
    notifyLogisticsChanged(orderId);
    toast.success("Seguimiento actualizado");
  };

  if (state === "hidden") return null;
  return (
    <section className="space-y-3 rounded-lg border border-border p-3" aria-labelledby={`tracking-mode-${orderId}`}>
      <h5 id={`tracking-mode-${orderId}`} className="flex items-center gap-1.5 text-xs font-semibold text-foreground">
        <Truck className="size-3.5" aria-hidden /> Tipo de seguimiento
      </h5>
      {state === "loading" && <p role="status" className="flex items-center gap-2 text-xs text-muted-foreground">
        <Loader2 className="size-3 animate-spin" /> Consultando modalidad…
      </p>}
      {state === "error" && <div className="space-y-2 text-xs text-muted-foreground">
        <p>No se pudo consultar la modalidad. No se permite cambiarla.</p>
        <Button type="button" variant="outline" size="sm" onClick={() => void load()}>Reintentar</Button>
      </div>}
      {state === "ready" && (
        <>
          <p className="text-[11px] text-muted-foreground">Shalom es el seguimiento predeterminado.</p>
          <fieldset disabled={!allowWrite || busy} className="space-y-2">
            <legend className="sr-only">Modalidad de seguimiento</legend>
            <label className="flex items-center gap-2 text-xs">
              <input type="radio" name={`tracking-${orderId}`} value="shalom"
                checked={selected === "shalom"} onChange={() => setSelected("shalom")} />
              Shalom — Automático (predeterminado)
            </label>
            <label className="flex items-center gap-2 text-xs">
              <input type="radio" name={`tracking-${orderId}`} value="manual"
                checked={selected === "manual"} onChange={() => setSelected("manual")} />
              Otras agencias — Seguimiento manual
            </label>
            {selected === "manual" && (
              <div className="space-y-1">
                <label htmlFor={`manual-agency-${orderId}`} className="text-[11px] text-muted-foreground">Nombre de la agencia</label>
                <input id={`manual-agency-${orderId}`} type="text" value={agency} maxLength={120}
                  onChange={(e) => setAgency(e.target.value)} placeholder="Ej. Olva Courier, Mercosur"
                  className="h-9 w-full rounded-md border border-input bg-background px-3 text-xs" />
              </div>
            )}
          </fieldset>
          {selected === "manual" && <p className="text-[11px] text-muted-foreground">
            La boleta de transporte se registra aparte del voucher de pago. El seguimiento de esta agencia es manual.
          </p>}
          {!allowWrite && <p className="flex items-center gap-1.5 text-[11px] text-amber-400">
            <AlertTriangle className="size-3.5" aria-hidden /> Cambio deshabilitado hasta completar QA local.
          </p>}
          {notice && <p role="alert" className="text-xs text-destructive">{notice}</p>}
          {allowWrite && <Button type="button" size="sm" className="h-8" disabled={!changed || busy || !agencyValid}
            onClick={() => void save()}>{busy ? "Guardando…" : "Guardar modalidad"}</Button>}
        </>
      )}
    </section>
  );
}

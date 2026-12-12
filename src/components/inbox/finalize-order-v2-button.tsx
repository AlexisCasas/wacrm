"use client";

import { useEffect, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogTitle, DialogDescription, DialogFooter } from "@/components/ui/dialog";
import { api, postJson, notifyLogisticsChanged } from "@/components/orders/logistics/api";
import { ReopenOrderButton } from "./reopen-order-button";
import { declaredTime, isSnapshot, isGeneration, type CloseIntent, type CloseSnapshot } from "@/lib/orders/fin05/contract";
import { Loader2 } from "lucide-react";

type Status = { closed: boolean; can_close: boolean; snapshot?: CloseSnapshot; reason?: string; can_reopen?: boolean; generation?: number };
const MESSAGES: Record<string,string> = {
  voucher_not_validated:"Disponible cuando el voucher esté validado.",
  order_cancelled:"El pedido está cancelado.",
  already_delivered:"El pedido ya figura como entregado.",
  order_excluded:"El pedido no está disponible para finalizar.",
  not_tracked:"El pedido no tiene un registro financiero habilitado.",
  financial_inconsistent:"Los pagos y el saldo no coinciden. Solicita una revisión financiera.",
  payment_under_review:"Hay un pago pendiente de revisión.",
  invalid_total:"El importe total requiere revisión.",
  collection_confirmation_required:"Confirma que el cliente ha pagado la totalidad.",
  declared_payment_date_required:"Indica la fecha y hora real del cobro.",
  not_authorized:"No tienes permiso para finalizar pedidos.",
  concurrent_retry:"Otra operación está en curso. Actualiza antes de confirmar.",
  request_key_conflict:"No se pudo verificar esta solicitud. Actualiza antes de confirmar.",
};
const soles = (s:string) => "S/ " + s.replace(/\B(?=(\d{3})+\.)/g, ",");
export function FinalizeOrderV2Button(props:{orderId:string;onClosed?:()=>void}) {
  return <FinalizeOrderV2 key={props.orderId} {...props}/>;
}
function FinalizeOrderV2({orderId,onClosed}:{orderId:string;onClosed?:()=>void}) {
  const path = `/api/orders/logistics/orders/${orderId}/admin-close-v2`;
  const [state,setState]=useState<Status|"loading"|"hidden"|"error">("loading");
  const [open,setOpen]=useState(false);
  const [busy,setBusy]=useState(false);
  const [confirmed,setConfirmed]=useState(false);
  const [date,setDate]=useState("");
  const [message,setMessage]=useState("");
  const [retry,setRetry]=useState<CloseIntent|null>(null);
  const active=useRef(false);
  const inFlight=useRef(false);
  const submitted=useRef(false);
  const read=async():Promise<Status|"hidden"|"error">=>{
    const r=await api<Status>(path);
    if ([401,403,404].includes(r.status)) return "hidden";
    if (!r.ok || typeof r.body.can_close!=="boolean" || typeof r.body.closed!=="boolean" ||
       (r.body.can_close && !isSnapshot(r.body.snapshot))) return "error";
    return r.body;
  };
  useEffect(()=>{
    let live=true;
    active.current=true;
    void read().then(s=>{if(live)setState(s)});
    return ()=>{live=false;active.current=false};
    // Keyed by orderId; never reuse state across orders.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  },[path]);
  const clear=()=>{setConfirmed(false);setDate("");setRetry(null);};
  const refresh=async (keepOpen=false)=>{
    if(inFlight.current)return;
    inFlight.current=true;setBusy(true);clear();setMessage("");
    const s=await read();
    if(!active.current)return;
    inFlight.current=false;setBusy(false);setState(s);
    setOpen(typeof s==="object" && s.can_close && keepOpen);
    if(typeof s==="object"&&s.closed){notifyLogisticsChanged(orderId);onClosed?.();}
  };
  const finish=async()=>{
    if(inFlight.current || submitted.current || typeof state!=="object" || !state.can_close || !state.snapshot)return;
    const snap=state.snapshot;
    const needs=snap.balance!=="0.00";
    const declared=needs?declaredTime(date):null;
    if(!retry && needs && (!confirmed||!declared))return;
    if(!retry && typeof crypto.randomUUID!=="function"){setMessage("No se pudo generar una solicitud segura.");return;}
    const intent=retry??{request_key:crypto.randomUUID(),total:snap.total,paid:snap.paid,version:snap.version,
      confirm_collected:needs?confirmed:false,declared_paid_at:declared,...(isGeneration(snap.generation)?{generation:snap.generation}:{})};
    inFlight.current=true;setBusy(true);setMessage("");
    const r=await postJson<{closed?:boolean;balance?:string}>(path,intent);
    if(!active.current)return;
    inFlight.current=false;setBusy(false);
    if(r.ok && r.body.closed===true && r.body.balance==="0.00"){
      submitted.current=true;setState({closed:true,can_close:false});setOpen(false);clear();
      notifyLogisticsChanged(orderId);onClosed?.();return;
    }
    if(r.status===0||r.status>=500||r.status===429||r.ok){
      // Outcome unknown: retry exactly the original intent (including declared date).
      setRetry(intent);setMessage("No se pudo confirmar el resultado. Reintenta la misma solicitud; no se duplicará el pago.");return;
    }
    clear();
    const s=await read();
    if(!active.current)return;
    setState(s);
    if(typeof s==="object"&&s.closed){setOpen(false);notifyLogisticsChanged(orderId);onClosed?.();return;}
    setOpen(typeof s==="object"&&s.can_close);
    setMessage(r.body.error==="stale"?"El saldo cambió. Revisa los importes actualizados y confirma nuevamente.":
      MESSAGES[r.body.error??""]??"No se pudo finalizar. Revisa el estado antes de intentar nuevamente.");
  };
  if(state==="hidden"||state==="loading")return null;
  if(state==="error")return <section aria-label="Finalizar pedido"><p role="alert" className="text-xs text-destructive">No se pudo consultar el cierre del pedido.</p><Button variant="outline" onClick={()=>void refresh(false)} disabled={busy}>Actualizar</Button></section>;
  const snap=state.snapshot;
  const needs=!!snap&&snap.balance!=="0.00";
  return <section className="space-y-2 border-t pt-4" aria-label="Finalizar pedido">
    <Button type="button" className="w-full" disabled={!state.can_close||busy} onClick={()=>void refresh(true)}>
      {busy&&!open?<Loader2 className="mr-1 size-4 animate-spin" aria-hidden/>:null}
      {state.closed?"Pedido finalizado":"Finalizar pedido"}
    </Button>
    {state.closed&&state.can_reopen&&isGeneration(state.generation)?<ReopenOrderButton path={path} generation={state.generation} onReopened={()=>{submitted.current=false;notifyLogisticsChanged(orderId);void refresh(false);}}/>:null}
    {!state.closed&&!state.can_close?<p className="text-xs text-muted-foreground">{MESSAGES[state.reason??""]??"El pedido no está disponible para finalizar."}</p>:null}
    {!open&&message?<p role="alert" className="text-xs text-destructive">{message}</p>:null}
    <Dialog open={open} onOpenChange={v=>{if(!v&&!inFlight.current&&!retry){setOpen(false);clear();setMessage("");}}}>
      <DialogContent className="sm:max-w-md" showCloseButton={!busy&&!retry}>
        <DialogTitle>Finalizar pedido</DialogTitle>
        <DialogDescription>Confirma el cierre de la atención logística. No equivale a una entrega física.</DialogDescription>
        {snap?<dl className="space-y-2 rounded-md border p-3 tabular-nums">
          <div className="flex justify-between"><dt>Total del pedido</dt><dd>{soles(snap.total)}</dd></div>
          <div className="flex justify-between"><dt>Pagos confirmados</dt><dd>{soles(snap.paid)}</dd></div>
          <div className="flex justify-between border-t pt-2 font-semibold"><dt>Saldo pendiente</dt><dd>{soles(snap.balance)}</dd></div>
        </dl>:null}
        {needs?<div className="space-y-3">
          <label className="flex items-start gap-2"><input type="checkbox" checked={confirmed} disabled={busy||!!retry} onChange={e=>setConfirmed(e.target.checked)}/><span>Confirmo que el cliente ha pagado la totalidad del pedido. Se registrará el saldo pendiente indicado.</span></label>
          <label className="block space-y-1"><span>Fecha y hora declaradas del cobro (Perú)</span><input aria-label="Fecha y hora del cobro" type="datetime-local" className="w-full rounded-md border bg-background p-2" value={date} disabled={busy||!!retry} onChange={e=>setDate(e.target.value)}/></label>
          <p className="text-xs text-muted-foreground">Registro por declaración del operador, sin verificación bancaria automática.</p>
        </div>:<p className="text-sm">El pedido ya está pagado. No se registrará otro pago.</p>}
        <p className="text-xs text-muted-foreground">Se detendrán las consultas y avisos automáticos de Shalom y los controles logísticos ordinarios. La conversación volverá a Comercial si no quedan otros pedidos operativos. No se enviará un mensaje por el cierre.</p>
        {message?<p role="alert" className="text-sm text-destructive">{message}</p>:null}
        <DialogFooter>
          <Button variant="outline" disabled={busy||!!retry} onClick={()=>{setOpen(false);clear();setMessage("");}}>Cancelar</Button>
          <Button disabled={busy||!snap||(!retry&&needs&&(!confirmed||!declaredTime(date)))} onClick={()=>void finish()}>
            {busy?<Loader2 className="mr-1 size-4 animate-spin" aria-hidden/>:null}{retry?"Reintentar solicitud":"Confirmar finalización"}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </section>;
}

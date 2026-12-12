"use client";
import {useState,useRef} from "react";
import {Button} from "@/components/ui/button";
import {Dialog,DialogContent,DialogTitle,DialogDescription,DialogFooter} from "@/components/ui/dialog";
import {api} from "@/components/orders/logistics/api";
import {parseReopenIntent,type ReopenIntent} from "@/lib/orders/fin05/contract";
export function ReopenOrderButton({path,generation,onReopened}:{path:string;generation:number;onReopened:()=>void}){
 const [open,setOpen]=useState(false),[reason,setReason]=useState(""),[busy,setBusy]=useState(false),[message,setMessage]=useState("");
 const [retry,setRetry]=useState<ReopenIntent|null>(null);
 const lock=useRef(false);
 const valid=reason.trim().length>0&&reason.length<=500&&!/[\u0000-\u001f\u007f-\u009f]/.test(reason);
 const submit=async()=>{
  if(lock.current||(!retry&&!valid))return;
  const intent=retry??parseReopenIntent({request_key:crypto.randomUUID(),generation,reason});
  if(!intent)return;
  lock.current=true;setBusy(true);setMessage("");
  const r=await api<{reopened?:boolean;routing?:string}>(path,{method:"PATCH",headers:{"content-type":"application/json"},body:JSON.stringify(intent)});
  lock.current=false;setBusy(false);
  if(r.ok&&r.body.reopened===true){setRetry(null);setOpen(false);setReason("");onReopened();return;}
  if(r.status===0||r.status>=500||r.status===429||r.ok){setRetry(intent);setMessage("No se pudo confirmar el resultado. Reintenta la misma solicitud.");return;}
  setRetry(null);
  setMessage(r.body.error==="stale"?"El estado cambió. Actualiza el pedido antes de reintentar.":r.status===403?"Solo un supervisor puede reabrir.":"No se pudo reabrir el pedido.");
 };
 return <>
  <Button type="button" variant="outline" className="w-full" onClick={()=>{setOpen(true);setMessage("");}}>Reabrir pedido</Button>
  <Dialog open={open} onOpenChange={v=>{if(!v&&!busy&&!retry){setOpen(false);setReason("");setMessage("");}}}>
   <DialogContent showCloseButton={!busy&&!retry}>
    <DialogTitle>Reabrir pedido</DialogTitle>
    <DialogDescription>Solo supervisores. Los pagos registrados se conservarán. Se recuperarán los controles logísticos que correspondan.</DialogDescription>
    <label className="space-y-1"><span>Motivo de reapertura</span><textarea aria-label="Motivo de reapertura" className="w-full rounded-md border bg-background p-2" maxLength={500} rows={3} value={reason} disabled={busy||!!retry} onChange={e=>setReason(e.target.value)}/></label>
    {message?<p role="alert" className="text-sm text-destructive">{message}</p>:null}
    <DialogFooter><Button variant="outline" disabled={busy||!!retry} onClick={()=>{setOpen(false);setReason("");setMessage("");}}>Cancelar</Button><Button disabled={busy||(!retry&&!valid)} onClick={()=>void submit()}>{retry?"Reintentar reapertura":"Confirmar reapertura"}</Button></DialogFooter>
   </DialogContent>
  </Dialog>
 </>;
}

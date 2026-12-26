"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { CalendarClock, Mic, Square } from "lucide-react";

import { Button } from "@/components/ui/button";
import {
  formatLima, isoToLimaLocal, limaLocalToIso, MAX_AUDIO_BYTES, MAX_BODY_LENGTH, reasonLabel, STATUS_LABEL,
  type ScheduledMessagesPayload, type ScheduledMessageView,
} from "@/lib/orders/scheduled-messages/shared";
import { useAudioRecorder } from "./use-audio-recorder";

const URL_BASE = "/api/orders/scheduled-messages";
const POLL_MS = 30_000;

const ERRORS: Record<string, string> = {
  not_editable: "Este mensaje ya se está enviando o cambió. Se actualizó la lista.",
  invalid_send_at: "Elige una fecha y hora futura (hasta 90 días).",
  text_or_audio_required: "Escribe un mensaje o agrega un audio.",
  body_too_long: `El mensaje admite hasta ${MAX_BODY_LENGTH} caracteres.`,
  audio_too_large: "El audio supera los 8 MB.",
  audio_format_not_supported: "Formato de audio no admitido. Usa OGG/Opus mono, MP3, M4A, AAC o AMR.",
  recipient_without_phone: "No se puede programar: el contacto no tiene un teléfono válido ni un usuario de WhatsApp al que escribirle.",
  recipient_hidden_not_authorized: "No se puede programar: el contacto tiene el número oculto y los mensajes programados para estos contactos no están autorizados en este número de WhatsApp.",
  contact_blocked: "No se puede programar: el contacto está bloqueado.",
  feature_disabled: "Los mensajes programados están desactivados para esta cuenta.",
};

interface Draft {
  editing: ScheduledMessageView | null;
  kind: "text" | "audio";
  body: string;
  audio: File | null;
  when: string;
  requestKey: string;
}

const emptyDraft = (): Draft => ({ editing: null, kind: "text", body: "", audio: null, when: "", requestKey: crypto.randomUUID() });

/** Lets the person hear what they recorded or chose before scheduling it. The local URL lives only while this is on screen. */
function AudioPreview({ file }: { file: File }) {
  const ref = useRef<HTMLAudioElement>(null);
  useEffect(() => {
    const url = URL.createObjectURL(file);
    if (ref.current) ref.current.src = url;
    return () => URL.revokeObjectURL(url);
  }, [file]);
  return <audio ref={ref} controls className="w-full" aria-label="Escuchar antes de guardar" />;
}

type Target = { orderId: string; conversationId?: undefined } | { conversationId: string; orderId?: undefined };

/** For an order, or for a chat without one (which also lists what its orders have pending). */
export function ScheduledMessagesSection({ orderId, conversationId }: Target) {
  const targetField = orderId ? "order_id" : "conversation_id";
  const targetId = orderId ?? conversationId ?? "";
  const [data, setData] = useState<ScheduledMessagesPayload | null>(null);
  const [draft, setDraft] = useState<Draft | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const sequence = useRef(0);

  const load = useCallback(async () => {
    const current = ++sequence.current;
    try {
      const res = await fetch(`${URL_BASE}?${targetField}=${encodeURIComponent(targetId)}`);
      const body = res.ok ? ((await res.json()) as ScheduledMessagesPayload) : null;
      // No access, switched off or an unexpected answer: nothing is shown.
      if (current === sequence.current) setData(body && Array.isArray(body.messages) ? body : null);
    } catch {
      // keep what is on screen; the next poll tries again
    }
  }, [targetField, targetId]);

  useEffect(() => {
    void load();
    const seq = sequence;
    return () => { seq.current++; };
  }, [load]);

  const pending = data?.messages.some((m) => m.status === "scheduled" || m.status === "sending") ?? false;
  useEffect(() => {
    if (!pending) return;
    const id = setInterval(() => { if (document.visibilityState === "visible") void load(); }, POLL_MS);
    return () => clearInterval(id);
  }, [pending, load]);

  const onRecorded = useCallback((audio: File) => {
    setError(null);
    setDraft((d) => (d ? { ...d, audio } : d));
  }, []);
  const recorder = useAudioRecorder(onRecorded);

  if (!data || (!data.enabled && data.messages.length === 0)) return null;

  const close = () => { recorder.stop(true); setDraft(null); setError(null); };
  const sendAt = draft ? limaLocalToIso(draft.when) : null;
  const windowWarning = sendAt !== null && (data.window_closes_at === null || sendAt > data.window_closes_at);
  const needsContent = draft !== null && (draft.kind === "text" ? !draft.body.trim() : !draft.audio && !draft.editing);

  const fail = async (res: Response) => {
    const body = (await res.json().catch(() => null)) as { error?: string } | null;
    setError(ERRORS[body?.error ?? ""] ?? "No se pudo guardar. Inténtalo de nuevo.");
    if (res.status === 409) { if (body?.error === "not_editable") setDraft(null); await load(); }
  };

  const save = async () => {
    if (!draft || !sendAt || needsContent || saving) return;
    setSaving(true);
    setError(null);
    const form = new FormData();
    form.set("send_at", sendAt);
    if (draft.kind === "text") form.set("body", draft.body.trim());
    else if (draft.audio) form.set("audio", draft.audio);
    if (draft.editing) form.set("version", String(draft.editing.version));
    else { form.set(targetField, targetId); form.set("request_key", draft.requestKey); }
    try {
      const res = await fetch(draft.editing ? `${URL_BASE}/${draft.editing.id}` : URL_BASE, { method: draft.editing ? "PATCH" : "POST", body: form });
      if (!res.ok) await fail(res);
      else { setDraft(null); await load(); }
    } catch {
      // The same request key is kept, so pressing again cannot create a second message.
      setError("Sin conexión. Vuelve a intentarlo.");
    } finally {
      setSaving(false);
    }
  };

  const cancel = async (message: ScheduledMessageView) => {
    if (!window.confirm("¿Cancelar este mensaje programado?")) return;
    setError(null);
    try {
      const res = await fetch(`${URL_BASE}/${message.id}`, { method: "DELETE", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ version: message.version }) });
      if (!res.ok) await fail(res);
      else await load();
    } catch {
      setError("Sin conexión. Vuelve a intentarlo.");
    }
  };

  const edit = (m: ScheduledMessageView) => {
    setError(null);
    setDraft({ editing: m, kind: m.kind, body: m.body ?? "", audio: null, when: isoToLimaLocal(m.send_at), requestKey: crypto.randomUUID() });
  };

  return (
    <section className="space-y-2 rounded-xl border p-3 text-left" aria-label="Mensajes programados">
      <div className="flex items-center justify-between gap-2">
        <h4 className="flex items-center gap-1.5 text-sm font-semibold">
          <CalendarClock className="size-4" aria-hidden /> Mensajes programados
        </h4>
        {data.enabled && !data.blocked && !draft && (
          <Button type="button" size="sm" variant="outline" onClick={() => { setError(null); setDraft(emptyDraft()); }}>
            Programar mensaje
          </Button>
        )}
      </div>

      {data.enabled && data.blocked && <p className="text-xs text-amber-600">{ERRORS[data.blocked]}</p>}
      {data.order_cancelled && data.messages.some((m) => m.status === "scheduled") && (
        <p role="alert" className="text-xs text-amber-600">{orderId ? "Este pedido está anulado" : "Hay un pedido anulado"} y tiene mensajes programados: cancélalos si ya no corresponden.</p>
      )}
      {error && <p role="alert" className="text-xs text-destructive">{error}</p>}

      {draft && (
        <div className="space-y-2 rounded-lg border p-2">
          {!draft.editing && (
            <div className="flex gap-3 text-xs">
              {(["text", "audio"] as const).map((kind) => (
                <label key={kind} className="flex items-center gap-1">
                  <input type="radio" checked={draft.kind === kind} onChange={() => { recorder.stop(true); setDraft({ ...draft, kind }); }} />
                  {kind === "text" ? "Texto" : "Audio"}
                </label>
              ))}
            </div>
          )}
          {draft.kind === "text" ? (
            <textarea
              className="min-h-20 w-full rounded-md border bg-background p-2 text-sm"
              aria-label="Mensaje" maxLength={MAX_BODY_LENGTH} value={draft.body}
              onChange={(e) => setDraft({ ...draft, body: e.target.value })}
            />
          ) : (
            <div className="space-y-1 text-xs">
              <div className="flex flex-wrap items-center gap-2">
                {recorder.recording ? (
                  <Button type="button" size="sm" variant="destructive" onClick={() => recorder.stop()}>
                    <Square className="size-3" /> Detener ({recorder.seconds}s)
                  </Button>
                ) : (
                  <Button type="button" size="sm" variant="outline" onClick={async () => { if (!(await recorder.start())) setError("No se pudo usar el micrófono."); }}>
                    <Mic className="size-3" /> Grabar
                  </Button>
                )}
                <input
                  type="file" aria-label="Archivo de audio" accept=".ogg,.mp3,.m4a,.aac,.amr,audio/*" disabled={recorder.recording}
                  onChange={(e) => {
                    const audio = e.target.files?.[0] ?? null;
                    if (audio && audio.size > MAX_AUDIO_BYTES) { setError(ERRORS.audio_too_large); e.target.value = ""; return; }
                    setError(null);
                    setDraft({ ...draft, audio });
                  }}
                />
              </div>
              <p className="text-muted-foreground">
                {draft.audio ? `Audio listo: ${draft.audio.name}` : draft.editing ? "Se conserva el audio actual si no agregas otro." : "Graba o elige un audio."}
              </p>
              {draft.audio && !recorder.recording && <AudioPreview file={draft.audio} />}
            </div>
          )}
          <label className="block text-xs">
            Fecha y hora (Lima)
            <input
              type="datetime-local" className="mt-1 block w-full rounded-md border bg-background p-1.5 text-sm"
              value={draft.when} onChange={(e) => setDraft({ ...draft, when: e.target.value })}
            />
          </label>
          {sendAt && <p className="text-xs font-medium">Se enviará el {formatLima(sendAt)} (hora de Lima).</p>}
          {windowWarning && (
            <p className="text-xs text-amber-600">
              A esa hora la ventana de 24 horas de WhatsApp estará cerrada: solo saldrá si el cliente vuelve a escribir antes.
            </p>
          )}
          <div className="flex justify-end gap-2">
            <Button type="button" size="sm" variant="ghost" onClick={close}>Descartar</Button>
            <Button type="button" size="sm" disabled={!sendAt || needsContent || saving || recorder.recording} onClick={() => void save()}>
              {draft.editing ? "Guardar cambios" : "Programar"}
            </Button>
          </div>
        </div>
      )}

      {data.messages.length === 0 ? (
        <p className="text-xs text-muted-foreground">No hay mensajes programados.</p>
      ) : (
        <ul className="space-y-2">
          {data.messages.map((m) => (
            <li key={m.id} className="space-y-1 rounded-lg border p-2 text-xs">
              <div className="flex justify-between gap-2">
                <span className="font-medium">{formatLima(m.send_at)}</span>
                <span className="font-semibold">{STATUS_LABEL[m.status]}</span>
              </div>
              {m.kind === "text" ? (
                <p className="whitespace-pre-wrap break-words">{m.body}</p>
              ) : (
                <div className="space-y-1">
                  <p>🎤 {m.voice ? "Nota de voz" : "Audio"}</p>
                  {m.audio_available && <audio controls preload="none" className="w-full" src={`${URL_BASE}/${m.id}/audio`} />}
                </div>
              )}
              {reasonLabel(m.status, m.reason) && <p className="text-amber-600">{reasonLabel(m.status, m.reason)}</p>}
              {m.status === "not_sent" && m.failure_detail && <p className="text-muted-foreground">Detalle: {m.failure_detail}</p>}
              <div className="flex items-center justify-between gap-2">
                <span className="text-muted-foreground">{m.created_by_name}</span>
                {m.status === "scheduled" && !draft && (
                  <span className="flex gap-1">
                    {data.enabled && <Button type="button" size="sm" variant="ghost" onClick={() => edit(m)}>Editar</Button>}
                    <Button type="button" size="sm" variant="ghost" onClick={() => void cancel(m)}>Cancelar mensaje</Button>
                  </span>
                )}
              </div>
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}

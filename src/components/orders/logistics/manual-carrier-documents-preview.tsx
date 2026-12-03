"use client";

import { useEffect, useState } from "react";
import { FileText, Loader2, Truck } from "lucide-react";
import { Button } from "@/components/ui/button";
import { api } from "@/components/orders/logistics/api";

// Dedicated read-only panel for manually tracked agencies. No Shalom API,
// payment mutations, document upload, WhatsApp actions or external links
// are triggered automatically. NOT mounted until local QA validates the flow.
type Mode = { tracking_mode: "shalom" | "manual"; manual_agency_name: string | null };
type Document = { id: string; original_filename: string; mime_type: string; created_at: string };
type View =
  | { state: "loading" }
  | { state: "hidden" }
  | { state: "error"; reason: string }
  | { state: "manual"; agency: string; documents: Document[] };

export function ManualCarrierDocumentsPreview({ orderId }: { orderId: string }) {
  const [view, setView] = useState<View>({ state: "loading" });
  const [openingId, setOpeningId] = useState<string | null>(null);
  const [documentLink, setDocumentLink] = useState<{ id: string; url: string } | null>(null);
  const [openError, setOpenError] = useState("");
  useEffect(() => {
    let cancelled = false;
    const run = async () => {
      const mode = await api<Mode>(`/api/orders/logistics/orders/${orderId}/tracking-mode`);
      if (cancelled) return;
      if ([401, 403, 404].includes(mode.status)) { setView({ state: "hidden" }); return; }
      if (!mode.ok) { setView({ state: "error", reason: "No se pudo consultar el seguimiento." }); return; }
      if (mode.body.tracking_mode === "shalom") { setView({ state: "hidden" }); return; }
      if (mode.body.tracking_mode !== "manual" || !mode.body.manual_agency_name?.trim()) {
        setView({ state: "error", reason: "Modalidad de seguimiento inválida." });
        return;
      }
      const docs = await api<{ documents: Document[] }>(
        `/api/orders/logistics/orders/${orderId}/manual-carrier-documents`,
      );
      if (cancelled) return;
      if (!docs.ok || !Array.isArray(docs.body.documents)) {
        setView({ state: "error", reason: "No se pudieron consultar las boletas logísticas." });
        return;
      }
      setView({ state: "manual", agency: mode.body.manual_agency_name, documents: docs.body.documents });
    };
    void run();
    return () => { cancelled = true; };
  }, [orderId]);

  const prepareDocument = async (documentId: string) => {
    if (openingId !== null) return;
    setOpeningId(documentId);
    setOpenError("");
    setDocumentLink(null);
    const result = await api<{ url: string; expires_in: number }>(
      `/api/orders/logistics/orders/${orderId}/manual-carrier-documents/${documentId}/url`,
    );
    setOpeningId(null);
    if (!result.ok || typeof result.body.url !== "string") {
      setOpenError("No se pudo obtener la boleta. Inténtalo nuevamente.");
      return;
    }
    try {
      const parsed = new URL(result.body.url, window.location.origin);
      const localHttp = parsed.protocol === "http:" && ["localhost", "127.0.0.1"].includes(parsed.hostname);
      if (parsed.protocol !== "https:" && !localHttp) throw new Error("unsafe_url");
      setDocumentLink({ id: documentId, url: parsed.href });
    } catch {
      setOpenError("El enlace recibido no es válido.");
    }
  };

  if (view.state === "hidden") return null;
  if (view.state === "loading") return <p className="flex items-center gap-2 text-xs text-muted-foreground" role="status"><Loader2 className="size-3 animate-spin" />Consultando boletas…</p>;
  if (view.state === "error") return <p className="text-xs text-destructive" role="alert">{view.reason}</p>;
  return (
    <section className="space-y-3 rounded-lg border border-border p-3" aria-label="Seguimiento manual de otra agencia">
      <h5 className="flex items-center gap-2 text-xs font-semibold"><Truck className="size-4" />Otras agencias — {view.agency}</h5>
      <p className="text-[11px] text-muted-foreground">Seguimiento manual. La boleta logística no sustituye el voucher de pago.</p>
      <div className="space-y-2">
        <p className="flex items-center gap-2 text-xs font-semibold"><FileText className="size-4" />Boletas de transporte</p>
        {view.documents.length === 0 && <p className="text-xs text-muted-foreground">Aún no hay boletas registradas.</p>}
        {view.documents.map((doc) => (
          <div key={doc.id} className="flex items-center justify-between gap-2 rounded-md border border-border p-2">
            <span className="min-w-0 truncate text-xs">{doc.original_filename}</span>
            {documentLink?.id === doc.id ? (
              <a href={documentLink.url} target="_blank" rel="noopener noreferrer"
                className="shrink-0 rounded-md border border-input px-2 py-1 text-xs hover:bg-accent">
                Abrir boleta
              </a>
            ) : (
              <Button type="button" variant="outline" size="sm" className="h-7 text-xs"
                disabled={openingId !== null} onClick={() => void prepareDocument(doc.id)}>
                {openingId === doc.id ? "Consultando…" : "Ver"}
              </Button>
            )}
          </div>
        ))}
      </div>
      {openError && <p role="alert" className="text-xs text-destructive">{openError}</p>}
      <p className="text-[11px] text-amber-400">Vista previa: subir, enviar, embalar y finalizar siguen deshabilitados hasta completar QA local.</p>
    </section>
  );
}

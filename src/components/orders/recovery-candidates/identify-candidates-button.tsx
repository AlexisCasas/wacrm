"use client";

// F3-04A: the one control that creates candidates, and only when a person presses it. It authorises nothing.
import { useState } from "react";
import { useLocale } from "next-intl";

import { Button } from "@/components/ui/button";

const COPY = {
  es: {
    run: "Buscar candidatos ahora",
    done: (created: number, evaluated: number) => `${evaluated} pedidos evaluados, ${created} candidatos nuevos. La lista se actualizó.`,
    more: "Quedan más por evaluar: vuelve a pulsar.",
    disabled: "La identificación está desactivada para esta cuenta o no tienes permiso.",
    failed: "No se pudo evaluar. Inténtalo más tarde.",
  },
  en: {
    run: "Look for candidates now",
    done: (created: number, evaluated: number) => `${evaluated} orders evaluated, ${created} new candidates. The list was refreshed.`,
    more: "There are more to evaluate: press again.",
    disabled: "Identification is off for this account or you lack permission.",
    failed: "Could not evaluate. Try again later.",
  },
};

export function IdentifyCandidatesButton({ onDone }: { onDone: () => void }) {
  const t = useLocale().startsWith("es") ? COPY.es : COPY.en;
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);

  const run = async () => {
    setBusy(true);
    setMessage(null);
    try {
      const res = await fetch("/api/orders/recovery-candidates/identify", { method: "POST", headers: { "content-type": "application/json" }, body: "{}" });
      if (res.ok) {
        const body = (await res.json()) as { created: number; evaluated: number; more: boolean };
        setMessage(`${t.done(body.created, body.evaluated)}${body.more ? ` ${t.more}` : ""}`);
        onDone();
      } else setMessage(res.status === 403 ? t.disabled : t.failed);
    } catch {
      setMessage(t.failed);
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="flex flex-wrap items-center gap-3">
      <Button type="button" size="sm" variant="outline" disabled={busy} onClick={() => void run()}>{t.run}</Button>
      {message && <p role="status" className="text-sm text-muted-foreground">{message}</p>}
    </div>
  );
}

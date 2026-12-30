"use client";

import { useEffect, useRef, useState, type DragEvent } from "react";
import { useLocale, useTranslations } from "next-intl";
import { toast } from "sonner";
import { FileText, Loader2, MoreHorizontal, Pencil, Trash2, Upload, Check, Info } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { DropdownMenu, DropdownMenuContent, DropdownMenuItem, DropdownMenuSeparator, DropdownMenuTrigger } from "@/components/ui/dropdown-menu";
import { ACCEPTED_FILES, newRequestKey, notifyLogisticsChanged, postJson, type DocumentView, type LogisticsStatus } from "@/components/orders/logistics/api";
import { limaDateTime, useErrorText } from "@/components/orders/logistics/shared";
import { VoucherReviewDialog } from "@/components/orders/logistics/voucher-review-dialog";

// VOUCHER of one order. Uploading from the order means the order is KNOWN: no matching, the voucher is associated directly and the automatic
// reading only helps to check it. Once packaging starts the voucher is closed (the server refuses new ones too).

// Draft = amber (dashed), in review = blue, validated = green: three states a person can tell apart at a glance.
const TONE: Record<DocumentView["status"], string> = {
  draft: "border-amber-500/40 bg-amber-500/10 text-amber-300",
  discarded: "border-border bg-muted/60 text-muted-foreground",
  pending_review: "border-sky-500/30 bg-sky-500/10 text-sky-300",
  validated: "border-emerald-500/30 bg-emerald-500/10 text-emerald-400",
  rejected: "border-red-500/30 bg-red-500/10 text-red-300",
  superseded: "border-border bg-muted/60 text-muted-foreground",
  active: "border-emerald-500/30 bg-emerald-500/10 text-emerald-400",
};

export function VoucherSection({ orderId, status, vouchers, onChanged, simplified = false }: { orderId: string; status: LogisticsStatus; vouchers: DocumentView[]; onChanged: () => void; simplified?: boolean }) {
  const t = useTranslations("OrderLogistics");
  const locale = useLocale();
  const errorText = useErrorText();
  const input = useRef<HTMLInputElement | null>(null);
  // One key per upload INTENT: a double click or a retry of the same file reuses it (the server answers the same document).
  const pending = useRef<{ file: File; key: string } | null>(null);
  const [uploading, setUploading] = useState(false);
  const [reviewing, setReviewing] = useState<string | null>(null);
  // DRAFTS: a picked file waits in a preview dialog until the person saves it as a draft or cancels. Nothing is sent before that.
  const draftInput = useRef<HTMLInputElement | null>(null);
  const [draftFile, setDraftFile] = useState<File | null>(null);
  const draftKey = useRef<string>("");
  const [draftPreview, setDraftPreview] = useState<string | null>(null);
  const [savingDraft, setSavingDraft] = useState(false);
  const [busyDoc, setBusyDoc] = useState<string | null>(null);
  const [confirmDelete, setConfirmDelete] = useState<DocumentView | null>(null);
  const [confirmRemove, setConfirmRemove] = useState<DocumentView | null>(null);
  const locked = status === "packing" || status === "ready_for_dispatch";
  // Drag & drop reuses onPick/send (same key, same server validation and permissions). The counter absorbs enter/leave on child elements.
  const [dragging, setDragging] = useState(false);
  const depth = useRef(0);
  const hasFiles = (e: DragEvent) => Array.from(e.dataTransfer?.types ?? []).includes("Files");
  // A file dropped OUTSIDE a voucher zone must not make the browser open it (and lose the screen). Only file drags, never inside a zone or a native file input.
  useEffect(() => {
    if (locked) return;
    const guard = (e: globalThis.DragEvent) => {
      if (!Array.from(e.dataTransfer?.types ?? []).includes("Files")) return;
      const target = e.target instanceof Element ? e.target : null;
      if (target?.closest("[data-voucher-dropzone], input[type=file]")) return;
      e.preventDefault();
      if (e.dataTransfer) e.dataTransfer.dropEffect = "none";
    };
    window.addEventListener("dragover", guard);
    window.addEventListener("drop", guard);
    return () => {
      window.removeEventListener("dragover", guard);
      window.removeEventListener("drop", guard);
    };
  }, [locked]);
  // The draft / delete dialogs render in portals, but React still bubbles their events to this <section>: only a drag over the section's OWN DOM counts.
  const inside = (e: DragEvent) => e.target instanceof Node && e.currentTarget.contains(e.target);
  const onDrag = (e: DragEvent) => {
    if (locked || !hasFiles(e) || !inside(e)) return;
    e.preventDefault();
    if (e.type === "dragenter") depth.current += 1;
    if (e.type === "dragleave") depth.current = Math.max(0, depth.current - 1);
    setDragging(e.type === "dragenter" || e.type === "dragover" || depth.current > 0);
  };
  const onDrop = (e: DragEvent) => {
    if (locked || !hasFiles(e) || !inside(e)) return;
    e.preventDefault();
    e.stopPropagation();
    depth.current = 0;
    setDragging(false);
    const files = Array.from(e.dataTransfer.files);
    if (files.length !== 1) return void toast.error(t("dropOneFile"));
    if (!ACCEPTED_FILES.split(",").includes(files[0].type)) return void toast.error(errorText("unsupported_file_type"));
    onPick(files[0]);
  };

  const send = async (file: File, key: string, allowDuplicate: boolean) => {
    setUploading(true);
    const form = new FormData();
    form.set("file", file);
    form.set("request_key", key);
    form.set("order_id", orderId);
    if (allowDuplicate) form.set("allow_duplicate", "true");
    let res: Response | null = null;
    try {
      res = await fetch("/api/orders/logistics/documents", { method: "POST", body: form });
    } catch {
      res = null;
    }
    setUploading(false);
    const body = res ? ((await res.json().catch(() => ({}))) as { error?: string; document?: DocumentView }) : { error: "network_error" };
    if (res?.ok && body.document) {
      pending.current = null;
      toast.success(t("uploadedToast"));
      onChanged();
      notifyLogisticsChanged(orderId);
      setReviewing(body.document.id);
      return;
    }
    if (body.error === "duplicate" && !allowDuplicate && window.confirm(t("duplicateConfirm"))) {
      await send(file, key, true);
      return;
    }
    toast.error(errorText(body.error));
  };

  const onPick = (file: File | undefined) => {
    if (!file || uploading) return;
    if (pending.current?.file.name !== file.name || pending.current.file.size !== file.size) pending.current = { file, key: newRequestKey() };
    void send(file, pending.current.key, false);
  };

  // The preview URL is created when the file is picked and revoked when the dialog closes (never left alive).
  const openDraft = (file: File) => {
    setDraftPreview(file.type.startsWith("image/") ? URL.createObjectURL(file) : null);
    setDraftFile(file);
  };
  const closeDraft = () => {
    setDraftPreview((url) => {
      if (url) URL.revokeObjectURL(url);
      return null;
    });
    setDraftFile(null);
  };

  const onPickDraft = (file: File | undefined) => {
    if (!file || savingDraft) return;
    draftKey.current = newRequestKey();
    openDraft(file);
  };

  // The key lives as long as the dialog: a double click or a retry after a network error reuses it (the server answers the same document).
  const saveDraft = async (allowDuplicate = false): Promise<void> => {
    if (!draftFile || savingDraft) return;
    setSavingDraft(true);
    const form = new FormData();
    form.set("file", draftFile);
    form.set("request_key", draftKey.current);
    form.set("order_id", orderId);
    form.set("as_draft", "true");
    if (allowDuplicate) form.set("allow_duplicate", "true");
    let res: Response | null = null;
    try {
      res = await fetch("/api/orders/logistics/documents", { method: "POST", body: form });
    } catch {
      res = null;
    }
    const body = res ? ((await res.json().catch(() => ({}))) as { error?: string; document?: DocumentView }) : { error: "network_error" };
    setSavingDraft(false);
    if (res?.ok && body.document) {
      closeDraft();
      toast.success(t("draftSavedToast"));
      onChanged();
      notifyLogisticsChanged(orderId);
      return;
    }
    if (body.error === "duplicate" && !allowDuplicate && window.confirm(t("duplicateConfirm"))) {
      await saveDraft(true);
      return;
    }
    toast.error(errorText(body.error));
  };

  const transition = async (doc: DocumentView, action: "submit" | "discard") => {
    if (busyDoc) return;
    setBusyDoc(doc.id);
    const res = await postJson(`/api/orders/logistics/documents/${doc.id}/draft`, { action, expected_row_version: doc.row_version });
    setBusyDoc(null);
    if (!res.ok) {
      toast.error(errorText(res.body.error === "stale" ? "stale" : res.body.error));
      onChanged();
      return;
    }
    toast.success(action === "submit" ? t("draftSubmittedToast") : t("draftDeletedToast"));
    setConfirmDelete(null);
    onChanged();
    notifyLogisticsChanged(orderId);
  };

  // A file still in review never became the voucher of the order: removing it is the existing "reject" (kept as history, nothing is sent).
  const remove = async (doc: DocumentView) => {
    if (busyDoc) return;
    setBusyDoc(doc.id);
    const res = await postJson(`/api/orders/logistics/documents/${doc.id}/review`, { action: "reject", expected_row_version: doc.row_version });
    setBusyDoc(null);
    setConfirmRemove(null);
    if (!res.ok) {
      toast.error(errorText(res.body.error));
      onChanged();
      return;
    }
    toast.success(t("removedToast"));
    onChanged();
    notifyLogisticsChanged(orderId);
  };

  return (
    <section
      className={`relative space-y-3 ${dragging ? "rounded-lg ring-2 ring-primary/60" : ""}`}
      aria-labelledby={`voucher-${orderId}`}
      data-voucher-dropzone={locked ? undefined : ""}
      onDragEnter={onDrag}
      onDragOver={onDrag}
      onDragLeave={onDrag}
      onDrop={onDrop}
    >
      {dragging ? (
        <div className="pointer-events-none absolute inset-0 z-10 flex items-center justify-center rounded-lg bg-background/85 text-sm font-medium text-foreground">{t("dropHere")}</div>
      ) : null}
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h4 id={`voucher-${orderId}`} className="flex items-center gap-2 text-sm font-semibold text-foreground">
          <FileText className="size-4 text-muted-foreground" aria-hidden />
          {t("voucherTitle")}
        </h4>
        {!locked ? (
          <>
            <input
              ref={input}
              type="file"
              accept={ACCEPTED_FILES}
              className="sr-only"
              aria-label={t("uploadVoucher")}
              onChange={(e) => {
                onPick(e.target.files?.[0]);
                e.target.value = "";
              }}
            />
            <Button type="button" size="sm" variant="outline" className="h-7 gap-1 text-[11px]" disabled={uploading} onClick={() => input.current?.click()}>
              {uploading ? <Loader2 className="size-3 animate-spin" /> : <Upload className="size-3" aria-hidden />}
              {t("uploadVoucher")}
            </Button>
            <input
              ref={draftInput}
              type="file"
              accept={ACCEPTED_FILES}
              className="sr-only"
              aria-label={t("saveDraft")}
              onChange={(e) => {
                onPickDraft(e.target.files?.[0]);
                e.target.value = "";
              }}
            />
            <Button type="button" size="sm" variant="ghost" className="h-7 gap-1 text-[11px]" disabled={uploading || savingDraft} onClick={() => draftInput.current?.click()}>
              {t("saveDraft")}
            </Button>
          </>
        ) : null}
      </div>

      {vouchers.length === 0 ? (
        <p className="text-xs text-muted-foreground">{t("noVouchers")}</p>
      ) : (
        <ul className="space-y-1.5">
          {vouchers.map((v) => (
            <li key={v.id} className="rounded-lg border border-border px-3 py-2">
              <div className="flex items-center justify-between gap-2">
              <div className="min-w-0">
                <p className="truncate text-[13px] font-medium text-foreground">{v.original_filename}</p>
                <p className="text-[11px] text-muted-foreground">
                  {v.version ? `${t("version", { n: v.version })} · ` : ""}
                  {limaDateTime(v.created_at, locale)}
                </p>
              </div>
              <div className="flex shrink-0 items-center gap-2">
                <span className={`inline-flex items-center gap-1 rounded-full border px-2 py-0.5 text-[11px] font-medium ${TONE[v.status]}`}>
                  {v.status === "draft" ? <Pencil className="size-3" aria-hidden /> : null}
                  {t(`docStatus.${v.status}`)}
                </span>
                <Button type="button" size="sm" variant="ghost" className="h-7 px-2 text-[11px]" onClick={() => setReviewing(v.id)}>
                  {v.status === "pending_review" ? t("review") : t("view")}
                </Button>
                  <DropdownMenu>
                    <DropdownMenuTrigger className="inline-flex size-7 items-center justify-center rounded-md hover:bg-muted/70 focus:outline-none" aria-label={t("moreActions")} disabled={busyDoc === v.id}>
                      {busyDoc === v.id ? <Loader2 className="size-3.5 animate-spin" /> : <MoreHorizontal className="size-4" aria-hidden />}
                    </DropdownMenuTrigger>
                    <DropdownMenuContent align="end" sideOffset={4} className="min-w-44">
                      {v.status === "draft" && !locked ? (
                        <>
                          <DropdownMenuItem onClick={() => void transition(v, "submit")}>
                            <Check aria-hidden />
                            {t("submitDraft")}
                          </DropdownMenuItem>
                          <DropdownMenuItem onClick={() => setReviewing(v.id)}>
                            <Pencil aria-hidden />
                            {t("editDetail")}
                          </DropdownMenuItem>
                          <DropdownMenuSeparator />
                          <DropdownMenuItem variant="destructive" onClick={() => setConfirmDelete(v)}>
                            <Trash2 aria-hidden />
                            {t("deleteDraft")}
                          </DropdownMenuItem>
                        </>
                      ) : (
                        <>
                          <DropdownMenuItem onClick={() => setReviewing(v.id)}>{t("viewDetail")}</DropdownMenuItem>
                          {v.status === "pending_review" ? (
                            <DropdownMenuItem variant="destructive" onClick={() => setConfirmRemove(v)}>
                              <Trash2 aria-hidden />
                              {t("removeVoucher")}
                            </DropdownMenuItem>
                          ) : null}
                        </>
                      )}
                    </DropdownMenuContent>
                  </DropdownMenu>
              </div>
              </div>
              {v.status === "draft" && !locked ? (
                <p className="mt-2 flex items-start gap-2 rounded-md border border-border bg-muted/30 px-2.5 py-2 text-[11px] text-muted-foreground">
                  <Info className="mt-px size-3.5 shrink-0 text-primary" aria-hidden />
                  {t("draftNote")}
                </p>
              ) : null}
            </li>
          ))}
        </ul>
      )}
      {locked ? <p className="text-[11px] text-muted-foreground">{t(simplified ? "vouchersClosedSimplified" : "vouchersClosed")}</p> : null}

      <Dialog open={draftFile !== null} onOpenChange={(o) => !o && !savingDraft && closeDraft()}>
        <DialogContent className="sm:max-w-md">
          <DialogHeader>
            <DialogTitle>{t("draftDialogTitle")}</DialogTitle>
            <DialogDescription>{t("draftDialogHint")}</DialogDescription>
          </DialogHeader>
          {draftFile ? (
            <div className="space-y-2">
              <p className="text-xs text-muted-foreground">{t("draftFile")}</p>
              <p className="truncate text-sm font-medium text-foreground">{draftFile.name}</p>
              <div className="flex min-h-32 items-center justify-center overflow-hidden rounded-lg border border-border bg-muted/30">
                {draftPreview ? (
                  // eslint-disable-next-line @next/next/no-img-element
                  <img src={draftPreview} alt={draftFile.name} className="max-h-60 w-full object-contain" />
                ) : (
                  <p className="px-3 text-center text-xs text-muted-foreground">{t("draftNoPreview")}</p>
                )}
              </div>
            </div>
          ) : null}
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" disabled={savingDraft} onClick={closeDraft}>
              {t("cancel")}
            </Button>
            <Button type="button" disabled={savingDraft} onClick={() => void saveDraft()}>
              {savingDraft ? <Loader2 className="size-4 animate-spin" /> : null}
              {t("saveDraft")}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={confirmDelete !== null} onOpenChange={(o) => !o && busyDoc === null && setConfirmDelete(null)}>
        <DialogContent className="sm:max-w-sm">
          <DialogHeader>
            <DialogTitle>{t("deleteDraftTitle")}</DialogTitle>
            <DialogDescription>{t("deleteDraftBody")}</DialogDescription>
          </DialogHeader>
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" disabled={busyDoc !== null} onClick={() => setConfirmDelete(null)}>
              {t("cancel")}
            </Button>
            <Button type="button" variant="destructive" disabled={busyDoc !== null} onClick={() => confirmDelete && void transition(confirmDelete, "discard")}>
              {busyDoc !== null ? <Loader2 className="size-4 animate-spin" /> : null}
              {t("confirmDelete")}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={confirmRemove !== null} onOpenChange={(o) => !o && busyDoc === null && setConfirmRemove(null)}>
        <DialogContent className="sm:max-w-sm">
          <DialogHeader>
            <DialogTitle>{t("removeVoucher")}</DialogTitle>
            <DialogDescription>{t("removeVoucherBody")}</DialogDescription>
          </DialogHeader>
          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" disabled={busyDoc !== null} onClick={() => setConfirmRemove(null)}>
              {t("cancel")}
            </Button>
            <Button type="button" variant="destructive" disabled={busyDoc !== null} onClick={() => confirmRemove && void remove(confirmRemove)}>
              {busyDoc !== null ? <Loader2 className="size-4 animate-spin" /> : null}
              {t("removeVoucher")}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <VoucherReviewDialog documentId={reviewing} onClose={() => setReviewing(null)} onChanged={onChanged} />
    </section>
  );
}

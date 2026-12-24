"use client";

import { ContactPhoneLine } from "@/components/contacts/contact-phone-line";
import { InboxContactFields } from "./contact-fields-editor";
import { ContactAutomationToggle } from "./contact-automation-toggle";
import { ContactAdOrigin } from "./contact-ad-origin";
import { contactLabel, hasPhone } from "@/lib/contacts/display";
import { useState, useEffect, useCallback } from "react";
import { createClient } from "@/lib/supabase/client";
import { useAuth } from "@/hooks/use-auth";
import { cn } from "@/lib/utils";
import type { Contact, Deal, ContactNote, Tag } from "@/types";
import {
  Phone,
  Mail,
  Copy,
  Check,
  User,
  DollarSign,
  StickyNote,
  Plus,
  ChevronDown,
  NotebookPen,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { ScrollArea } from "@/components/ui/scroll-area";
import { format } from "date-fns";
import { useTranslations } from "next-intl";
import { useDateFnsLocale } from "@/lib/date-locale";
import { ConfirmOrderButton } from "@/components/orders/confirm-order-button";
import { ScheduledMessagesSection } from "@/components/orders/scheduled-messages/scheduled-messages-section";
import { ContactTagsSection } from "./contact-tags-section";
import { OrderHistory } from "@/components/orders/order-history";
import { ConversationFinancials } from "@/components/orders/payments/conversation-financials";
import { DeriveToCommercial } from "./derive-to-commercial";

interface ContactSidebarProps {
  contact: Contact | null;
  /**
   * Fired after a tag assign/remove/create has ALREADY persisted
   * successfully — never optimistically. The Inbox page (the only
   * current caller) uses this to patch `conversations`/`activeContact`/
   * `activeConversation` so ConversationList's badges and its tag
   * filter stay consistent without a refetch. See
   * docs/P3_TAGS_INBOX_AUDIT.md sections M/N.
   */
  onTagsChanged?: (contactId: string, tags: Tag[]) => void;
  /**
   * Fired once a brand-new tag DEFINITION has been persisted (never on
   * assigning/removing an existing one). The Inbox page uses this to
   * bump ConversationList's tag-catalog fetch so the new tag appears
   * in the filter dropdown immediately, without waiting for a
   * reconnect/visibility resync. See docs/P3_TAGS_INBOX_AUDIT.md
   * section N (immediate filter availability).
   */
  onTagCreated?: (tag: Tag) => void;
  /** Open conversation, attached to a confirmed order when the agent presses "Confirmar pedido". */
  conversationId?: string | null;
  /** Patch the Inbox's active contact after a successful standard-field edit. */
  onContactUpdated?: (contact: Contact) => void;
}

export function ContactSidebar({ contact, onTagsChanged, onTagCreated, onContactUpdated, conversationId }: ContactSidebarProps) {
  const tSidebar = useTranslations("Inbox.sidebar");
  const tThread = useTranslations("Inbox.messageThread");
  const dateFnsLocale = useDateFnsLocale();

  const { accountId, canSendMessages } = useAuth();
  const [copied, setCopied] = useState(false);
  const [deals, setDeals] = useState<Deal[]>([]);
  const [notes, setNotes] = useState<ContactNote[]>([]);
  const [newNote, setNewNote] = useState("");
  const [addingNote, setAddingNote] = useState(false);
  const [fieldsOpen, setFieldsOpen] = useState(false);

  const fetchContactData = useCallback(async () => {
    if (!contact) return;

    const supabase = createClient();

    // Deals and notes only — tags come from the `contact` prop.
    const [dealsRes, notesRes] = await Promise.all([
      supabase
        .from("deals")
        .select("*, stage:pipeline_stages(*)")
        .eq("contact_id", contact.id)
        .order("created_at", { ascending: false }),
      supabase
        .from("contact_notes")
        .select("*")
        .eq("contact_id", contact.id)
        .order("created_at", { ascending: false }),
    ]);

    if (dealsRes.data) setDeals(dealsRes.data);
    if (notesRes.data) setNotes(notesRes.data);
  }, [contact]);

  // Load on contact change. setDeals/setNotes run inside an async
  // Supabase callback, not synchronously in the effect body.
  useEffect(() => {
    void Promise.resolve().then(fetchContactData);
  }, [fetchContactData]);

  const handleCopyPhone = useCallback(async () => {
    if (!contact || !hasPhone(contact)) return;
    await navigator.clipboard.writeText(contact.phone);
    setCopied(true);
    setTimeout(() => setCopied(false), 2000);
    // Dep is the whole `contact` object (not `contact?.phone`) so the
    // React Compiler's inference agrees with the manual dep list —
    // fixes the `preserve-manual-memoization` lint error.
  }, [contact]);

  const handleAddNote = useCallback(async () => {
    if (!contact || !newNote.trim()) return;
    if (!accountId) return;
    setAddingNote(true);

    const supabase = createClient();
    const {
      data: { session },
    } = await supabase.auth.getSession();
    const user = session?.user;

    const { data, error } = await supabase
      .from("contact_notes")
      .insert({
        contact_id: contact.id,
        account_id: accountId,
        user_id: user?.id,
        note_text: newNote.trim(),
      })
      .select()
      .single();

    if (!error && data) {
      setNotes((prev) => [data, ...prev]);
      setNewNote("");
    }
    setAddingNote(false);
  }, [contact, newNote, accountId]);

  if (!contact) {
    return (
      <div className="flex h-full w-70 items-center justify-center border-l border-border bg-card">
        <p className="text-sm text-muted-foreground">{tThread("selectConversation")}</p>
      </div>
    );
  }

  const displayName = contactLabel(contact);
  const initials = displayName.charAt(0).toUpperCase();

  return (
    <div className="flex h-full min-h-0 w-70 flex-col border-l border-border bg-card">
      <ScrollArea className="min-h-0 flex-1">
        <div className="p-4">
          {/* Contact Info */}
          <div className="flex flex-col items-center text-center">
            <div className="flex h-16 w-16 items-center justify-center rounded-full bg-muted text-lg font-semibold text-foreground">
              {contact.avatar_url ? (
                <img
                  src={contact.avatar_url}
                  alt={displayName}
                  className="h-16 w-16 rounded-full object-cover"
                />
              ) : (
                initials
              )}
            </div>
            <h3 className="mt-3 text-sm font-semibold text-foreground">
              {displayName}
            </h3>
            {contact.company && (
              <p className="text-xs text-muted-foreground">{contact.company}</p>
            )}
            {canSendMessages && (
              <div className="mt-3 w-full">
                <ConfirmOrderButton contact={contact} conversationId={conversationId} />
                <OrderHistory key={conversationId ?? "none"} conversationId={conversationId} />
                <ConversationFinancials key={`fin-${conversationId ?? "none"}`} conversationId={conversationId} />
                <DeriveToCommercial key={`routing-${conversationId ?? "none"}`} conversationId={conversationId} />
                {conversationId && (
                  <div className="mt-2">
                    <ScheduledMessagesSection key={`scheduled-${conversationId}`} conversationId={conversationId} />
                  </div>
                )}
              </div>
            )}
          </div>

          {/* Phone */}
          <div className="mt-4 space-y-2">
            <button
              onClick={handleCopyPhone}
              className="flex w-full items-center gap-2 rounded-lg px-3 py-2 text-sm text-muted-foreground transition-colors hover:bg-muted"
            >
              <Phone className="h-4 w-4 text-muted-foreground" />
              <ContactPhoneLine className="flex-1 text-left" contact={contact} />
              {copied ? (
                <Check className="h-3 w-3 text-primary" />
              ) : (
                <Copy className="h-3 w-3 text-muted-foreground" />
              )}
            </button>

            {contact.email && (
              <div className="flex items-center gap-2 rounded-lg px-3 py-2 text-sm text-muted-foreground">
                <Mail className="h-4 w-4 text-muted-foreground" />
                <span className="truncate">{contact.email}</span>
              </div>
            )}
          </div>

          {/* Where the customer came from (Meta ad attribution) */}
          <ContactAdOrigin key={`ad-origin:${contact.id}`} contactId={contact.id} />

          {/* Divider */}
          <div className="my-4 border-t border-border" />

          {/* Per-contact pause of NEW keyword automations */}
          <ContactAutomationToggle key={contact.id} contactId={contact.id} />

          <div className="my-4 border-t border-border" />

          {/* Tags */}
          <ContactTagsSection
            contact={contact}
            onTagsChanged={onTagsChanged}
            onTagCreated={onTagCreated}
          />
          {/* Divider */}
          <div className="my-4 border-t border-border" />

          {/* Active Deals */}
          <div>
            <div className="flex items-center gap-2 px-1 text-xs font-medium uppercase tracking-wider text-muted-foreground">
              <DollarSign className="h-3 w-3" />
              {tSidebar("deals")}
            </div>
            <div className="mt-2 space-y-2">
              {deals.length === 0 ? (
                <p className="px-1 text-xs text-muted-foreground">{tSidebar("noDeals")}</p>
              ) : (
                deals.map((deal) => (
                  <div
                    key={deal.id}
                    className="rounded-lg bg-muted px-3 py-2"
                  >
                    <p className="text-sm font-medium text-foreground">
                      {deal.title}
                    </p>
                    <div className="mt-1 flex items-center justify-between text-xs text-muted-foreground">
                      <span>
                        {deal.currency ?? "$"}
                        {deal.value.toLocaleString()}
                      </span>
                      {deal.stage && (
                        <span
                          className="rounded-full px-1.5 py-0.5 text-[10px]"
                          style={{
                            backgroundColor: `${deal.stage.color}20`,
                            color: deal.stage.color,
                          }}
                        >
                          {deal.stage.name}
                        </span>
                      )}
                    </div>
                  </div>
                ))
              )}
            </div>
          </div>

          {/* Divider */}
          <div className="my-4 border-t border-border" />

          {/* Notes */}
          <div>
            <div className="flex items-center gap-2 px-1 text-xs font-medium uppercase tracking-wider text-muted-foreground">
              <StickyNote className="h-3 w-3" />
              {tSidebar("notes")}
            </div>
            <div className="mt-2">
              <div className="flex gap-2">
                <textarea
                  value={newNote}
                  onChange={(e) => setNewNote(e.target.value)}
                  placeholder={tSidebar("addNotePlaceholder")}
                  rows={2}
                  className="flex-1 resize-none rounded-lg border border-border bg-muted px-3 py-2 text-xs text-foreground placeholder-muted-foreground outline-none focus:border-primary/50"
                />
                <Button
                  size="sm"
                  className="h-auto bg-primary px-2 hover:bg-primary/90"
                  onClick={handleAddNote}
                  disabled={!newNote.trim() || addingNote}
                >
                  <Plus className="h-3 w-3" />
                </Button>
              </div>

              <div className="mt-2 space-y-2">
                {notes.map((note) => (
                  <div
                    key={note.id}
                    className="rounded-lg bg-muted px-3 py-2"
                  >
                    <p className="whitespace-pre-wrap text-xs text-muted-foreground">
                      {note.note_text}
                    </p>
                    <p className="mt-1 text-[10px] text-muted-foreground">
                      {format(new Date(note.created_at), "MMM d, yyyy HH:mm", { locale: dateFnsLocale })}
                    </p>
                  </div>
                ))}
              </div>
            </div>
          </div>

          {/* Standard and custom contact values, under Notes in the
              existing sidebar scroll area; no new full-screen dialog. */}
          <div className="my-4 border-t border-border" />
          <section aria-label={tSidebar("fieldsTitle")}>
            <button
              type="button"
              aria-expanded={fieldsOpen}
              onClick={() => setFieldsOpen((current) => !current)}
              className="flex w-full items-center justify-between gap-2 rounded-md px-1 py-1 text-xs font-medium uppercase tracking-wider text-muted-foreground hover:bg-muted hover:text-foreground"
            >
              <span className="flex items-center gap-2">
                <NotebookPen className="h-3.5 w-3.5" />
                {tSidebar("fieldsTitle")}
              </span>
              <ChevronDown className={cn("h-4 w-4 transition-transform", fieldsOpen && "rotate-180")} />
            </button>
            {fieldsOpen && (
              <InboxContactFields
                key={contact.id}
                contact={contact}
                onContactUpdated={onContactUpdated}
              />
            )}
          </section>
        </div>
      </ScrollArea>
    </div>
  );
}

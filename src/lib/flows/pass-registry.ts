/**
 * Which contacts have a Flow being handled or advanced RIGHT NOW in this process.
 *
 * A run's cursor is only persisted when it suspends, so while a long sequence is going out an inbound message would be answered from the OLD
 * cursor: a second tap would start the same sequence again. The dispatcher claims the contact synchronously and, if the contact is already
 * claimed and the cursor is still a question (buttons, list, input), only records the message.
 *
 * Limit: in memory, so it covers one application process (the current deployment). A restart empties it, which is right: the passes died too.
 */
// On globalThis: the webhook, the waits cron and the recovery cron are separate route bundles of the SAME process and must see one map.
const holder = globalThis as typeof globalThis & { __flowBusyContacts?: Map<string, number> };
const busy = (holder.__flowBusyContacts ??= new Map<string, number>());

const key = (accountId: string, contactId: string) => `${accountId}:${contactId}`;

export function isContactBusy(accountId: string, contactId: string): boolean {
  return busy.has(key(accountId, contactId));
}

/** Marks the contact busy until the returned function is called. Calls nest. */
export function claimContact(accountId: string, contactId: string): () => void {
  const k = key(accountId, contactId);
  busy.set(k, (busy.get(k) ?? 0) + 1);
  return () => {
    const left = (busy.get(k) ?? 1) - 1;
    if (left > 0) busy.set(k, left);
    else busy.delete(k);
  };
}

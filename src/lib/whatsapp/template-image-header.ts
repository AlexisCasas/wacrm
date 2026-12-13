/**
 * Send-time guard for approved templates whose HEADER is an IMAGE.
 *
 * Meta approves such a template with a *sample* image (a Resumable-Upload
 * handle) that is NOT reusable at send time, and the sync deliberately leaves
 * `header_media_url` empty. Every send therefore needs a fresh image chosen
 * by the sender. This module is the server-side rule used ONLY by the
 * dashboard send route (opt-in flag on the send core) so Flows, the public
 * API and the order automations — which supply their own media — are not
 * affected.
 *
 * Accepted media:
 *  - `headerMediaUrl`: an https URL of an object in THIS account's `chat-media`
 *    folder (`account-<accountId>/…`), i.e. what the Inbox uploader produces.
 *    A URL from another account, another bucket or another host is refused,
 *    so one account can never make Meta fetch (or expose) another's files.
 *  - `headerMediaId`: a Meta media id (digits only).
 */

export const TEMPLATE_IMAGE_BUCKET = 'chat-media';

export type TemplateImageHeaderCheck =
  | { ok: true }
  | { ok: false; code: 'image_required' | 'image_invalid'; message: string };

export const IMAGE_REQUIRED_MESSAGE =
  'This template has an image header: choose a photo to send with it.';
export const IMAGE_INVALID_MESSAGE =
  'The selected photo is not valid for this account. Upload it again and retry.';

function allowedHost(): string | null {
  const base = process.env.NEXT_PUBLIC_SUPABASE_URL;
  if (!base) return null;
  try {
    return new URL(base).host;
  } catch {
    return null;
  }
}

export function isAccountChatMediaUrl(url: unknown, accountId: string): boolean {
  if (typeof url !== 'string' || !accountId) return false;
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return false;
  }
  if (parsed.protocol !== 'https:') return false;
  const host = allowedHost();
  if (host && parsed.host !== host) return false;
  if (parsed.search || parsed.hash || parsed.username || parsed.password) return false;
  let path: string;
  try {
    path = decodeURIComponent(parsed.pathname);
  } catch {
    return false;
  }
  const prefix = `/storage/v1/object/public/${TEMPLATE_IMAGE_BUCKET}/account-${accountId}/`;
  if (!path.startsWith(prefix)) return false;
  const rest = path.slice(prefix.length);
  // No traversal out of the account folder.
  return rest.length > 0 && !rest.split('/').some((s) => s === '..' || s === '.');
}

function readString(obj: unknown, key: string): string | undefined {
  if (!obj || typeof obj !== 'object') return undefined;
  const v = (obj as Record<string, unknown>)[key];
  return typeof v === 'string' && v.trim() ? v.trim() : undefined;
}

export function checkTemplateImageHeader(args: {
  headerType: string | null | undefined;
  messageParams: unknown;
  accountId: string;
}): TemplateImageHeaderCheck {
  if (args.headerType !== 'image') return { ok: true };
  const url = readString(args.messageParams, 'headerMediaUrl');
  const id = readString(args.messageParams, 'headerMediaId');
  if (!url && !id) {
    return { ok: false, code: 'image_required', message: IMAGE_REQUIRED_MESSAGE };
  }
  if (id && !/^\d{5,32}$/.test(id)) {
    return { ok: false, code: 'image_invalid', message: IMAGE_INVALID_MESSAGE };
  }
  if (!id && !isAccountChatMediaUrl(url, args.accountId)) {
    return { ok: false, code: 'image_invalid', message: IMAGE_INVALID_MESSAGE };
  }
  return { ok: true };
}

/**
 * The dashboard's per-send IMAGE link, suitable for the message history.
 * The Meta builder prefers an ID over a link, so do not claim that a URL
 * was sent when an ID was supplied. Never use the template's sample image.
 * Require a configured storage host for persistence; if unavailable, leave
 * history without a reference rather than trusting an arbitrary host.
 */
export function templateImageHistoryUrl(args: {
  messageParams: unknown;
  accountId: string;
}): string | null {
  if (!allowedHost() || !args.messageParams || typeof args.messageParams !== 'object') {
    return null;
  }
  const params = args.messageParams as Record<string, unknown>;
  if (params.headerMediaId) return null;
  const url = params.headerMediaUrl;
  return typeof url === 'string' && isAccountChatMediaUrl(url, args.accountId)
    ? url
    : null;
}

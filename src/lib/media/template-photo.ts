import type { Message } from "@/types";

/** Dedicated path for new manual IMAGE-header uploads. */
export const TEMPLATE_PHOTO_SUBFOLDER = "template-headers";

/**
 * Templates are not necessarily images. Only render known chat-media
 * photographs (including older JPG/PNG paths) rather than assuming any
 * template media URL points to an image. No extra metadata fetch.
 */
export function hasTemplatePhoto(message: Pick<Message, "content_type" | "media_url" | "media_type">): boolean {
  if (message.content_type !== "template" || !message.media_url) return false;
  if (message.media_type && !message.media_type.toLowerCase().startsWith("image/")) return false;
  try {
    const url = new URL(message.media_url);
    if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash) return false;
    const configured = process.env.NEXT_PUBLIC_SUPABASE_URL;
    if (configured && url.host !== new URL(configured).host) return false;
    const path = decodeURIComponent(url.pathname);
    const match = /^\/storage\/v1\/object\/public\/chat-media\/account-[^/]+\/(.+)$/.exec(path);
    if (!match || match[1].split("/").some((part) => part === "." || part === "..")) return false;
    return match[1].startsWith(TEMPLATE_PHOTO_SUBFOLDER + "/") || /\.(jpe?g|png)$/i.test(match[1]);
  } catch {
    return false;
  }
}

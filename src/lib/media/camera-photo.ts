/**
 * Prepares a photo taken with the Inbox camera button for the EXISTING image
 * flow (stageUpload -> preview -> manual send). It is used ONLY by the camera
 * input: the gallery picker and every other attachment keep their behaviour.
 *
 *  - WhatsApp images must be JPEG or PNG and at most 5 MB.
 *  - A JPEG/PNG within the limit is returned UNCHANGED (same File object).
 *  - Anything else that is an image (HEIC/HEIF/WebP/AVIF...) or any JPEG/PNG over the limit is
 *    re-encoded as JPEG (longest side capped, quality lowered stepwise) until it fits.
 *  - A file that is not an image, cannot be decoded, or cannot be brought under the limit is refused
 *    with a reason the UI turns into a message. Nothing is ever sent from here.
 */
export const CAMERA_PHOTO_MAX_BYTES = 5 * 1024 * 1024;
/** First attempt keeps good detail for a document/parcel photo; later steps shrink further. */
const START_MAX_SIDE = 2560;
const MIN_SIDE = 960;
const QUALITIES = [0.85, 0.72, 0.6];

export type CameraPhotoResult =
  | { ok: true; file: File; changed: boolean }
  | { ok: false; reason: "unsupported_type" | "decode_failed" | "too_large" };

export interface DecodedImage {
  width: number;
  height: number;
  /** Opaque handle the encoder draws from. */
  source: unknown;
  close?: () => void;
}

export interface CameraPhotoDeps {
  decode: (file: File) => Promise<DecodedImage>;
  /** Draws `image` scaled to width x height on a white background and encodes it as JPEG; null if the browser cannot. */
  encodeJpeg: (image: DecodedImage, width: number, height: number, quality: number) => Promise<Blob | null>;
}

const JPEG_PNG = new Set(["image/jpeg", "image/jpg", "image/png"]);
const IMAGE_EXT = /\.(jpe?g|png|heic|heif|webp|avif|gif|bmp)$/i;

function mimeOf(file: File): string {
  const t = (file.type || "").toLowerCase().split(";")[0].trim();
  if (t) return t;
  // Some mobile browsers hand over camera files with an empty type: fall back to the extension.
  const m = /\.(jpe?g|png|heic|heif|webp|avif)$/i.exec(file.name);
  if (!m) return "";
  const e = m[1].toLowerCase();
  return e === "jpg" || e === "jpeg" ? "image/jpeg" : e === "png" ? "image/png" : `image/${e}`;
}

function jpegName(name: string): string {
  const base = name.replace(/\.[^.]+$/, "") || "photo";
  return `${base}.jpg`;
}

export async function prepareCameraPhoto(
  file: File,
  deps: CameraPhotoDeps = browserDeps,
  maxBytes: number = CAMERA_PHOTO_MAX_BYTES,
): Promise<CameraPhotoResult> {
  const mime = mimeOf(file);
  const looksImage = mime.startsWith("image/") || IMAGE_EXT.test(file.name);
  if (!looksImage) return { ok: false, reason: "unsupported_type" };
  if (JPEG_PNG.has(mime) && file.size <= maxBytes) return { ok: true, file, changed: false };

  let image: DecodedImage;
  try {
    image = await deps.decode(file);
  } catch {
    return { ok: false, reason: "decode_failed" };
  }
  try {
    if (!(image.width > 0) || !(image.height > 0)) return { ok: false, reason: "decode_failed" };
    let side = Math.min(START_MAX_SIDE, Math.max(image.width, image.height));
    for (;;) {
      const scale = Math.min(1, side / Math.max(image.width, image.height));
      const w = Math.max(1, Math.round(image.width * scale));
      const h = Math.max(1, Math.round(image.height * scale));
      for (const q of QUALITIES) {
        const blob = await deps.encodeJpeg(image, w, h, q);
        if (!blob) return { ok: false, reason: "decode_failed" };
        if (blob.size <= maxBytes) {
          const out = new File([blob], jpegName(file.name), { type: "image/jpeg", lastModified: file.lastModified });
          return { ok: true, file: out, changed: true };
        }
      }
      if (side <= MIN_SIDE) return { ok: false, reason: "too_large" };
      side = Math.max(MIN_SIDE, Math.floor(side * 0.75));
    }
  } finally {
    image.close?.();
  }
}

/** Real browser implementation. Not exercised by unit tests (jsdom has no canvas); see the device checklist in the deploy plan. */
const browserDeps: CameraPhotoDeps = {
  async decode(file) {
    if (typeof createImageBitmap !== "function") throw new Error("no createImageBitmap");
    // 'from-image' applies the EXIF orientation so portrait phone photos are not saved sideways.
    const bmp = await createImageBitmap(file, { imageOrientation: "from-image" });
    return { width: bmp.width, height: bmp.height, source: bmp, close: () => bmp.close() };
  },
  async encodeJpeg(image, width, height, quality) {
    const canvas = document.createElement("canvas");
    canvas.width = width;
    canvas.height = height;
    const ctx = canvas.getContext("2d");
    if (!ctx) return null;
    ctx.fillStyle = "#fff"; // JPEG has no alpha
    ctx.fillRect(0, 0, width, height);
    ctx.drawImage(image.source as CanvasImageSource, 0, 0, width, height);
    return new Promise<Blob | null>((resolve) => canvas.toBlob(resolve, "image/jpeg", quality));
  },
};

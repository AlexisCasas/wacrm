import { describe, expect, it, vi } from "vitest";
import { prepareCameraPhoto, type CameraPhotoDeps, type DecodedImage } from "./camera-photo";

const MB = 1024 * 1024;
function fileOf(name: string, type: string, size = 100): File {
  const f = new File(["x"], name, { type });
  Object.defineProperty(f, "size", { value: size });
  return f;
}
const img = (w = 4000, h = 3000): DecodedImage => ({ width: w, height: h, source: {}, close: vi.fn() });
function blobOf(size: number): Blob {
  const b = new Blob(["y"], { type: "image/jpeg" });
  Object.defineProperty(b, "size", { value: size });
  return b;
}
function deps(sizeFor: (w: number, h: number, q: number) => number | null, image = img()): CameraPhotoDeps & { calls: Array<[number, number, number]> } {
  const calls: Array<[number, number, number]> = [];
  return {
    calls,
    decode: vi.fn(async () => image),
    encodeJpeg: vi.fn(async (_i, w, h, q) => {
      calls.push([w, h, q]);
      const s = sizeFor(w, h, q);
      return s === null ? null : blobOf(s);
    }),
  };
}

describe("prepareCameraPhoto", () => {
  it("returns a JPEG within the limit UNCHANGED (same object, no decode)", async () => {
    const d = deps(() => 1);
    const f = fileOf("camera.jpg", "image/jpeg", 2 * MB);
    const r = await prepareCameraPhoto(f, d);
    expect(r).toEqual({ ok: true, file: f, changed: false });
    expect(r.ok && r.file).toBe(f);
    expect(d.decode).not.toHaveBeenCalled();
  });

  it("returns a PNG within the limit unchanged", async () => {
    const f = fileOf("shot.png", "image/png", 4 * MB);
    const r = await prepareCameraPhoto(f, deps(() => 1));
    expect(r.ok && r.changed).toBe(false);
  });

  it("treats an empty MIME type as JPEG by extension (some mobile browsers)", async () => {
    const f = fileOf("IMG_0001.JPG", "", 1 * MB);
    const r = await prepareCameraPhoto(f, deps(() => 1));
    expect(r.ok && r.changed).toBe(false);
  });

  it("refuses anything that is not an image, without decoding", async () => {
    const d = deps(() => 1);
    expect(await prepareCameraPhoto(fileOf("notes.pdf", "application/pdf"), d)).toEqual({ ok: false, reason: "unsupported_type" });
    expect(await prepareCameraPhoto(fileOf("clip.mp4", "video/mp4"), d)).toEqual({ ok: false, reason: "unsupported_type" });
    expect(d.decode).not.toHaveBeenCalled();
  });

  it("re-encodes an over-limit JPEG to a JPEG that fits, longest side capped at 2560", async () => {
    const d = deps((w, _h, q) => (q === 0.85 ? 6 * MB : 3 * MB));
    const r = await prepareCameraPhoto(fileOf("big.jpg", "image/jpeg", 9 * MB), d);
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.changed).toBe(true);
    expect(r.file.type).toBe("image/jpeg");
    expect(r.file.name).toBe("big.jpg");
    expect(r.file.size).toBeLessThanOrEqual(5 * MB);
    expect(d.calls[0]).toEqual([2560, 1920, 0.85]); // 4000x3000 scaled to the cap, aspect ratio kept
    expect(d.calls[1][2]).toBe(0.72); // quality is lowered before the image is shrunk further
  });

  it("converts HEIC/WebP (not accepted by WhatsApp) to JPEG even when small", async () => {
    for (const [name, type] of [["IMG_1.HEIC", "image/heic"], ["a.webp", "image/webp"]] as const) {
      const r = await prepareCameraPhoto(fileOf(name, type, 1 * MB), deps(() => 1 * MB));
      expect(r.ok && r.file.type).toBe("image/jpeg");
      expect(r.ok && r.file.name.endsWith(".jpg")).toBe(true);
    }
  });

  it("shrinks the dimensions stepwise when quality alone is not enough, then gives up with too_large", async () => {
    const d = deps(() => 9 * MB);
    const r = await prepareCameraPhoto(fileOf("huge.jpg", "image/jpeg", 20 * MB), d);
    expect(r).toEqual({ ok: false, reason: "too_large" });
    const sides = d.calls.map(([w, h]) => Math.max(w, h));
    expect(sides[0]).toBe(2560);
    expect(Math.min(...sides)).toBeLessThanOrEqual(960 + 1);
  });

  it("reports decode_failed when the browser cannot decode the file or encode it", async () => {
    const bad: CameraPhotoDeps = { decode: vi.fn(async () => { throw new Error("nope"); }), encodeJpeg: vi.fn() };
    expect(await prepareCameraPhoto(fileOf("x.heic", "image/heic", 1 * MB), bad)).toEqual({ ok: false, reason: "decode_failed" });
    const noEnc = deps(() => null);
    expect(await prepareCameraPhoto(fileOf("x.jpg", "image/jpeg", 9 * MB), noEnc)).toEqual({ ok: false, reason: "decode_failed" });
  });

  it("releases the decoded bitmap", async () => {
    const image = img();
    await prepareCameraPhoto(fileOf("big.jpg", "image/jpeg", 9 * MB), deps(() => 1 * MB, image));
    expect(image.close).toHaveBeenCalledTimes(1);
  });
});

// @vitest-environment jsdom
import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { render, screen, cleanup, fireEvent, waitFor } from "@testing-library/react";
import { TemplatePicker } from "./template-picker";

vi.mock("next-intl", () => ({
  useTranslations: () => {
    const t = (key: string) => key;
    return t;
  },
}));
const toastError = vi.fn();
vi.mock("sonner", () => ({ toast: { error: (...a: unknown[]) => toastError(...a) } }));

const TEMPLATES = [
  { id: "1", name: "foto_derivacion_pedido", language: "es", category: "Utility", status: "APPROVED", header_type: "image", header_media_url: null, body_text: "Adjuntamos la fotografía de tu pedido.", buttons: [] },
  { id: "2", name: "solo_texto", language: "es", category: "Utility", status: "APPROVED", header_type: null, body_text: "Hola", buttons: [] },
];
vi.mock("@/lib/supabase/client", () => ({
  createClient: () => ({
    auth: { getUser: async () => ({ data: { user: { id: "u" } } }) },
    from: () => ({ select: () => ({ eq: () => ({ order: async () => ({ data: TEMPLATES, error: null }) }) }) }),
  }),
}));

const uploads: File[] = [];
const deletes: string[] = [];
let failUpload = false;
vi.mock("@/lib/storage/upload-media", () => ({
  uploadAccountMedia: vi.fn(async (_b: string, file: File) => {
    if (failUpload) throw new Error("storage down");
    uploads.push(file);
    return { publicUrl: `https://cdn.test/${file.name}`, path: `account-a/${file.name}` };
  }),
  deleteAccountMedia: vi.fn(async (_b: string, path: string) => { deletes.push(path); }),
  MEDIA_MAX_BYTES_BY_KIND: { image: 5 * 1024 * 1024 },
}));
let prepare: (f: File) => Promise<unknown> = async (f) => ({ ok: true, file: f, changed: false });
vi.mock("@/lib/media/camera-photo", () => ({ prepareCameraPhoto: (f: File) => prepare(f) }));

beforeEach(() => {
  uploads.length = 0; deletes.length = 0; failUpload = false; toastError.mockClear();
  prepare = async (f) => ({ ok: true, file: f, changed: false });
  (URL as unknown as { createObjectURL: () => string }).createObjectURL = () => "blob:x";
  (URL as unknown as { revokeObjectURL: () => void }).revokeObjectURL = () => {};
});
afterEach(cleanup);

async function openImageTemplate(onSelect = vi.fn()) {
  render(<TemplatePicker open onOpenChange={() => {}} onSelect={onSelect} />);
  fireEvent.click(await screen.findByText("foto_derivacion_pedido"));
  return onSelect;
}
const sendBtn = () => screen.getByText("send").closest("button") as HTMLButtonElement;
const input = () => screen.getByTestId("template-photo-input") as HTMLInputElement;
const jpg = (name = "a.jpg") => new File([new Uint8Array(10)], name, { type: "image/jpeg" });

describe("TemplatePicker — IMAGE header templates", () => {
  it("does not send immediately and requires a photo", async () => {
    const onSelect = await openImageTemplate();
    expect(onSelect).not.toHaveBeenCalled();
    expect(sendBtn().disabled).toBe(true);
    expect(screen.getByText("photoRequiredHint")).toBeTruthy();
  });

  it("valid photo: preview shown, send enabled, passes headerMediaUrl once (double click)", async () => {
    const onSelect = await openImageTemplate();
    fireEvent.change(input(), { target: { files: [jpg()] } });
    await waitFor(() => expect(sendBtn().disabled).toBe(false));
    expect(screen.getByAltText("photoPreviewAlt")).toBeTruthy();
    const btn = sendBtn();
    fireEvent.click(btn);
    fireEvent.click(btn);
    expect(onSelect).toHaveBeenCalledTimes(1);
    expect(onSelect.mock.calls[0][1]).toMatchObject({ headerMediaUrl: "https://cdn.test/a.jpg", headerMediaPath: "account-a/a.jpg" });
    expect(deletes).toEqual([]); // ownership moved to the send handler
  });

  it("unsupported format: refused, nothing uploaded", async () => {
    prepare = async () => ({ ok: false, reason: "unsupported_type" });
    await openImageTemplate();
    fireEvent.change(input(), { target: { files: [new File(["x"], "a.pdf", { type: "application/pdf" })] } });
    await waitFor(() => expect(toastError).toHaveBeenCalledWith("photoUnsupported"));
    expect(uploads).toHaveLength(0);
    expect(sendBtn().disabled).toBe(true);
  });

  it("upload error: clear message, send stays disabled", async () => {
    failUpload = true;
    await openImageTemplate();
    fireEvent.change(input(), { target: { files: [jpg()] } });
    await waitFor(() => expect(toastError).toHaveBeenCalled());
    expect(sendBtn().disabled).toBe(true);
  });

  it("replacing the photo discards the previous staged object", async () => {
    await openImageTemplate();
    fireEvent.change(input(), { target: { files: [jpg("a.jpg")] } });
    await waitFor(() => expect(sendBtn().disabled).toBe(false));
    fireEvent.change(input(), { target: { files: [jpg("b.jpg")] } });
    await waitFor(() => expect(deletes).toEqual(["account-a/a.jpg"]));
  });

  it("text templates still send immediately without photo UI", async () => {
    const onSelect = vi.fn();
    render(<TemplatePicker open onOpenChange={() => {}} onSelect={onSelect} />);
    fireEvent.click(await screen.findByText("solo_texto"));
    expect(onSelect).toHaveBeenCalledTimes(1);
    expect(onSelect.mock.calls[0][1]).toEqual({ body: [] });
  });
});

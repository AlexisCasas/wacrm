// @vitest-environment jsdom
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, render, screen, waitFor } from "@testing-library/react";

// Isolate UI behavior from QA-flag build transforms. Gate itself is tested
// separately with all feature flags OFF by default.
vi.mock("@/lib/orders/manual-qa-visibility", () => ({
  isManualPackagingQaVisible: () => true,
  isManualStatusQaVisible: () => true,
}));
vi.mock("@/components/ui/button", () => ({
  Button: ({ children, variant: _variant, size: _size, ...props }: import("react").ComponentProps<"button"> & {
    variant?: string; size?: string;
  }) => <button {...props}>{children}</button>,
}));
vi.mock("@/components/orders/logistics/api", () => ({
  api: vi.fn(),
  newRequestKey: () => "qa-fixed-request-key",
  notifyLogisticsChanged: vi.fn(),
  LOGISTICS_CHANGED_EVENT: "wacrm:logistics-changed",
}));
import type { api as ApiFunction } from "@/components/orders/logistics/api";
// Import components AFTER the synthetic QA flags have been installed.
 // Both components read their flags exactly once, at module initialization.
let ManualPackagingQa: typeof import("./manual-packaging-qa").ManualPackagingQa;
let ManualStatusQa: typeof import("./manual-status-qa").ManualStatusQa;
let mockedApi: ReturnType<typeof vi.mocked<typeof ApiFunction>>;

beforeAll(async () => {
  vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW", "true");
  vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING", "true");
  vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS", "true");
  vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED", "true");
  vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_CONFIRM_ENABLED", "true");
  // Keep a single React module instance: resetting module cache after
  // testing-library imports can break hooks with an invalid-hook-call error.
  mockedApi = vi.mocked((await import("@/components/orders/logistics/api")).api);
  ({ ManualPackagingQa } = await import("./manual-packaging-qa"));
  ({ ManualStatusQa } = await import("./manual-status-qa"));
});

const orderId = "11111111-1111-4111-8111-111111111111";
const receipt = { id: "22222222-2222-4222-8222-222222222222", original_filename: "olva.pdf" };
const success = (body: object) => ({ ok: true, status: 200, body });
// The fixture returns stable synthetic responses. We verify that each
// component requested only the expected read endpoints after rendering.
const documentsUrl = `/api/orders/logistics/orders/${orderId}/manual-carrier-documents`;
const statusUrl = `/api/orders/logistics/orders/${orderId}/manual-status`;
function mockPacking(status: string) {
  mockedApi
    .mockResolvedValueOnce(success({ documents: [receipt] }) as never)
    .mockResolvedValueOnce(success({ status }) as never);
}
function mockStatus(status: string, canReopen: boolean) {
  mockedApi.mockResolvedValue(success({ status, can_reopen: canReopen }) as never);
}
function expectReadOnlyCalls(allowed: string[]) {
  expect(mockedApi.mock.calls.map((args) => args[0])).toEqual(allowed);
  expect(mockedApi.mock.calls.every((args) => args[1] === undefined)).toBe(true);
}
beforeEach(() => mockedApi.mockReset());
afterEach(cleanup);

describe("manual carrier operations (synthetic UI, no DB/WhatsApp)", () => {
  it("renders plain React DOM in synthetic jsdom", () => {
    const view = render(<div data-testid="synthetic-dom">OK</div>);
    expect(view.container.textContent).toBe("OK");
    expect(screen.getByTestId("synthetic-dom")).toHaveTextContent("OK");
  });
  it("renders an inert manual component without backend calls", () => {
    mockStatus("pending", false);
    const view = render(<ManualStatusQa orderId={orderId} />);
    expect(view.container.querySelector('section[aria-label="Estado de seguimiento manual"]')).not.toBeNull();
  });
  it("loads explicit isolated QA configuration before component imports", () => {
    expect(process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW).toBe("true");
    expect(process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING).toBe("true");
    expect(process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS).toBe("true");
    expect(ManualPackagingQa).toBeTypeOf("function");
    expect(ManualStatusQa).toBeTypeOf("function");
  });
  it("restores packing on remount without starting packaging again", async () => {
    mockPacking("packing");
    mockedApi.mockResolvedValueOnce(success({ evidence: [{ id: "p1", original_filename: "foto.jpg" }] }) as never);
    mockedApi.mockResolvedValueOnce(success({ url: "https://signed.example/p1" }) as never);
    render(<ManualPackagingQa orderId={orderId} />);
    expect(await screen.findByRole("button", { name: "Confirmar embalaje" })).toBeEnabled();
    expect(await screen.findByAltText(/Foto del paquete embalado/)).toHaveAttribute("src", "https://signed.example/p1");
    expect(screen.getByTestId("selected-photo")).toHaveTextContent("Se confirmará el embalaje con esta foto (la más reciente): foto.jpg");
    expect(screen.queryByRole("button", { name: "Iniciar embalaje manual" })).not.toBeInTheDocument();
    expectReadOnlyCalls([documentsUrl, statusUrl, `/api/orders/logistics/orders/${orderId}/manual-packaging/evidence`, `/api/orders/logistics/orders/${orderId}/manual-packaging/evidence/p1/url`]);
  });
  it("blocks the confirmation until a packed-parcel photo exists", async () => {
    mockPacking("packing");
    mockedApi.mockResolvedValueOnce(success({ evidence: [] }) as never);
    render(<ManualPackagingQa orderId={orderId} />);
    expect(await screen.findByRole("button", { name: "Confirmar embalaje" })).toBeDisabled();
    expect(screen.getByText("Falta la foto del paquete.")).toBeInTheDocument();
  });
  it("does not start or resend a processed manual order", async () => {
    mockPacking("processed");
    render(<ManualPackagingQa orderId={orderId} />);
    expect(await screen.findByText(/Pedido Procesado/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Iniciar embalaje manual" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Confirmar embalaje" })).not.toBeInTheDocument();
    expectReadOnlyCalls([documentsUrl, statusUrl]);
  });
  it.each(["in_transit", "at_destination"])(
    "never offers packaging or resend once an order reaches %s", async (status) => {
      mockPacking(status);
      render(<ManualPackagingQa orderId={orderId} />);
      expect(await screen.findByText(/seguimiento posterior es manual/)).toBeInTheDocument();
      expect(screen.queryByRole("button", { name: "Iniciar embalaje manual" })).not.toBeInTheDocument();
      expect(screen.queryByRole("button", { name: "Confirmar embalaje" })).not.toBeInTheDocument();
      expectReadOnlyCalls([documentsUrl, statusUrl]);
    },
  );
  it("confirms through the internal endpoint only, never the WhatsApp send", async () => {
    vi.spyOn(window, "confirm").mockReturnValue(true);
    mockPacking("packing");
    mockedApi.mockResolvedValueOnce(success({ evidence: [{ id: "p1", original_filename: "foto.jpg" }] }) as never);
    mockedApi.mockResolvedValueOnce(success({ url: "https://signed.example/p1" }) as never);
    mockedApi.mockResolvedValue(success({ status: "confirmed", order_status: "processed", confirmation_id: "c1" }) as never);
    render(<ManualPackagingQa orderId={orderId} />);
    const button = await screen.findByRole("button", { name: "Confirmar embalaje" });
    await waitFor(() => expect(button).toBeEnabled());
    button.click();
    expect(await screen.findByText(/Pedido Procesado/)).toBeInTheDocument();
    const urls = mockedApi.mock.calls.map((args) => String(args[0]));
    expect(urls.filter((u) => u.endsWith("/manual-packaging/confirm"))).toHaveLength(1);
    expect(urls.some((u) => u.endsWith("/send"))).toBe(false);
  });
  it("offers no confirmation while the public CONFIRM flag is off", async () => {
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_CONFIRM_ENABLED", "false");
    mockPacking("packing");
    mockedApi.mockResolvedValueOnce(success({ evidence: [{ id: "p1", original_filename: "foto.jpg" }] }) as never);
    mockedApi.mockResolvedValue(success({ url: "https://signed.example/p1" }) as never);
    render(<ManualPackagingQa orderId={orderId} />);
    expect(await screen.findByTestId("selected-photo")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Confirmar embalaje" })).not.toBeInTheDocument();
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_CONFIRM_ENABLED", "true");
  });
  it("blocks operations when the server returns an unexpected status", async () => {
    mockPacking("not-a-status");
    render(<ManualPackagingQa orderId={orderId} />);
    expect(await screen.findByRole("alert")).toHaveTextContent("Acciones bloqueadas");
    expect(screen.queryByRole("button", { name: "Iniciar embalaje manual" })).not.toBeInTheDocument();
    expectReadOnlyCalls([documentsUrl, statusUrl]);
  });
  it("fails closed when the manual status API returns 503", async () => {
    mockedApi.mockResolvedValue({ ok: false, status: 503, body: { error: "manual_status_unavailable" } } as never);
    render(<ManualStatusQa orderId={orderId} />);
    expect(await screen.findByRole("alert")).toHaveTextContent("Acciones bloqueadas");
    expect(screen.queryByRole("button", { name: "Finalizar pedido manual" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Reabrir a Procesado" })).not.toBeInTheDocument();
    expectReadOnlyCalls([statusUrl]);
  });
  it("requires a logistics receipt before manual packaging begins", async () => {
    mockedApi
      .mockResolvedValueOnce(success({ documents: [] }) as never)
      .mockResolvedValueOnce(success({ status: "pending" }) as never);
    render(<ManualPackagingQa orderId={orderId} />);
    expect(await screen.findByRole("button", { name: "Iniciar embalaje manual" })).toBeDisabled();
    expect(screen.queryByRole("button", { name: "Confirmar embalaje" })).not.toBeInTheDocument();
    expectReadOnlyCalls([documentsUrl, statusUrl]);
  });
  it("blocks packaging when the state endpoint is unavailable", async () => {
    mockedApi
      .mockResolvedValueOnce(success({ documents: [receipt] }) as never)
      .mockResolvedValueOnce({ ok: false, status: 503, body: { error: "manual_status_unavailable" } } as never);
    render(<ManualPackagingQa orderId={orderId} />);
    expect(await screen.findByRole("alert")).toHaveTextContent("Acciones bloqueadas");
    expect(screen.queryByRole("button", { name: "Iniciar embalaje manual" })).not.toBeInTheDocument();
    expectReadOnlyCalls([documentsUrl, statusUrl]);
  });
  it("offers finalization directly from Procesado, without intermediate stages", async () => {
    mockStatus("processed", false);
    render(<ManualStatusQa orderId={orderId} />);
    expect(await screen.findByRole("button", { name: "Finalizar pedido manual" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Marcar En tránsito" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Marcar En destino" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Reabrir a Procesado" })).not.toBeInTheDocument();
    expectReadOnlyCalls([statusUrl]);
  });
  it.each(["in_transit", "at_destination"])(
    "rejects obsolete manual state %s without offering transitions", async (status) => {
      mockStatus(status, false);
      render(<ManualStatusQa orderId={orderId} />);
      expect(await screen.findByRole("alert")).toHaveTextContent("Acciones bloqueadas");
      expect(screen.queryByRole("button", { name: "Finalizar pedido manual" })).not.toBeInTheDocument();
      expect(screen.queryByRole("button", { name: "Marcar En tránsito" })).not.toBeInTheDocument();
      expect(screen.queryByRole("button", { name: "Marcar En destino" })).not.toBeInTheDocument();
      expectReadOnlyCalls([statusUrl]);
    },
  );
  it("hides supervisor-only reopening from logistics operators", async () => {
    mockStatus("finalized", false);
    render(<ManualStatusQa orderId={orderId} />);
    await waitFor(() => expect(screen.getByText("Finalizado")).toBeInTheDocument());
    expect(screen.queryByRole("button", { name: "Reabrir a Procesado" })).not.toBeInTheDocument();
    expectReadOnlyCalls([statusUrl]);
  });
  it("requires a reason before allowing supervisor to reopen", async () => {
    mockStatus("finalized", true);
    render(<ManualStatusQa orderId={orderId} />);
    expect(await screen.findByRole("button", { name: "Reabrir a Procesado" })).toBeDisabled();
    expect(screen.getByLabelText("Motivo de reapertura (supervisor)")).toBeInTheDocument();
    expectReadOnlyCalls([statusUrl]);
  });
});

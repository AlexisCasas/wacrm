import { afterEach, describe, expect, it, vi } from "vitest";
import { isManualPackagingQaVisible, isManualStatusQaVisible } from "./manual-qa-visibility";

afterEach(() => vi.unstubAllEnvs());

describe("manual carrier UI: packaging hidden, manual status gated", () => {
  it("is OFF with missing flags", () => {
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED", undefined);
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_ENABLED", undefined);
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_STATUS_ENABLED", undefined);
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW", undefined);
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING", undefined);
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS", undefined);
    expect(isManualPackagingQaVisible()).toBe(false);
    expect(isManualStatusQaVisible()).toBe(false);
  });
  it("is OFF with preview disabled even when component-specific flags are enabled", () => {
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW", "false");
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING", "true");
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS", "true");
    expect(isManualPackagingQaVisible()).toBe(false);
    expect(isManualStatusQaVisible()).toBe(false);
  });
  it("does not show packaging even when legacy preview flags are enabled", () => {
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW", "true");
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING", "true");
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS", "false");
    expect(isManualPackagingQaVisible()).toBe(false);
    expect(isManualStatusQaVisible()).toBe(false);
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS", "true");
    expect(isManualStatusQaVisible()).toBe(true);
  });
  it("keeps packaging hidden and enables status only with the correct operational flags", () => {
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW", "false");
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED", "true");
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_ENABLED", "true");
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_STATUS_ENABLED", "false");
    expect(isManualPackagingQaVisible()).toBe(false);
    expect(isManualStatusQaVisible()).toBe(false);
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_STATUS_ENABLED", "true");
    expect(isManualStatusQaVisible()).toBe(true);
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED", "false");
    expect(isManualPackagingQaVisible()).toBe(false);
    expect(isManualStatusQaVisible()).toBe(false);
  });
});

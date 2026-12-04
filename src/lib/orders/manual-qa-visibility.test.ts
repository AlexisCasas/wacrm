import { afterEach, describe, expect, it, vi } from "vitest";
import { isManualPackagingQaVisible, isManualStatusQaVisible } from "./manual-qa-visibility";

afterEach(() => vi.unstubAllEnvs());

describe("manual carrier QA view flags are OFF unless both variables are explicitly enabled", () => {
  it("is OFF with missing flags", () => {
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
  it("each view is enabled independently only with explicit true flags", () => {
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW", "true");
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING", "true");
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS", "false");
    expect(isManualPackagingQaVisible()).toBe(true);
    expect(isManualStatusQaVisible()).toBe(false);
    vi.stubEnv("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS", "true");
    expect(isManualStatusQaVisible()).toBe(true);
  });
});

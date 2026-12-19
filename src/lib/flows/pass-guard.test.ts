import { describe, expect, it } from "vitest";
import { createPassGuard, MAX_STEPS_PER_PASS, MAX_VISITS_PER_NODE } from "./pass-guard";

describe("pass guard", () => {
  it("lets a node that sends nothing be revisited a bounded number of times", () => {
    const guard = createPassGuard();
    for (let i = 0; i < MAX_VISITS_PER_NODE; i += 1) expect(guard.visit("f", "cond", false)).toBe("ok");
    expect(guard.visit("f", "cond", false)).toBe("revisit_limit");
  });
  it("never lets a sending node run twice", () => {
    const guard = createPassGuard();
    expect(guard.visit("f", "say", true)).toBe("ok");
    expect(guard.visit("f", "say", true)).toBe("repeated_send");
  });
  it("tells call sites apart, and the same call site is the same place", () => {
    const guard = createPassGuard();
    for (const [site, want] of [["one", "ok"], ["two", "ok"], ["one", "repeated_send"]]) {
      guard.enterSubflow(site);
      expect(guard.visit("sub", "say", true)).toBe(want);
      guard.leaveSubflow();
    }
  });
  it("tolerates returning from a subflow the pass started in", () => {
    const guard = createPassGuard();
    guard.leaveSubflow();
    expect(guard.visit("f", "say", true)).toBe("ok");
  });
  it("has a ceiling as a backstop", () => {
    const guard = createPassGuard();
    for (let i = 0; i < MAX_STEPS_PER_PASS; i += 1) expect(guard.visit("f", `n${i}`, true)).toBe("ok");
    expect(guard.visit("f", "one_more", true)).toBe("step_limit");
  });
});

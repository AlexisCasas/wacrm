import { describe, expect, it } from "vitest";
import { createPassGuard, MAX_STEPS_PER_PASS } from "./pass-guard";

describe("pass guard", () => {
  it("lets a long sequence of different nodes through, well past the old cap of 64", () => {
    const guard = createPassGuard();
    for (let i = 0; i < 200; i += 1) expect(guard.visit(`n${i}`)).toBe("ok");
  });
  it("stops at the first node entered twice in the same frame", () => {
    const guard = createPassGuard();
    expect(guard.visit("a")).toBe("ok");
    expect(guard.visit("b")).toBe("ok");
    expect(guard.visit("a")).toBe("cycle");
  });
  it("treats a subflow as another graph, and the same subflow called twice in a row is not a loop", () => {
    const guard = createPassGuard();
    for (const call of ["call_1", "call_2"]) {
      expect(guard.visit(call)).toBe("ok");
      guard.enterSubflow();
      expect(guard.visit("start")).toBe("ok");
      expect(guard.visit("end")).toBe("ok");
      guard.leaveSubflow();
    }
  });
  it("still sees a caller that loops back onto its own call node", () => {
    const guard = createPassGuard();
    expect(guard.visit("call")).toBe("ok");
    guard.enterSubflow();
    expect(guard.visit("call")).toBe("ok"); // same key in the callee is another node
    guard.leaveSubflow();
    expect(guard.visit("call")).toBe("cycle");
  });
  it("works for a pass that started inside a subflow and returns to a caller it never recorded", () => {
    const guard = createPassGuard();
    expect(guard.visit("resume_here")).toBe("ok");
    guard.leaveSubflow();
    expect(guard.visit("resume_here")).toBe("ok");
    expect(guard.visit("resume_here")).toBe("cycle");
  });
  it("has a ceiling as a backstop", () => {
    const guard = createPassGuard();
    for (let i = 0; i < MAX_STEPS_PER_PASS; i += 1) expect(guard.visit(`n${i}`)).toBe("ok");
    expect(guard.visit("one_more")).toBe("step_limit");
  });
});

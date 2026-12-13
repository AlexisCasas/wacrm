// @vitest-environment jsdom
import { act, renderHook } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { useInboxResync } from "./use-inbox-resync";

afterEach(() => vi.useRealTimers());
it("coalesces a focus/visibility/reconnect burst but preserves later events", () => {
  vi.useFakeTimers();
  const set = vi.fn();
  const { result, unmount } = renderHook(() => useInboxResync(set));
  act(() => {
    result.current.schedule();
    vi.advanceTimersByTime(50);
    result.current.schedule();
    result.current.schedule();
    vi.advanceTimersByTime(100);
  });
  expect(set).toHaveBeenCalledTimes(1);
  act(() => { result.current.schedule(); vi.advanceTimersByTime(150); });
  expect(set).toHaveBeenCalledTimes(2);
  act(() => { result.current.schedule(); });
  unmount();
  act(() => vi.advanceTimersByTime(200));
  expect(set).toHaveBeenCalledTimes(2);
});
it("manual refresh runs immediately and cancels the pending automatic read", () => {
  vi.useFakeTimers();
  const set = vi.fn();
  const { result, unmount } = renderHook(() => useInboxResync(set));
  act(() => { result.current.schedule(); result.current.flush(); });
  expect(set).toHaveBeenCalledTimes(1);
  act(() => vi.advanceTimersByTime(200));
  expect(set).toHaveBeenCalledTimes(1);
  unmount();
});

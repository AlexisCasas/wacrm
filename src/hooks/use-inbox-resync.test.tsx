// @vitest-environment jsdom
import { act, renderHook } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { LIST_RETURN_MIN_AGE_MS, useInboxListResync, useInboxResync } from "./use-inbox-resync";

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
it("returning to the tab reads the list only when it is old; reconnect and manual always read", () => {
  vi.useFakeTimers();
  const { result, unmount } = renderHook(() => useInboxListResync());
  const run = (action: () => void) => { act(() => action()); act(() => vi.advanceTimersByTime(150)); };
  run(result.current.scheduleIfStale); // the mount read is still fresh
  expect(result.current.token).toBe(0);
  act(() => vi.advanceTimersByTime(LIST_RETURN_MIN_AGE_MS));
  run(result.current.scheduleIfStale);
  expect(result.current.token).toBe(1);
  run(result.current.scheduleIfStale);
  expect(result.current.token).toBe(1);
  run(result.current.schedule);
  expect(result.current.token).toBe(2);
  run(result.current.flush);
  expect(result.current.token).toBe(3);
  act(() => vi.advanceTimersByTime(LIST_RETURN_MIN_AGE_MS - 1000));
  act(() => result.current.markSynced()); // a successful load restarts the window
  act(() => vi.advanceTimersByTime(2000));
  run(result.current.scheduleIfStale);
  expect(result.current.token).toBe(3);
  unmount();
});

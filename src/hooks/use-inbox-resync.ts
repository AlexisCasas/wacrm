"use client";

import { useCallback, useEffect, useRef, type Dispatch, type SetStateAction } from "react";

// A short fixed window (not a trailing debounce): reconnect/focus/visibility
// bursts trigger one read, without starving a later reconnect or manual retry.
export function useInboxResync(setToken: Dispatch<SetStateAction<number>>) {
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const cancel = useCallback(() => {
    if (timer.current !== null) clearTimeout(timer.current);
    timer.current = null;
  }, []);
  const schedule = useCallback(() => {
    if (timer.current !== null) return;
    timer.current = setTimeout(() => {
      timer.current = null;
      setToken(n => n + 1);
    }, 150);
  }, [setToken]);
  const flush = useCallback(() => {
    cancel();
    setToken(n => n + 1);
  }, [cancel, setToken]);
  useEffect(() => cancel, [cancel]);
  return { schedule, flush };
}

"use client";

import { useCallback, useEffect, useRef, useState, type Dispatch, type SetStateAction } from "react";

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

/** Returning to the tab does not re-read a conversation list younger than this. */
export const LIST_RETURN_MIN_AGE_MS = 30_000;

// The list read is by far the heaviest of the resyncs, so it has its own token. A reconnect (events were lost) and the manual
// button always read; returning to the tab only reads once the last load or request is old enough.
export function useInboxListResync() {
  const [token, setToken] = useState(0);
  const { schedule: scheduleRead, flush: flushRead } = useInboxResync(setToken);
  const syncedAt = useRef(0);
  const markSynced = useCallback(() => {
    syncedAt.current = Date.now();
  }, []);
  // The list reads on mount: count it, so an early focus does not abort and restart that read.
  useEffect(markSynced, [markSynced]);
  const schedule = useCallback(() => {
    markSynced();
    scheduleRead();
  }, [markSynced, scheduleRead]);
  const scheduleIfStale = useCallback(() => {
    if (Date.now() - syncedAt.current >= LIST_RETURN_MIN_AGE_MS) schedule();
  }, [schedule]);
  const flush = useCallback(() => {
    markSynced();
    flushRead();
  }, [markSynced, flushRead]);
  return { token, schedule, scheduleIfStale, flush, markSynced };
}

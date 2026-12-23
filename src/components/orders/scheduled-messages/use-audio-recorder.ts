"use client";

import { useCallback, useEffect, useRef, useState } from "react";

// The same encoder and settings as the Inbox composer (mono Ogg/Opus, a WhatsApp voice note). Kept apart from the composer
// so that sending from the Inbox does not change.
const OPUS_ENCODER_PATH = "/opus/encoderWorker.min.js";
const MAX_RECORDING_SECONDS = 5 * 60;

export function useAudioRecorder(onRecorded: (file: File) => void) {
  const [recording, setRecording] = useState(false);
  const [seconds, setSeconds] = useState(0);
  const recorderRef = useRef<import("opus-recorder").default | null>(null);
  const discardRef = useRef(false);

  const stop = useCallback((discard = false) => {
    discardRef.current = discard;
    setRecording(false);
    void recorderRef.current?.stop().catch(() => {});
    recorderRef.current = null;
  }, []);

  const start = useCallback(async (): Promise<boolean> => {
    if (recorderRef.current || !navigator.mediaDevices?.getUserMedia || typeof AudioContext === "undefined") return false;
    try {
      const { default: Recorder } = await import("opus-recorder");
      const recorder = new Recorder({ encoderPath: OPUS_ENCODER_PATH, numberOfChannels: 1, encoderApplication: 2048, encoderSampleRate: 48000, streamPages: false });
      discardRef.current = false;
      recorder.ondataavailable = (bytes) => {
        if (discardRef.current || bytes.length === 0) return;
        onRecorded(new File([bytes as unknown as BlobPart], `voice-${Date.now()}.ogg`, { type: "audio/ogg" }));
      };
      recorderRef.current = recorder;
      await recorder.start();
      setSeconds(0);
      setRecording(true);
      return true;
    } catch {
      recorderRef.current = null;
      return false;
    }
  }, [onRecorded]);

  useEffect(() => {
    if (!recording) return;
    const id = setInterval(() => setSeconds((s) => s + 1), 1000);
    return () => clearInterval(id);
  }, [recording]);
  useEffect(() => {
    if (recording && seconds >= MAX_RECORDING_SECONDS) stop();
  }, [recording, seconds, stop]);
  // Leaving the order while recording releases the microphone and keeps nothing.
  useEffect(() => () => stop(true), [stop]);

  return { recording, seconds, start, stop };
}

import type { Audio } from "$protocol";
import { base64 } from "../base64.ts";

export interface VoiceRecorder {
  /** Ends the recording and returns its audio, or null when it was cancelled. */
  stop(): Promise<Blob | null>;
  cancel(): void;
}

export const MAX_AUDIO_BYTES = 16 * 1024 * 1024;
const MAX_RECORDING_MS = 5 * 60 * 1000;

const PREFERRED_MIME_TYPES = [
  "audio/webm;codecs=opus",
  "audio/webm",
  "audio/mp4",
  "audio/ogg;codecs=opus",
];

export function voiceSupported(): boolean {
  return typeof navigator !== "undefined"
    && typeof navigator.mediaDevices?.getUserMedia === "function"
    && typeof MediaRecorder !== "undefined";
}

export function pickAudioMimeType(
  isSupported: (mime: string) => boolean = (mime) =>
    typeof MediaRecorder !== "undefined"
    && typeof MediaRecorder.isTypeSupported === "function"
    && MediaRecorder.isTypeSupported(mime),
): string {
  for (const mime of PREFERRED_MIME_TYPES) {
    if (isSupported(mime)) return mime;
  }
  return "";
}

export function formatDuration(seconds: number): string {
  const safe = Math.max(0, Math.floor(seconds));
  const mins = Math.floor(safe / 60);
  const secs = safe % 60;
  return `${mins}:${String(secs).padStart(2, "0")}`;
}

export async function encodeAudio(blob: Blob): Promise<Audio> {
  if (blob.size === 0) throw new Error("recording was empty");
  if (blob.size > MAX_AUDIO_BYTES) throw new Error("recording is too large");
  const bytes = new Uint8Array(await blob.arrayBuffer());
  return {
    media_type: (blob.type || "audio/mp4").toLowerCase(),
    data: base64(bytes),
  };
}

/** Starts a recording. Calls `onLimit` when the recording reaches the longest allowed time. */
export async function startRecording(onLimit: () => void): Promise<VoiceRecorder> {
  const stream = await navigator.mediaDevices.getUserMedia({
    audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
  });
  const mimeType = pickAudioMimeType();
  let recorder: MediaRecorder;
  try {
    recorder = mimeType
      ? new MediaRecorder(stream, { mimeType, audioBitsPerSecond: 32_000 })
      : new MediaRecorder(stream);
  } catch (err) {
    for (const track of stream.getTracks()) track.stop();
    throw err;
  }

  const chunks: Blob[] = [];
  let cancelled = false;
  let settled = false;
  let timer: ReturnType<typeof setTimeout> | null = null;

  const releaseTracks = () => {
    if (timer) {
      clearTimeout(timer);
      timer = null;
    }
    for (const track of stream.getTracks()) track.stop();
  };

  let resolveDone!: (audio: Blob | null) => void;
  let rejectDone!: (error: Error) => void;
  const done = new Promise<Blob | null>((resolve, reject) => {
    resolveDone = resolve;
    rejectDone = reject;
  });

  recorder.ondataavailable = (event) => {
    if (event.data && event.data.size > 0) chunks.push(event.data);
  };

  recorder.onerror = () => {
    if (settled) return;
    settled = true;
    releaseTracks();
    rejectDone(new Error("recording failed"));
  };

  recorder.onstop = () => {
    if (settled) return;
    settled = true;
    releaseTracks();
    if (cancelled) {
      resolveDone(null);
      return;
    }
    const type = recorder.mimeType || mimeType || chunks[0]?.type || "audio/mp4";
    resolveDone(new Blob(chunks, { type }));
  };

  timer = setTimeout(() => {
    if (recorder.state === "recording") onLimit();
  }, MAX_RECORDING_MS);

  recorder.start();

  return {
    stop() {
      if (recorder.state !== "inactive") recorder.stop();
      return done;
    },
    cancel() {
      cancelled = true;
      if (recorder.state !== "inactive") {
        recorder.stop();
      } else if (!settled) {
        settled = true;
        releaseTracks();
        resolveDone(null);
      }
    },
  };
}

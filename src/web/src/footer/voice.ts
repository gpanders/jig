import type { Audio } from "$protocol";
import { base64 } from "../base64.ts";

export interface VoiceRecorder {
  /** Ends the recording and returns its audio, or null when it was cancelled. */
  stop(): Promise<Blob | null>;
  cancel(): void;
  /** The loudness of the recording so far, from 0 to 1, every 50 ms. Always 0 when the browser cannot measure it. */
  readonly levels: readonly number[];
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

const LEVEL_MS = 50;
const QUIET_DB = -50;
const LOUD_DB = -6;

/** The loudness of `samples`, from 0 for silence to 1 for loud speech. */
export function loudness(samples: Float32Array): number {
  let sum = 0;
  for (const sample of samples) sum += sample * sample;
  if (sum === 0) return 0;
  const db = 10 * Math.log10(sum / samples.length);
  return Math.min(1, Math.max(0, (db - QUIET_DB) / (LOUD_DB - QUIET_DB))) ** 2;
}

/** The loudness of each of `count` equal parts of a recording, relative to its loudest part. Noise in a silent recording stays low. */
export function shape(levels: readonly number[], count: number): number[] {
  const parts = Array.from({ length: count }, (_, i) => {
    const start = Math.floor((i * levels.length) / count);
    const part = levels.slice(start, Math.max(start + 1, Math.floor(((i + 1) * levels.length) / count)));
    return part.reduce((sum, level) => sum + level, 0) / Math.max(1, part.length);
  });
  const loudest = Math.max(0.2, ...parts);
  return parts.map((level) => level / loudest);
}

function meter(stream: MediaStream): { level(): number; close(): void } {
  let context: AudioContext | undefined;
  const close = () => void context?.close().catch(() => {});
  try {
    context = new AudioContext();
    const analyser = context.createAnalyser();
    context.createMediaStreamSource(stream).connect(analyser);
    void context.resume().catch(() => {});
    const samples = new Float32Array(analyser.fftSize);
    return {
      level() {
        analyser.getFloatTimeDomainData(samples);
        return loudness(samples);
      },
      close,
    };
  } catch {
    close();
    return { level: () => 0, close() {} };
  }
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

/** Prevents the screen from sleeping until the returned function is called. */
export function keepAwake(): () => void {
  if (typeof navigator === "undefined" || typeof navigator.wakeLock?.request !== "function") {
    return () => {};
  }
  let released = false;
  let requesting = false;
  let sentinel: WakeLockSentinel | null = null;

  const acquire = () => {
    if (released || requesting || (sentinel && !sentinel.released)) return;
    requesting = true;
    try {
      navigator.wakeLock.request("screen").then(
        (lock) => {
          requesting = false;
          if (released) {
            void lock.release().catch(() => {});
            return;
          }
          sentinel = lock;
          lock.addEventListener?.("release", () => {
            if (sentinel === lock) sentinel = null;
          });
        },
        () => {
          requesting = false;
        },
      );
    } catch {
      requesting = false;
    }
  };

  const onVisibility = () => {
    if (typeof document !== "undefined" && document.visibilityState === "visible") acquire();
  };

  if (typeof document !== "undefined" && typeof document.addEventListener === "function") {
    document.addEventListener("visibilitychange", onVisibility);
  }
  acquire();

  return () => {
    if (released) return;
    released = true;
    if (typeof document !== "undefined" && typeof document.removeEventListener === "function") {
      document.removeEventListener("visibilitychange", onVisibility);
    }
    const current = sentinel;
    sentinel = null;
    if (current) void current.release().catch(() => {});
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

  const { level, close } = meter(stream);
  const releaseWakeLock = keepAwake();
  const levels: number[] = [];
  const sampler = setInterval(() => levels.push(level()), LEVEL_MS);
  const chunks: Blob[] = [];
  let cancelled = false;
  let settled = false;
  let timer: ReturnType<typeof setTimeout> | null = null;

  const releaseTracks = () => {
    if (timer) {
      clearTimeout(timer);
      timer = null;
    }
    clearInterval(sampler);
    close();
    releaseWakeLock();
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

  try {
    recorder.start();
  } catch (err) {
    releaseTracks();
    throw err;
  }

  return {
    levels,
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

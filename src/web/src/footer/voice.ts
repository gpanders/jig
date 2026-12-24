export interface EncodedAudio {
  data: string;
  media_type: string;
}

export interface VoiceRecorder {
  stop(): Promise<EncodedAudio | null>;
  cancel(): void;
}

export const MAX_AUDIO_BYTES = 16 * 1024 * 1024;
export const MAX_RECORDING_MS = 5 * 60 * 1000;

const PREFERRED_MIME_TYPES = [
  "audio/webm;codecs=opus",
  "audio/webm",
  "audio/mp4",
  "audio/ogg;codecs=opus",
];

export function voiceSupported(): boolean {
  return typeof MediaRecorder !== "undefined"
    && typeof navigator !== "undefined"
    && typeof navigator.mediaDevices?.getUserMedia === "function";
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

export function insertTranscript(
  prompt: string,
  text: string,
  start: number,
  end: number,
): { value: string; cursor: number } {
  const clean = text.trim();
  const s = Math.max(0, Math.min(start, prompt.length));
  const e = Math.max(s, Math.min(end, prompt.length));
  if (!clean) return { value: prompt, cursor: s };
  const before = prompt.slice(0, s);
  const after = prompt.slice(e);
  const lead = before.length > 0 && !/\s$/.test(before) ? " " : "";
  const trail = after.length > 0 && !/^\s/.test(after) ? " " : "";
  const value = before + lead + clean + trail + after;
  return { value, cursor: before.length + lead.length + clean.length };
}

export async function encodeAudio(blob: Blob): Promise<EncodedAudio> {
  if (blob.size === 0) throw new Error("recording was empty");
  if (blob.size > MAX_AUDIO_BYTES) throw new Error("recording is too large");
  const bytes = new Uint8Array(await blob.arrayBuffer());
  let binary = "";
  for (let start = 0; start < bytes.length; start += 0x8000) {
    binary += String.fromCharCode(...bytes.subarray(start, start + 0x8000));
  }
  return {
    media_type: (blob.type || "audio/mp4").toLowerCase(),
    data: btoa(binary),
  };
}

export async function startRecording(options?: {
  onLimit?: () => void;
  maxMs?: number;
}): Promise<VoiceRecorder> {
  if (!voiceSupported()) throw new Error("voice recording is not supported in this browser");
  const stream = await navigator.mediaDevices.getUserMedia({ audio: true });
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

  let resolveDone!: (audio: EncodedAudio | null) => void;
  let rejectDone!: (error: Error) => void;
  const done = new Promise<EncodedAudio | null>((resolve, reject) => {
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
    const blob = new Blob(chunks, { type });
    encodeAudio(blob).then(resolveDone, (err) => rejectDone(err instanceof Error ? err : new Error(String(err))));
  };

  const maxMs = options?.maxMs ?? MAX_RECORDING_MS;
  timer = setTimeout(() => {
    if (recorder.state === "recording") {
      options?.onLimit?.();
    }
  }, maxMs);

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

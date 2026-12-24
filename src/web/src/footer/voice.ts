export interface EncodedAudio {
  data: string;
  media_type: string;
}

export interface VoiceRecorder {
  stop(): Promise<EncodedAudio | null>;
  cancel(): void;
}

export interface RecordingOptions {
  onInterim?: (audio: EncodedAudio) => void;
  onSegment?: (audio: EncodedAudio) => void;
  onLimit?: () => void;
  maxMs?: number;
}

export const MAX_AUDIO_BYTES = 16 * 1024 * 1024;
export const MAX_RECORDING_MS = 5 * 60 * 1000;

const TARGET_SAMPLE_RATE = 16_000;
const INTERIM_INTERVAL_MS = 1600;
const MIN_INTERIM_SAMPLES = Math.floor(TARGET_SAMPLE_RATE * 0.45);
const SEGMENT_MIN_SPEECH_SAMPLES = TARGET_SAMPLE_RATE * 3;
const SEGMENT_PAUSE_SAMPLES = Math.floor(TARGET_SAMPLE_RATE * 0.9);
const SEGMENT_MAX_SAMPLES = TARGET_SAMPLE_RATE * 12;
const SPEECH_RMS_THRESHOLD = 0.012;

const PREFERRED_MIME_TYPES = [
  "audio/webm;codecs=opus",
  "audio/webm",
  "audio/mp4",
  "audio/ogg;codecs=opus",
];

function audioContextCtor(): (typeof AudioContext) | null {
  if (typeof globalThis === "undefined") return null;
  const g = globalThis as unknown as {
    AudioContext?: typeof AudioContext;
    webkitAudioContext?: typeof AudioContext;
  };
  return g.AudioContext ?? g.webkitAudioContext ?? null;
}

export function voiceSupported(): boolean {
  if (typeof navigator === "undefined" || typeof navigator.mediaDevices?.getUserMedia !== "function") {
    return false;
  }
  return audioContextCtor() !== null || typeof MediaRecorder !== "undefined";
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

function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let start = 0; start < bytes.length; start += 0x8000) {
    binary += String.fromCharCode(...bytes.subarray(start, start + 0x8000));
  }
  return btoa(binary);
}

export function downsamplePcm(
  samples: Float32Array,
  inputRate: number,
  targetRate = TARGET_SAMPLE_RATE,
): Float32Array {
  if (samples.length === 0 || inputRate <= 0 || targetRate <= 0) return new Float32Array(0);
  if (inputRate <= targetRate) return samples.slice();
  const ratio = inputRate / targetRate;
  const outLen = Math.max(1, Math.floor(samples.length / ratio));
  const out = new Float32Array(outLen);
  for (let i = 0; i < outLen; i++) {
    const start = Math.floor(i * ratio);
    const end = Math.min(samples.length, Math.floor((i + 1) * ratio));
    let sum = 0;
    let count = 0;
    for (let j = start; j < end; j++) {
      sum += samples[j];
      count += 1;
    }
    out[i] = count > 0 ? sum / count : 0;
  }
  return out;
}

export function rmsAmplitude(samples: Float32Array): number {
  if (samples.length === 0) return 0;
  let sumSq = 0;
  for (let i = 0; i < samples.length; i++) {
    const v = samples[i];
    sumSq += v * v;
  }
  return Math.sqrt(sumSq / samples.length);
}

function concatSamples(chunks: Float32Array[], total: number): Float32Array {
  const merged = new Float32Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.length;
  }
  return merged;
}

export function encodeWav(samples: Float32Array, sampleRate = TARGET_SAMPLE_RATE): EncodedAudio {
  if (samples.length === 0) throw new Error("recording was empty");
  const dataBytes = samples.length * 2;
  const totalBytes = 44 + dataBytes;
  if (totalBytes > MAX_AUDIO_BYTES) throw new Error("recording is too large");

  const buffer = new ArrayBuffer(totalBytes);
  const view = new DataView(buffer);
  const writeAscii = (offset: number, value: string) => {
    for (let i = 0; i < value.length; i++) view.setUint8(offset + i, value.charCodeAt(i));
  };

  writeAscii(0, "RIFF");
  view.setUint32(4, 36 + dataBytes, true);
  writeAscii(8, "WAVE");
  writeAscii(12, "fmt ");
  view.setUint32(16, 16, true);
  view.setUint16(20, 1, true);
  view.setUint16(22, 1, true);
  view.setUint32(24, sampleRate, true);
  view.setUint32(28, sampleRate * 2, true);
  view.setUint16(32, 2, true);
  view.setUint16(34, 16, true);
  writeAscii(36, "data");
  view.setUint32(40, dataBytes, true);

  let offset = 44;
  for (let i = 0; i < samples.length; i++) {
    const clamped = Math.max(-1, Math.min(1, samples[i]));
    view.setInt16(offset, clamped < 0 ? Math.round(clamped * 0x8000) : Math.round(clamped * 0x7fff), true);
    offset += 2;
  }

  return {
    media_type: "audio/wav",
    data: bytesToBase64(new Uint8Array(buffer)),
  };
}

export async function encodeAudio(blob: Blob): Promise<EncodedAudio> {
  if (blob.size === 0) throw new Error("recording was empty");
  if (blob.size > MAX_AUDIO_BYTES) throw new Error("recording is too large");
  const bytes = new Uint8Array(await blob.arrayBuffer());
  return {
    media_type: (blob.type || "audio/mp4").toLowerCase(),
    data: bytesToBase64(bytes),
  };
}

async function startPcmRecording(
  Ctor: typeof AudioContext,
  options?: RecordingOptions,
): Promise<VoiceRecorder> {
  const ctx = new Ctor();
  let stream: MediaStream;
  try {
    stream = await navigator.mediaDevices.getUserMedia({
      audio: {
        echoCancellation: true,
        noiseSuppression: true,
        autoGainControl: true,
      },
    });
  } catch (err) {
    void ctx.close().catch(() => {});
    throw err;
  }

  if (ctx.state === "suspended") {
    await ctx.resume().catch(() => {});
  }

  const source = ctx.createMediaStreamSource(stream);
  const processor = ctx.createScriptProcessor(4096, 1, 1);
  const silence = ctx.createGain();
  silence.gain.value = 0;

  let segChunks: Float32Array[] = [];
  let segSamples = 0;
  let segHasSpeech = false;
  let trailingSilence = 0;
  let lastInterimSamples = 0;
  let emittedSegments = 0;
  let stopped = false;

  const takeSegment = (): EncodedAudio | null => {
    if (segSamples === 0) return null;
    const merged = concatSamples(segChunks, segSamples);
    segChunks = [];
    segSamples = 0;
    segHasSpeech = false;
    trailingSilence = 0;
    lastInterimSamples = 0;
    return encodeWav(merged, TARGET_SAMPLE_RATE);
  };

  processor.onaudioprocess = (event) => {
    if (stopped) return;
    const channel = event.inputBuffer.getChannelData(0);
    const down = downsamplePcm(channel, ctx.sampleRate || TARGET_SAMPLE_RATE, TARGET_SAMPLE_RATE);
    if (down.length === 0) return;

    segChunks.push(down);
    segSamples += down.length;

    if (rmsAmplitude(down) >= SPEECH_RMS_THRESHOLD) {
      segHasSpeech = true;
      trailingSilence = 0;
    } else if (segHasSpeech) {
      trailingSilence += down.length;
    }

    if (
      options?.onSegment
      && segHasSpeech
      && (
        (segSamples >= SEGMENT_MIN_SPEECH_SAMPLES && trailingSilence >= SEGMENT_PAUSE_SAMPLES)
        || segSamples >= SEGMENT_MAX_SAMPLES
      )
    ) {
      const audio = takeSegment();
      if (audio) {
        emittedSegments += 1;
        options.onSegment(audio);
      }
    }
  };

  source.connect(processor);
  processor.connect(silence);
  silence.connect(ctx.destination);

  let interimTimer: ReturnType<typeof setInterval> | null = null;
  if (options?.onInterim) {
    interimTimer = setInterval(() => {
      if (stopped || !segHasSpeech) return;
      if (segSamples < MIN_INTERIM_SAMPLES || segSamples <= lastInterimSamples) return;
      lastInterimSamples = segSamples;
      try {
        options.onInterim?.(encodeWav(concatSamples(segChunks, segSamples), TARGET_SAMPLE_RATE));
      } catch {
        // Ignore transient encoding issues during interim snapshots.
      }
    }, INTERIM_INTERVAL_MS);
  }

  let limitTimer: ReturnType<typeof setTimeout> | null = setTimeout(() => {
    if (!stopped) options?.onLimit?.();
  }, options?.maxMs ?? MAX_RECORDING_MS);

  const teardown = () => {
    if (stopped) return;
    stopped = true;
    if (interimTimer) {
      clearInterval(interimTimer);
      interimTimer = null;
    }
    if (limitTimer) {
      clearTimeout(limitTimer);
      limitTimer = null;
    }
    processor.onaudioprocess = null;
    try { source.disconnect(); } catch {}
    try { processor.disconnect(); } catch {}
    try { silence.disconnect(); } catch {}
    for (const track of stream.getTracks()) track.stop();
    void ctx.close().catch(() => {});
  };

  return {
    async stop() {
      teardown();
      if (segSamples === 0) return null;
      if (!segHasSpeech && emittedSegments > 0) return null;
      return takeSegment();
    },
    cancel() {
      teardown();
      segChunks = [];
      segSamples = 0;
    },
  };
}

async function startMediaRecorder(options?: RecordingOptions): Promise<VoiceRecorder> {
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

export async function startRecording(options?: RecordingOptions): Promise<VoiceRecorder> {
  if (!voiceSupported()) throw new Error("voice recording is not supported in this browser");
  const Ctor = audioContextCtor();
  if (Ctor) return startPcmRecording(Ctor, options);
  return startMediaRecorder(options);
}

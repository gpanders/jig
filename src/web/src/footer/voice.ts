import { base64 } from "../base64.ts";

export interface EncodedAudio {
  data: string;
  media_type: string;
}

export interface VoiceRecorder {
  stop(): Promise<EncodedAudio | null>;
  cancel(): void;
}

export interface StreamingRecorder {
  stop(): void;
  cancel(): void;
}

export interface StreamingRecordingOptions {
  onChunk: (pcm16: Int16Array) => void;
  onLimit?: () => void;
  maxMs?: number;
  sampleRate?: number;
}

export interface TranscribeStream {
  readonly model: string;
  readonly sampleRate: number;
  sendAudio(pcm16: Int16Array): void;
  finish(timeoutMs?: number): Promise<void>;
  close(): void;
}

export interface TranscribeStreamOptions {
  session: string;
  token: string;
  sampleRate?: number;
  model?: string;
  language?: string;
  prompt?: string;
  signal?: AbortSignal;
  readyTimeoutMs?: number;
  onInterim: (text: string) => void;
  onFinal: (text: string) => void;
  onError: (code: string, message: string) => void;
  WebSocketCtor?: typeof WebSocket;
  base?: { protocol: string; host: string };
}

export class TranscribeStreamError extends Error {
  readonly code: string;

  constructor(code: string, message: string) {
    super(message);
    this.name = "TranscribeStreamError";
    this.code = code;
  }
}

export interface RecordingOptions {
  onInterim?: (audio: EncodedAudio) => void;
  onLimit?: () => void;
  maxMs?: number;
}

export const MAX_AUDIO_BYTES = 16 * 1024 * 1024;
export const MAX_RECORDING_MS = 5 * 60 * 1000;

const TARGET_SAMPLE_RATE = 16_000;
const INTERIM_INTERVAL_MS = 2000;
const MIN_INTERIM_SAMPLES = Math.floor(TARGET_SAMPLE_RATE * 0.5);
const MAX_INTERIM_SAMPLES = TARGET_SAMPLE_RATE * 45;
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

export function streamingVoiceSupported(): boolean {
  if (typeof navigator === "undefined" || typeof navigator.mediaDevices?.getUserMedia !== "function") {
    return false;
  }
  return audioContextCtor() !== null && typeof WebSocket !== "undefined";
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

export function joinTranscript(committed: string, interim: string): string {
  const left = committed.trim();
  const right = interim.trim();
  if (!left) return right;
  if (!right) return left;
  return `${left} ${right}`;
}

export function transcribeWsUrl(
  session: string,
  token: string,
  opts?: {
    sampleRate?: number;
    model?: string;
    language?: string;
    prompt?: string;
    base?: { protocol: string; host: string };
  },
): string {
  const base = opts?.base ?? globalThis.location;
  const proto = base.protocol === "https:" ? "wss:" : "ws:";
  const params = new URLSearchParams();
  params.set("token", token);
  if (session) params.set("session", session);
  params.set("sample_rate", String(opts?.sampleRate ?? TARGET_SAMPLE_RATE));
  if (opts?.model) params.set("model", opts.model);
  if (opts?.language) params.set("language", opts.language);
  if (opts?.prompt) params.set("prompt", opts.prompt);
  return `${proto}//${base.host}/transcribe?${params.toString()}`;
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

/** Converts samples from -1 to 1 to 16-bit PCM. */
export function toPcm16(samples: Float32Array): Int16Array {
  const out = new Int16Array(samples.length);
  for (let i = 0; i < samples.length; i++) {
    const clamped = Math.max(-1, Math.min(1, samples[i]));
    out[i] = Math.round(clamped < 0 ? clamped * 0x8000 : clamped * 0x7fff);
  }
  return out;
}

/** Joins chunks of 16-bit mono PCM into a WAV file. */
export function encodeWav(chunks: Int16Array[], sampleRate = TARGET_SAMPLE_RATE): EncodedAudio {
  const dataBytes = chunks.reduce((total, chunk) => total + chunk.byteLength, 0);
  if (dataBytes === 0) throw new Error("recording was empty");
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

  const pcm = new Int16Array(buffer, 44);
  let offset = 0;
  for (const chunk of chunks) {
    pcm.set(chunk, offset);
    offset += chunk.length;
  }

  return {
    media_type: "audio/wav",
    data: base64(new Uint8Array(buffer)),
  };
}

export async function encodeAudio(blob: Blob): Promise<EncodedAudio> {
  if (blob.size === 0) throw new Error("recording was empty");
  if (blob.size > MAX_AUDIO_BYTES) throw new Error("recording is too large");
  const bytes = new Uint8Array(await blob.arrayBuffer());
  return {
    media_type: (blob.type || "audio/mp4").toLowerCase(),
    data: base64(bytes),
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

  let chunks: Int16Array[] = [];
  let totalSamples = 0;
  let hasSpeech = false;
  let lastInterimSamples = 0;
  let stopped = false;

  processor.onaudioprocess = (event) => {
    if (stopped) return;
    const channel = event.inputBuffer.getChannelData(0);
    const down = downsamplePcm(channel, ctx.sampleRate || TARGET_SAMPLE_RATE, TARGET_SAMPLE_RATE);
    if (down.length === 0) return;

    chunks.push(toPcm16(down));
    totalSamples += down.length;

    if (!hasSpeech && rmsAmplitude(down) >= SPEECH_RMS_THRESHOLD) {
      hasSpeech = true;
    }
  };

  source.connect(processor);
  processor.connect(silence);
  silence.connect(ctx.destination);

  let interimTimer: ReturnType<typeof setInterval> | null = null;
  if (options?.onInterim) {
    interimTimer = setInterval(() => {
      if (stopped || !hasSpeech) return;
      if (totalSamples < MIN_INTERIM_SAMPLES || totalSamples <= lastInterimSamples) return;
      if (totalSamples > MAX_INTERIM_SAMPLES) return;
      lastInterimSamples = totalSamples;
      try {
        options.onInterim?.(encodeWav(chunks, TARGET_SAMPLE_RATE));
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
      if (totalSamples === 0) return null;
      const recorded = chunks;
      chunks = [];
      totalSamples = 0;
      return encodeWav(recorded, TARGET_SAMPLE_RATE);
    },
    cancel() {
      teardown();
      chunks = [];
      totalSamples = 0;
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

export async function startStreamingRecording(
  options: StreamingRecordingOptions,
): Promise<StreamingRecorder> {
  if (!voiceSupported()) throw new Error("voice recording is not supported in this browser");
  const Ctor = audioContextCtor();
  if (!Ctor) throw new Error("AudioContext is required for streaming voice");
  const targetRate = options.sampleRate ?? TARGET_SAMPLE_RATE;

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

  let stopped = false;

  processor.onaudioprocess = (event) => {
    if (stopped) return;
    const channel = event.inputBuffer.getChannelData(0);
    const down = downsamplePcm(channel, ctx.sampleRate || targetRate, targetRate);
    if (down.length === 0) return;
    options.onChunk(toPcm16(down));
  };

  source.connect(processor);
  processor.connect(silence);
  silence.connect(ctx.destination);

  let limitTimer: ReturnType<typeof setTimeout> | null = setTimeout(() => {
    if (!stopped) options.onLimit?.();
  }, options.maxMs ?? MAX_RECORDING_MS);

  const teardown = () => {
    if (stopped) return;
    stopped = true;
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
    stop: teardown,
    cancel: teardown,
  };
}

export function openTranscribeStream(options: TranscribeStreamOptions): Promise<TranscribeStream> {
  if (options.signal?.aborted) {
    return Promise.reject(new TranscribeStreamError("aborted", "transcription stream aborted"));
  }
  const WsCtor = options.WebSocketCtor ?? WebSocket;
  const sampleRate = options.sampleRate ?? TARGET_SAMPLE_RATE;
  const readyTimeoutMs = options.readyTimeoutMs ?? 10_000;
  const url = transcribeWsUrl(options.session, options.token, {
    sampleRate,
    model: options.model,
    language: options.language,
    prompt: options.prompt,
    base: options.base,
  });

  return new Promise<TranscribeStream>((resolve, reject) => {
    const ws = new WsCtor(url);
    ws.binaryType = "arraybuffer";

    let ready = false;
    let closed = false;
    let finishResolve: (() => void) | null = null;
    let finishTimer: ReturnType<typeof setTimeout> | null = null;
    let readyTimer: ReturnType<typeof setTimeout> | null = null;

    const clearReadyGuards = () => {
      if (readyTimer) {
        clearTimeout(readyTimer);
        readyTimer = null;
      }
      options.signal?.removeEventListener("abort", onAbort);
    };

    const settleFinish = () => {
      if (finishTimer) {
        clearTimeout(finishTimer);
        finishTimer = null;
      }
      const done = finishResolve;
      finishResolve = null;
      done?.();
    };

    const failBeforeReady = (code: string, message: string) => {
      if (ready || closed) return;
      closed = true;
      clearReadyGuards();
      try { ws.close(); } catch {}
      reject(new TranscribeStreamError(code, message));
    };

    const onAbort = () => {
      failBeforeReady("aborted", "transcription stream aborted");
    };

    options.signal?.addEventListener("abort", onAbort, { once: true });
    readyTimer = setTimeout(() => {
      failBeforeReady("unavailable", "transcription stream timed out");
    }, readyTimeoutMs);

    ws.onmessage = (event: MessageEvent) => {
      if (typeof event.data !== "string") return;
      let msg: { type?: string; text?: string; model?: string; sample_rate?: number; code?: string; message?: string };
      try {
        msg = JSON.parse(event.data);
      } catch {
        return;
      }
      if (!ready) {
        if (msg.type === "ready") {
          ready = true;
          clearReadyGuards();
          resolve({
            model: msg.model ?? "",
            sampleRate: msg.sample_rate ?? sampleRate,
            sendAudio(pcm16: Int16Array) {
              if (closed || ws.readyState !== WsCtor.OPEN || pcm16.byteLength === 0) return;
              const bytes = new Uint8Array(pcm16.byteLength);
              bytes.set(new Uint8Array(pcm16.buffer, pcm16.byteOffset, pcm16.byteLength));
              ws.send(bytes.buffer);
            },
            finish(timeoutMs = 5000): Promise<void> {
              if (closed || ws.readyState !== WsCtor.OPEN) {
                closed = true;
                return Promise.resolve();
              }
              return new Promise<void>((done) => {
                finishResolve = done;
                finishTimer = setTimeout(() => {
                  closed = true;
                  try { ws.close(); } catch {}
                  settleFinish();
                }, timeoutMs);
                try {
                  ws.send(JSON.stringify({ type: "stop" }));
                } catch {
                  closed = true;
                  settleFinish();
                }
              });
            },
            close() {
              closed = true;
              settleFinish();
              try { ws.close(); } catch {}
            },
          });
          return;
        }
        if (msg.type === "error") {
          failBeforeReady(msg.code ?? "action_failed", msg.message ?? "transcription failed");
        }
        return;
      }
      if (closed) return;
      if (msg.type === "interim" && typeof msg.text === "string") {
        options.onInterim(msg.text);
      } else if (msg.type === "final" && typeof msg.text === "string") {
        options.onFinal(msg.text);
      } else if (msg.type === "done") {
        closed = true;
        settleFinish();
        try { ws.close(); } catch {}
      } else if (msg.type === "error") {
        closed = true;
        options.onError(msg.code ?? "action_failed", msg.message ?? "transcription failed");
        settleFinish();
        try { ws.close(); } catch {}
      }
    };

    ws.onerror = () => {
      if (!ready) {
        failBeforeReady("unavailable", "transcription stream failed to connect");
      } else if (!closed) {
        closed = true;
        options.onError("unavailable", "transcription stream disconnected");
        settleFinish();
      }
    };

    ws.onclose = () => {
      if (!ready) {
        failBeforeReady("unavailable", "transcription stream closed before ready");
      } else {
        closed = true;
        settleFinish();
      }
    };
  });
}

import assert from "node:assert/strict";
import { mock, test } from "node:test";
import { Connection } from "../src/connection.svelte.ts";
import { base64 } from "../src/base64.ts";
import { Pane } from "../src/pane.svelte.ts";
import {
  downsamplePcm,
  encodeAudio,
  encodeWav,
  formatDuration,
  insertTranscript,
  joinTranscript,
  MAX_AUDIO_BYTES,
  openTranscribeStream,
  pickAudioMimeType,
  rmsAmplitude,
  toPcm16,
  TranscribeStreamError,
  transcribeWsUrl,
} from "../src/footer/voice.ts";

test("pickAudioMimeType selects the first supported audio type", () => {
  assert.equal(pickAudioMimeType((mime) => mime === "audio/mp4"), "audio/mp4");
  assert.equal(pickAudioMimeType((mime) => mime.startsWith("audio/webm")), "audio/webm;codecs=opus");
  assert.equal(pickAudioMimeType(() => false), "");
});

test("formatDuration renders minutes and zero-padded seconds", () => {
  assert.equal(formatDuration(0), "0:00");
  assert.equal(formatDuration(7), "0:07");
  assert.equal(formatDuration(65), "1:05");
  assert.equal(formatDuration(-3), "0:00");
});

test("insertTranscript trims and inserts with clean spacing", () => {
  assert.deepEqual(insertTranscript("", "  hello world \n", 0, 0), {
    value: "hello world",
    cursor: 11,
  });
  assert.deepEqual(insertTranscript("fix the bug", "now", 11, 11), {
    value: "fix the bug now",
    cursor: 15,
  });
  assert.deepEqual(insertTranscript("fix the bug", "really ", 4, 4), {
    value: "fix really the bug",
    cursor: 10,
  });
  assert.deepEqual(insertTranscript("hello world", "there", 6, 11), {
    value: "hello there",
    cursor: 11,
  });
  assert.deepEqual(insertTranscript("keep this", "   ", 4, 4), {
    value: "keep this",
    cursor: 4,
  });
});

test("encodeAudio base64-encodes non-empty audio blobs and rejects empty or oversized input", async () => {
  const bytes = new Uint8Array([0x00, 0x01, 0x02, 0xff]);
  const encoded = await encodeAudio(new Blob([bytes], { type: "audio/mp4" }));
  assert.equal(encoded.media_type, "audio/mp4");
  assert.equal(encoded.data, "AAEC/w==");

  await assert.rejects(() => encodeAudio(new Blob([], { type: "audio/webm" })), /empty/i);

  const oversized = {
    size: MAX_AUDIO_BYTES + 1,
    type: "audio/webm",
    arrayBuffer: async () => new ArrayBuffer(0),
  } as unknown as Blob;
  await assert.rejects(() => encodeAudio(oversized), /too large/i);
});

test("Pane.submit preserves voice promptMedium on early returns and failed sends", async () => {
  mock.timers.enable({ apis: ["setTimeout"] });
  try {
    const sent: { method: string; params: unknown }[] = [];
    const dones: (((result: unknown, error?: { code: string; message?: string }) => void) | undefined)[] = [];
    const panes: Pane[] = [];
    const connection = new Connection((method, params, done) => {
      sent.push({ method, params });
      dones.push(done);
      return 0;
    }, { panes: () => panes, focused: () => panes[0] });
    const pane = new Pane(connection, "s");
    panes.push(pane);

    pane.prompt = "dictated draft";
    pane.promptMedium = "voice";
    pane.attachments.push({
      id: 1,
      name: "bad.png",
      previewUrl: "",
      image: null,
      error: "decode failed",
      encoding: false,
      done: Promise.resolve(),
    });

    await pane.submit(false);
    assert.equal(sent.length, 0);
    assert.equal(pane.prompt, "dictated draft");
    assert.equal(pane.promptMedium, "voice");

    pane.attachments = [];
    await pane.submit(false);
    assert.equal(sent.length, 1);
    assert.equal(sent[0].method, "prompt_send");
    assert.deepEqual(sent[0].params, { agent: "s", text: "dictated draft", medium: "voice" });
    assert.equal(pane.prompt, "");
    assert.equal(pane.promptMedium, "text");

    dones[0]?.(undefined, { code: "busy", message: "try again" });
    assert.equal(pane.prompt, "dictated draft");
    assert.equal(pane.promptMedium, "voice");

    await pane.submit(false);
    assert.equal(sent.length, 2);
    assert.deepEqual(sent[1].params, { agent: "s", text: "dictated draft", medium: "voice" });
    dones[1]?.({});
    assert.equal(pane.prompt, "");
    assert.equal(pane.promptMedium, "text");
    mock.timers.tick(5000);
  } finally {
    mock.timers.reset();
  }
});

test("Pane.transcribe calls action_run with typed args and returns text and model", async () => {
  const sent: { method: string; params: unknown }[] = [];
  const dones: (((result: unknown, error?: { code: string; message?: string }) => void) | undefined)[] = [];
  const panes: Pane[] = [];
  const connection = new Connection((method, params, done) => {
    sent.push({ method, params });
    dones.push(done);
    return 0;
  }, { panes: () => panes, focused: () => panes[0] });
  const pane = new Pane(connection, "s");
  panes.push(pane);

  const pending = pane.transcribe({ data: "AAEC", media_type: "audio/mp4" });
  assert.equal(sent.length, 1);
  assert.equal(sent[0].method, "action_run");
  assert.deepEqual(sent[0].params, {
    agent: "s",
    name: "transcribe",
    args: { data: "AAEC", media_type: "audio/mp4" },
  });
  dones[0]?.({ text: "hello from voice", model: "openai/gpt-4o-transcribe" });
  assert.deepEqual(await pending, { text: "hello from voice", model: "openai/gpt-4o-transcribe" });

  const failing = pane.transcribe({ data: "AAEC", media_type: "audio/webm" });
  dones[1]?.(undefined, { code: "action_failed", message: "auth expired" });
  await assert.rejects(() => failing, /auth expired/);

  const interim = pane.transcribe({
    data: "AAEC",
    media_type: "audio/wav",
    interim: true,
  });
  assert.deepEqual(sent[2].params, {
    agent: "s",
    name: "transcribe",
    args: {
      data: "AAEC",
      media_type: "audio/wav",
      interim: true,
    },
  });
  dones[2]?.({ text: "partial" });
  assert.deepEqual(await interim, { text: "partial", model: "" });

  pane.prompt = "spoken prompt";
  await pane.submit(false, "voice");
  assert.equal(sent[3].method, "prompt_send");
  assert.deepEqual(sent[3].params, { agent: "s", text: "spoken prompt", medium: "voice" });

  pane.prompt = "typed prompt";
  await pane.submit(false);
  assert.equal(sent[4].method, "prompt_send");
  assert.deepEqual(sent[4].params, { agent: "s", text: "typed prompt" });
});

test("downsamplePcm and encodeWav produce a valid 16-bit mono RIFF WAVE buffer", () => {
  const input = new Float32Array(480);
  for (let i = 0; i < input.length; i++) input[i] = Math.sin((2 * Math.PI * 440 * i) / 48_000) * 0.5;
  const down = downsamplePcm(input, 48_000, 16_000);
  assert.equal(down.length, 160);
  assert.ok(rmsAmplitude(down) > 0.2);
  assert.equal(rmsAmplitude(new Float32Array(160)), 0);

  const pcm = toPcm16(down);
  const encoded = encodeWav([pcm.subarray(0, 50), pcm.subarray(50)], 16_000);
  assert.equal(encoded.media_type, "audio/wav");
  const raw = Buffer.from(encoded.data, "base64");
  assert.equal(raw.subarray(0, 4).toString("ascii"), "RIFF");
  assert.equal(raw.subarray(8, 12).toString("ascii"), "WAVE");
  assert.equal(raw.subarray(12, 16).toString("ascii"), "fmt ");
  assert.equal(raw.subarray(36, 40).toString("ascii"), "data");
  assert.equal(raw.readUInt32LE(24), 16_000);
  assert.equal(raw.readUInt16LE(22), 1);
  assert.equal(raw.readUInt16LE(34), 16);
  assert.equal(raw.readUInt32LE(40), down.length * 2);
  assert.equal(raw.length, 44 + down.length * 2);
  for (let i = 0; i < pcm.length; i++) assert.equal(raw.readInt16LE(44 + i * 2), pcm[i]);
});

test("toPcm16 scales samples to 16 bits and clamps those out of range", () => {
  assert.deepEqual([...toPcm16(new Float32Array([0, 0.5, 1, 2, -0.5, -1, -2]))], [
    0, 16384, 32767, 32767, -16384, -32768, -32768,
  ]);
});

test("base64 encodes binary data of any length with or without a built-in encoder", (t) => {
  const builtIn = Object.getOwnPropertyDescriptor(Uint8Array.prototype, "toBase64");
  t.after(() => {
    if (builtIn) Object.defineProperty(Uint8Array.prototype, "toBase64", builtIn);
  });
  const inputs = [0, 1, 2, 3, 0x8000, 0x8001, 100_000].map((n) => Uint8Array.from({ length: n }, (_, i) => i * 7));
  for (const input of inputs) assert.equal(base64(input), Buffer.from(input).toString("base64"));
  Reflect.deleteProperty(Uint8Array.prototype, "toBase64");
  for (const input of inputs) assert.equal(base64(input), Buffer.from(input).toString("base64"));
});

test("joinTranscript and transcribeWsUrl format streaming transcripts and WS endpoints", () => {
  assert.equal(joinTranscript("", "hello"), "hello");
  assert.equal(joinTranscript("first", ""), "first");
  assert.equal(joinTranscript("first sentence", "  second "), "first sentence second");

  const httpUrl = transcribeWsUrl("sess-1", "tok", {
    sampleRate: 16_000,
    model: "deepgram/nova-3",
    language: "en",
    base: { protocol: "http:", host: "127.0.0.1:7419" },
  });
  assert.equal(
    httpUrl,
    "ws://127.0.0.1:7419/transcribe?token=tok&session=sess-1&sample_rate=16000&model=deepgram%2Fnova-3&language=en",
  );

  const httpsUrl = transcribeWsUrl("sess-2", "tok", {
    base: { protocol: "https:", host: "jig.example" },
  });
  assert.ok(httpsUrl.startsWith("wss://jig.example/transcribe?"));
});

test("openTranscribeStream sends binary PCM16, receives interim/final/done, and reports pre-ready errors", async () => {
  class FakeWs {
    static OPEN = 1;
    static instances: FakeWs[] = [];
    readyState = FakeWs.OPEN;
    binaryType = "";
    sent: unknown[] = [];
    closed = false;
    onmessage: ((ev: MessageEvent) => void) | null = null;
    onerror: (() => void) | null = null;
    onclose: (() => void) | null = null;
    constructor(readonly url: string) {
      FakeWs.instances.push(this);
    }
    send(data: unknown) {
      this.sent.push(data);
    }
    close() {
      this.closed = true;
      this.readyState = 3;
      this.onclose?.();
    }
    emit(obj: unknown) {
      this.onmessage?.({ data: JSON.stringify(obj) } as MessageEvent);
    }
  }

  const interims: string[] = [];
  const finals: string[] = [];
  const errors: string[] = [];
  const opening = openTranscribeStream({
    session: "s1",
    token: "t1",
    base: { protocol: "http:", host: "127.0.0.1:7419" },
    WebSocketCtor: FakeWs as unknown as typeof WebSocket,
    onInterim: (t) => interims.push(t),
    onFinal: (t) => finals.push(t),
    onError: (c, m) => errors.push(`${c}:${m}`),
  });
  const ws = FakeWs.instances[0];
  ws.emit({ type: "ready", model: "deepgram/nova-3", sample_rate: 16_000 });
  const stream = await opening;
  assert.equal(stream.model, "deepgram/nova-3");
  assert.equal(stream.sampleRate, 16_000);

  stream.sendAudio(new Int16Array([100, -100]));
  assert.equal(ws.sent.length, 1);
  assert.ok(ws.sent[0] instanceof ArrayBuffer);
  assert.equal((ws.sent[0] as ArrayBuffer).byteLength, 4);

  ws.emit({ type: "interim", text: "hel" });
  ws.emit({ type: "final", text: "hello world" });
  assert.deepEqual(interims, ["hel"]);
  assert.deepEqual(finals, ["hello world"]);

  const finishing = stream.finish(1000);
  assert.equal(ws.sent[1], JSON.stringify({ type: "stop" }));
  ws.emit({ type: "done" });
  await finishing;
  assert.equal(ws.closed, true);
  assert.deepEqual(errors, []);

  FakeWs.instances = [];
  const rejected = openTranscribeStream({
    session: "s1",
    token: "t1",
    base: { protocol: "http:", host: "127.0.0.1:7419" },
    WebSocketCtor: FakeWs as unknown as typeof WebSocket,
    onInterim: () => {},
    onFinal: () => {},
    onError: () => {},
  });
  FakeWs.instances[0].emit({ type: "error", code: "unsupported", message: "no streaming model" });
  await assert.rejects(
    () => rejected,
    (err: unknown) => err instanceof TranscribeStreamError && err.code === "unsupported",
  );

  FakeWs.instances = [];
  const abortController = new AbortController();
  const abortedOpen = openTranscribeStream({
    session: "s1",
    token: "t1",
    signal: abortController.signal,
    base: { protocol: "http:", host: "127.0.0.1:7419" },
    WebSocketCtor: FakeWs as unknown as typeof WebSocket,
    onInterim: () => {},
    onFinal: () => {},
    onError: () => {},
  });
  abortController.abort();
  await assert.rejects(
    () => abortedOpen,
    (err: unknown) => err instanceof TranscribeStreamError && err.code === "aborted",
  );
  assert.equal(FakeWs.instances[0].closed, true);

  FakeWs.instances = [];
  const timedOutOpen = openTranscribeStream({
    session: "s1",
    token: "t1",
    readyTimeoutMs: 25,
    base: { protocol: "http:", host: "127.0.0.1:7419" },
    WebSocketCtor: FakeWs as unknown as typeof WebSocket,
    onInterim: () => {},
    onFinal: () => {},
    onError: () => {},
  });
  await assert.rejects(
    () => timedOutOpen,
    (err: unknown) => err instanceof TranscribeStreamError && err.code === "unavailable",
  );
  assert.equal(FakeWs.instances[0].closed, true);
});

import assert from "node:assert/strict";
import { test } from "node:test";
import { Connection } from "../src/connection.svelte.ts";
import { base64 } from "../src/base64.ts";
import { Pane } from "../src/pane.svelte.ts";
import { encodeAudio, formatDuration, keepAwake, loudness, MAX_AUDIO_BYTES, pickAudioMimeType, shape, startRecording } from "../src/footer/voice.ts";

const audio = { media_type: "audio/webm", data: "AAEC" };
const recording = (data = audio.data) => ({ audio: { ...audio, data }, url: "", seconds: 7, levels: [0.5], problem: "" });

function setup() {
  const sent: { method: string; params: unknown }[] = [];
  const dones: (((result: unknown, error?: { code: string; message?: string }) => void) | undefined)[] = [];
  const panes: Pane[] = [];
  const connection = new Connection((method, params, done) => {
    sent.push({ method, params });
    dones.push(done as (typeof dones)[number]);
    return 0;
  }, { panes: () => panes, focused: () => panes[0] });
  const pane = new Pane(connection, "s");
  panes.push(pane);
  /** The prompts sent so far, each with its response callback. */
  const prompts = () => sent.flatMap(({ method, params }, i) => (method === "prompt_send" ? [{ params, done: dones[i]! }] : []));
  return { pane, prompts };
}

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

test("a recording is sent with the typed text and images, and the prompt box is empty at once", async () => {
  const { pane, prompts } = setup();
  const image = { media_type: "image/png", data: "iVBO" };
  pane.prompt = "In ws.zig:";
  pane.restore("", [{ range: null, kind: { image } }]);
  pane.recording = recording();
  await pane.submit(false);
  assert.deepEqual(prompts()[0].params, {
    agent: "s",
    text: "In ws.zig:",
    attachments: [{ range: null, kind: { image } }],
    audio,
  });
  assert.equal(pane.prompt, "");
  assert.equal(pane.recording, null);
  assert.deepEqual(pane.attachments, []);
  assert.deepEqual(pane.transcribing.map((prompt) => prompt.text), ["In ws.zig:"]);

  prompts()[0].done({});
  assert.deepEqual(pane.transcribing, []);
  assert.equal(pane.recording, null);
});

test("a prompt that fails returns its text and recording, and sending again retries it", async () => {
  const { pane, prompts } = setup();
  pane.prompt = "spoken:";
  pane.recording = recording();
  await pane.submit(false);
  pane.prompt = "typed meanwhile";
  prompts()[0].done(undefined, { code: "action_failed", message: "provider error" });
  assert.equal(pane.prompt, "spoken:\n\ntyped meanwhile");
  assert.deepEqual(pane.recording, { ...recording(), problem: "Not transcribed" });
  assert.deepEqual(pane.transcribing, []);

  await pane.submit(false);
  assert.deepEqual(prompts()[1].params, { agent: "s", text: "spoken:\n\ntyped meanwhile", audio });
  prompts()[1].done(undefined, { code: "detached", message: "reconnected" });
  assert.equal(pane.recording?.problem, "May have been sent");
});

test("a failed prompt waits while the prompt box has a recording or records one", async () => {
  const { pane, prompts } = setup();
  pane.recording = recording("first");
  await pane.submit(false);
  pane.capturing = true;
  prompts()[0].done(undefined, { code: "action_failed" });
  assert.equal(pane.recording, null);
  assert.equal(pane.transcribing[0].failed, true);

  pane.recording = recording("second");
  pane.capturing = false;
  pane.restoreFailed();
  assert.equal(pane.recording?.audio.data, "second");
  await pane.submit(false);
  assert.deepEqual(prompts()[1].params, { agent: "s", text: "", audio: { ...audio, data: "second" } });
  assert.equal(pane.recording?.audio.data, "first");

  pane.removeRecording();
  assert.equal(pane.recording, null);
});

test("a prompt that fails while the pane shows another agent returns when the pane shows its agent again", async () => {
  const { pane, prompts } = setup();
  pane.prompt = "for the root";
  pane.recording = recording();
  await pane.submit(false);
  pane.show("s/1");
  assert.deepEqual(pane.transcribing, []);
  prompts()[0].done(undefined, { code: "action_failed" });
  assert.equal(pane.prompt, "");
  assert.equal(pane.recording, null);

  pane.show("s");
  assert.equal(pane.prompt, "for the root");
  assert.equal(pane.recording?.problem, "Not transcribed");
});

test("loudness is 0 for silence, 1 for loud sound, and rises with the volume", () => {
  const tone = (peak: number) => Float32Array.from({ length: 2048 }, (_, i) => peak * Math.sin(i / 5));
  assert.equal(loudness(new Float32Array(2048)), 0);
  assert.equal(loudness(new Float32Array(0)), 0);
  assert.equal(loudness(tone(1)), 1);
  const [quiet, normal] = [loudness(tone(0.01)), loudness(tone(0.1))];
  assert.ok(0 < quiet && quiet < normal && normal < 1);
});

test("a recording's shape has a fixed number of bars and scales to its loudest part", () => {
  assert.deepEqual(shape([0, 0, 0.2, 0.4, 0.5, 0.5, 0, 0], 4), [0, 0.6, 1, 0].map((level) => (level === 0.6 ? (0.2 + 0.4) / 2 / 0.5 : level)));
  assert.deepEqual(shape([0.25, 0.5], 4), [0.5, 0.5, 1, 1]);
  assert.deepEqual(shape([], 3), [0, 0, 0]);
  assert.ok(Math.max(...shape([0.01, 0.02], 2)) < 0.2, "background noise stays low");
});

test("a transcript is awaited from when its recording is sent until it shows or fails", async () => {
  const { pane, prompts } = setup();
  assert.equal(pane.awaitsTranscript, false);
  pane.recording = recording();
  await pane.submit(false);
  prompts()[0]!.done({});
  assert.equal(pane.awaitsTranscript, true);
  pane.transcriptShown();
  assert.equal(pane.awaitsTranscript, false);

  pane.recording = recording();
  await pane.submit(false);
  prompts()[1]!.done(undefined, { code: "transcription_failed" });
  assert.equal(pane.awaitsTranscript, false);

  pane.recording = recording();
  await pane.submit(false);
  pane.show("s/1");
  assert.equal(pane.awaitsTranscript, false, "another agent's prompts do not show the transcript");
});

function withGlobals(overrides: Record<string, unknown>, t: { after: (fn: () => void) => void }) {
  for (const [key, value] of Object.entries(overrides)) {
    const prev = Object.getOwnPropertyDescriptor(globalThis, key);
    Object.defineProperty(globalThis, key, { value, configurable: true, writable: true });
    t.after(() => {
      if (prev) Object.defineProperty(globalThis, key, prev);
      else Reflect.deleteProperty(globalThis, key);
    });
  }
}

test("keepAwake acquires a screen wake lock, releases it, and handles release before resolve", async (t) => {
  const requests: string[] = [];
  let releasedCount = 0;
  let pendingResolve!: (lock: WakeLockSentinel) => void;

  const makeLock = () => {
    const listeners = new Map<string, Set<() => void>>();
    const lock = {
      released: false,
      type: "screen",
      async release() {
        if (!lock.released) {
          lock.released = true;
          releasedCount += 1;
          for (const fn of listeners.get("release") ?? []) fn();
        }
      },
      addEventListener(event: string, fn: () => void) {
        let set = listeners.get(event);
        if (!set) {
          set = new Set();
          listeners.set(event, set);
        }
        set.add(fn);
      },
      removeEventListener(event: string, fn: () => void) {
        listeners.get(event)?.delete(fn);
      },
    } as unknown as WakeLockSentinel;
    return lock;
  };

  let nextLock: (() => Promise<WakeLockSentinel>) = async () => makeLock();
  const docListeners = new Map<string, Set<() => void>>();
  const fakeDoc = {
    visibilityState: "visible",
    addEventListener(event: string, fn: () => void) {
      let set = docListeners.get(event);
      if (!set) {
        set = new Set();
        docListeners.set(event, set);
      }
      set.add(fn);
    },
    removeEventListener(event: string, fn: () => void) {
      docListeners.get(event)?.delete(fn);
    },
  };

  withGlobals({
    navigator: {
      wakeLock: {
        request(type: string) {
          requests.push(type);
          return nextLock();
        },
      },
    },
    document: fakeDoc,
  }, t);

  const release1 = keepAwake();
  await Promise.resolve();
  assert.deepEqual(requests, ["screen"]);
  assert.equal(releasedCount, 0);

  for (const fn of docListeners.get("visibilitychange") ?? []) fn();
  await Promise.resolve();
  assert.equal(requests.length, 1, "does not re-request while lock is still held");

  release1();
  await Promise.resolve();
  assert.equal(releasedCount, 1);
  assert.equal(docListeners.get("visibilitychange")?.size ?? 0, 0, "removes visibility listener on release");

  nextLock = () => new Promise<WakeLockSentinel>((resolve) => { pendingResolve = resolve; });
  const release2 = keepAwake();
  release2();
  pendingResolve(makeLock());
  await Promise.resolve();
  await Promise.resolve();
  assert.equal(releasedCount, 2, "releases sentinel that resolves after caller already released");
});

test("keepAwake re-acquires when the document becomes visible again and ignores failures", async (t) => {
  const locks: Array<{ released: boolean; release: () => Promise<void>; fireRelease: () => void }> = [];
  const docListeners = new Set<() => void>();
  const fakeDoc = {
    visibilityState: "visible",
    addEventListener(event: string, fn: () => void) {
      if (event === "visibilitychange") docListeners.add(fn);
    },
    removeEventListener(event: string, fn: () => void) {
      if (event === "visibilitychange") docListeners.delete(fn);
    },
  };

  let shouldReject = false;
  withGlobals({
    navigator: {
      wakeLock: {
        request() {
          if (shouldReject) return Promise.reject(new Error("low power mode"));
          const onRelease = new Set<() => void>();
          const entry = {
            released: false,
            async release() {
              entry.released = true;
            },
            addEventListener(event: string, fn: () => void) {
              if (event === "release") onRelease.add(fn);
            },
            fireRelease() {
              entry.released = true;
              for (const fn of onRelease) fn();
            },
          };
          locks.push(entry);
          return Promise.resolve(entry as unknown as WakeLockSentinel);
        },
      },
    },
    document: fakeDoc,
  }, t);

  const release = keepAwake();
  await Promise.resolve();
  assert.equal(locks.length, 1);

  fakeDoc.visibilityState = "hidden";
  locks[0]!.fireRelease();
  for (const fn of docListeners) fn();
  await Promise.resolve();
  assert.equal(locks.length, 1, "does not re-acquire while hidden");

  fakeDoc.visibilityState = "visible";
  for (const fn of docListeners) fn();
  await Promise.resolve();
  assert.equal(locks.length, 2, "re-acquires on return to visible");

  shouldReject = true;
  locks[1]!.fireRelease();
  for (const fn of docListeners) fn();
  await Promise.resolve();
  assert.equal(locks.length, 2, "swallows wake lock rejection cleanly");

  release();
  assert.equal(docListeners.size, 0);
});

test("startRecording holds a screen wake lock while recording and releases it on stop and cancel", async (t) => {
  let requests = 0;
  let releases = 0;
  let stoppedTracks = 0;

  class FakeMediaRecorder {
    state = "inactive";
    mimeType = "audio/webm";
    ondataavailable: ((e: { data: Blob }) => void) | null = null;
    onerror: (() => void) | null = null;
    onstop: (() => void) | null = null;
    static isTypeSupported() { return true; }
    start() { this.state = "recording"; }
    stop() {
      this.state = "inactive";
      this.ondataavailable?.({ data: new Blob([new Uint8Array([1, 2, 3])], { type: "audio/webm" }) });
      this.onstop?.();
    }
  }

  withGlobals({
    navigator: {
      mediaDevices: {
        async getUserMedia() {
          return { getTracks: () => [{ stop() { stoppedTracks += 1; } }] };
        },
      },
      wakeLock: {
        async request() {
          requests += 1;
          return {
            released: false,
            async release() { releases += 1; },
            addEventListener() {},
          };
        },
      },
    },
    MediaRecorder: FakeMediaRecorder,
    document: undefined,
  }, t);

  const rec1 = await startRecording(() => {});
  await Promise.resolve();
  assert.equal(requests, 1);
  assert.equal(releases, 0);
  const blob = await rec1.stop();
  assert.ok(blob && blob.size === 3);
  assert.equal(releases, 1);
  assert.equal(stoppedTracks, 1);

  const rec2 = await startRecording(() => {});
  await Promise.resolve();
  assert.equal(requests, 2);
  rec2.cancel();
  assert.equal(releases, 2);
  assert.equal(stoppedTracks, 2);
});

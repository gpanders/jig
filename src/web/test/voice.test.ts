import assert from "node:assert/strict";
import { test } from "node:test";
import { Connection } from "../src/connection.svelte.ts";
import { base64 } from "../src/base64.ts";
import { Pane } from "../src/pane.svelte.ts";
import { encodeAudio, formatDuration, loudness, MAX_AUDIO_BYTES, pickAudioMimeType, shape } from "../src/footer/voice.ts";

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
  pane.restore("", [image]);
  pane.recording = recording();
  await pane.submit(false);
  assert.deepEqual(prompts()[0].params, { agent: "s", text: "In ws.zig:", images: [image], audio });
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

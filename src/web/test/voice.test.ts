import assert from "node:assert/strict";
import { test } from "node:test";
import { Connection } from "../src/connection.svelte.ts";
import { Pane } from "../src/pane.svelte.ts";
import {
  encodeAudio,
  formatDuration,
  insertTranscript,
  MAX_AUDIO_BYTES,
  pickAudioMimeType,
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

test("Pane.transcribe calls action_run and returns transcribed text or throws on error", async () => {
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
  dones[0]?.({ text: "hello from voice" });
  assert.equal(await pending, "hello from voice");

  const failing = pane.transcribe({ data: "AAEC", media_type: "audio/webm" });
  dones[1]?.(undefined, { code: "failed", message: "auth expired" });
  await assert.rejects(() => failing, /auth expired/);
});

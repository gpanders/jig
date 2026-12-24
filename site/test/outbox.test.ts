import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { Outbox } from "../src/lib/outbox.ts";

const module = new WebAssembly.Module(
  readFileSync(new URL("../generated/outbox.wasm", import.meta.url)),
);

test("deltas of one kind merge into one queued message", () => {
  const outbox = new Outbox(module, 64);
  outbox.put("text", 3);
  const view = outbox.put("tool_one", 2);
  assert.deepEqual(
    view.queue.map((q) => [q.tag, q.text]),
    [
      ["text_delta", "The quick brown "],
      ["tool_output", "line\nline\n"],
    ],
  );
});

test("output of different tool calls does not merge", () => {
  const outbox = new Outbox(module, 64);
  outbox.put("tool_one");
  assert.equal(outbox.put("tool_two").queue.length, 2);
});

test("a queue past the limit drops droppable messages and keeps responses", () => {
  const outbox = new Outbox(module, 64);
  outbox.put("text", 2);
  outbox.put("response");
  const view = outbox.put("text", 20);
  assert.equal(view.stale, true);
  assert.deepEqual(
    view.queue.map((q) => q.tag),
    ["response"],
  );
  const read = outbox.read();
  assert.deepEqual(read.news, ["stale"]);
  assert.deepEqual(
    read.sent.map((s) => s.tag),
    ["response"],
  );
});

test("messages_dropped makes a stale client current again", () => {
  const outbox = new Outbox(module, 64);
  outbox.put("text", 20);
  outbox.read();
  assert.equal(outbox.put("messages_dropped").stale, false);
  assert.equal(outbox.put("text").queue.length, 2);
});

test("a client that never reads is abandoned at the hard limit", () => {
  const outbox = new Outbox(module, 64);
  const view = outbox.put("response", 400);
  assert.equal(view.gave_up, true);
  assert.deepEqual(view.news, ["gave_up"]);
  assert.equal(view.queue.length, 0);
  assert.equal(view.hard, 64 * 32);
});

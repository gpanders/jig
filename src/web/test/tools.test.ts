import assert from "node:assert/strict";
import { mock, test } from "node:test";
import { MIN_RUNNING_MS, presentation, SHOW_DELAY_MS, Transcript } from "../src/transcript/model.svelte.ts";
import type { Tool } from "../src/transcript/model.svelte.ts";

const empty = { text: "", runs: [] };

function call(transcript: Transcript, id: string) {
  transcript.handle({ method: "tool_call", params: { id, parent: null, name: "bash", summary: empty, body: [] } });
  return transcript.tools.get(id) as Tool;
}

function result(transcript: Transcript, id: string, isError = false) {
  transcript.handle({
    method: "tool_result",
    params: { call_id: id, is_error: isError, summary: empty, body: [], time: 0, elapsed_ms: null },
  });
}

test("a call shows nothing until it has run for the show delay", () => {
  const cases: [number | null, number, string, number | null][] = [
    [null, 1000, "hidden", 1200],
    [null, 1199, "hidden", 1200],
    [null, 1200, "none", null],
    [1150, 1150, "none", null],
    [1199, 1300, "none", null],
    [1250, 1250, "running", 1600],
    [1250, 1599, "running", 1600],
    [1250, 1600, "none", null],
    [1900, 1900, "none", null],
  ];
  for (const [done, now, held, next] of cases) {
    assert.deepEqual(presentation(1000, done, now), { held, next }, `done ${done} now ${now}`);
  }
  assert.equal(SHOW_DELAY_MS, 200);
  assert.equal(MIN_RUNNING_MS, 400);
});

test("a fast call appears done and a slow call keeps its running look for the minimum", () => {
  mock.timers.enable({ apis: ["setTimeout", "Date"], now: 1000 });
  try {
    const transcript = new Transcript({ running: () => true, fetch: () => {} });

    const fast = call(transcript, "fast");
    assert.equal(fast.held, "hidden");
    mock.timers.tick(100);
    result(transcript, "fast");
    assert.equal(fast.held, "none");

    const slow = call(transcript, "slow");
    mock.timers.tick(SHOW_DELAY_MS - 1);
    assert.equal(slow.held, "hidden");
    mock.timers.tick(1);
    assert.equal(slow.held, "none");
    mock.timers.tick(50);
    result(transcript, "slow", true);
    assert.equal(slow.held, "running");
    mock.timers.tick(MIN_RUNNING_MS - 50 - 1);
    assert.equal(slow.held, "running");
    mock.timers.tick(1);
    assert.equal(slow.held, "none");
    transcript.dispose();
  } finally {
    mock.timers.reset();
  }
});

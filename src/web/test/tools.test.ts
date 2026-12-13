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
  const perf = mock.method(performance, "now", () => Date.now());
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
    perf.mock.restore();
    mock.timers.reset();
  }
});

test("disposing, clearing, or discarding calls cancels pending presentation timers", () => {
  mock.timers.enable({ apis: ["setTimeout", "Date"], now: 1000 });
  const perf = mock.method(performance, "now", () => Date.now());
  try {
    const t1 = new Transcript({ running: () => true, fetch: () => {} });
    const disposed = call(t1, "c1");
    assert.equal(disposed.held, "hidden");
    assert.notEqual(disposed.timer, undefined);
    t1.dispose();
    assert.equal(disposed.timer, undefined);
    mock.timers.tick(SHOW_DELAY_MS + 10);
    assert.equal(disposed.held, "hidden");

    const t2 = new Transcript({ running: () => true, fetch: () => {} });
    const cleared = call(t2, "c2");
    assert.equal(cleared.held, "hidden");
    t2.clear();
    assert.equal(cleared.timer, undefined);
    mock.timers.tick(SHOW_DELAY_MS + 10);
    assert.equal(cleared.held, "hidden");

    const discarded = call(t2, "c3");
    assert.equal(discarded.held, "hidden");
    t2.handle({ method: "stream_discarded", params: { text: 0, thinking: 0, calls: ["c3"] } });
    assert.equal(discarded.timer, undefined);
    mock.timers.tick(SHOW_DELAY_MS + 10);
    assert.equal(discarded.held, "hidden");
    t2.dispose();
  } finally {
    perf.mock.restore();
    mock.timers.reset();
  }
});

test("replayed and older paginated calls show immediately without scheduling timers", () => {
  mock.timers.enable({ apis: ["setTimeout", "Date"], now: 1000 });
  const perf = mock.method(performance, "now", () => Date.now());
  try {
    const transcript = new Transcript({ running: () => true, fetch: () => {} });
    transcript.handle({ method: "replay_started", params: { prepend: false } });
    transcript.handle({
      method: "tool_call",
      params: { id: "done-replayed", parent: null, name: "read", summary: empty, body: [] },
    });
    transcript.handle({
      method: "tool_result",
      params: { call_id: "done-replayed", is_error: false, summary: empty, body: [], time: 0, elapsed_ms: null },
    });
    transcript.handle({
      method: "tool_call",
      params: { id: "running-replayed", parent: null, name: "bash", summary: empty, body: [] },
    });
    transcript.handle({ method: "replay_ended", params: { cursor: null } });

    const doneTool = transcript.tools.get("done-replayed") as Tool;
    const runningTool = transcript.tools.get("running-replayed") as Tool;
    assert.equal(doneTool.held, "none");
    assert.equal(doneTool.timer, undefined);
    assert.equal(runningTool.held, "none");
    assert.equal(runningTool.timer, undefined);

    result(transcript, "running-replayed");
    assert.equal(runningTool.held, "none");
    assert.equal(runningTool.timer, undefined);

    const live = call(transcript, "live-after-replay");
    assert.equal(live.held, "hidden");
    assert.notEqual(live.timer, undefined);

    transcript.handle({ method: "replay_started", params: { prepend: true } });
    transcript.handle({
      method: "tool_call",
      params: { id: "older-call", parent: null, name: "read", summary: empty, body: [] },
    });
    transcript.handle({ method: "replay_ended", params: { cursor: null } });
    assert.equal(transcript.buildOlder(), true);
    const olderTool = transcript.tools.get("older-call") as Tool;
    assert.equal(olderTool.held, "none");
    assert.equal(olderTool.timer, undefined);

    transcript.dispose();
  } finally {
    perf.mock.restore();
    mock.timers.reset();
  }
});

test("tool presentation uses monotonic performance.now even if wall-clock Date.now jumps backwards", () => {
  mock.timers.enable({ apis: ["setTimeout"], now: 1000 });
  let wall = 5000;
  let mono = 1000;
  const dateMock = mock.method(Date, "now", () => wall);
  const perfMock = mock.method(performance, "now", () => mono);
  try {
    const transcript = new Transcript({ running: () => true, fetch: () => {} });
    const tool = call(transcript, "mono");
    assert.equal(tool.held, "hidden");
    wall -= 60_000;
    mono += SHOW_DELAY_MS;
    mock.timers.tick(SHOW_DELAY_MS);
    assert.equal(tool.held, "none");
    transcript.dispose();
  } finally {
    perfMock.mock.restore();
    dateMock.mock.restore();
    mock.timers.reset();
  }
});

import assert from "node:assert/strict";
import { mock, test } from "node:test";
import { inputSource, MIN_RUNNING_MS, partsText, presentation, SHOW_DELAY_MS, Transcript } from "../src/transcript/model.svelte.ts";
import type { Text, Tool, TranscriptMessage } from "../src/transcript/model.svelte.ts";
import type { Part } from "$protocol";
import { formatToolElapsed } from "../src/time.svelte.ts";

import { app } from "../src/state.svelte.ts";

app.set("tools", "collapsed");
const empty = { text: "", runs: [] };

function call(transcript: Transcript, id: string) {
  transcript.handle({ method: "tool_call", params: { call_id: id, parent: null, name: "bash", summary: empty, body: [] } });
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
    transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
    transcript.handle({
      method: "tool_call",
      params: { call_id: "done-replayed", parent: null, name: "read", summary: empty, body: [] },
    });
    transcript.handle({
      method: "tool_result",
      params: { call_id: "done-replayed", is_error: false, summary: empty, body: [], time: 0, elapsed_ms: null },
    });
    transcript.handle({
      method: "tool_call",
      params: { call_id: "running-replayed", parent: null, name: "bash", summary: empty, body: [] },
    });
    transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });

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

    transcript.handle({ method: "replay_started", params: { from: 0, to: -1, last: 60 } });
    transcript.handle({
      method: "tool_call",
      params: { call_id: "older-call", parent: null, name: "read", summary: empty, body: [] },
    });
    transcript.handle({ method: "replay_ended", params: { from: 0, to: -1, last: 60 } });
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
  app.set("tools", "coalesced");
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
    result(transcript, "mono");
    assert.equal(tool.held, "none");
    transcript.dispose();
  } finally {
    perfMock.mock.restore();
    dateMock.mock.restore();
    mock.timers.reset();
  }
});

test("a reused call ID preserves the previous result and expansion", () => {
  app.set("tools", "coalesced");
  const transcript = new Transcript({ running: () => true, fetch: () => {} });
  const first = call(transcript, "id");
  assert.equal(first.held, "hidden");
  first.open = true;
  result(transcript, "id", true);
  assert.equal(first.held, "none");
  transcript.endRun();
  transcript.prompt("again", 1);
  const second = call(transcript, "id");
  result(transcript, "id");
  assert.equal(transcript.items.length, 3);
  assert.equal(first.state, "failed");
  assert.equal(first.open, true);
  assert.equal(second.open, false);
  assert.equal(second.state, "done");
  transcript.dispose();
});

test("active groups survive model waits and settle on visible prose or idle", () => {
  app.set("tools", "coalesced");
  for (const replay of [false, true]) {
    const transcript = new Transcript({ running: () => true, fetch: () => {} });
    if (replay) transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
    for (const id of ["1", "2", "3", "4", "5"]) {
      call(transcript, id);
      result(transcript, id);
    }
    transcript.handle({ method: "reply_started", params: { time: 1 } });
    if (replay) transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });
    const group = transcript.items[0];
    assert.equal(group.kind, "group");
    if (group.kind !== "group") throw new Error("expected a group");
    assert.equal(group.current, true);
    group.calls[0].groupOpen = true;
    group.calls[4].open = true;
    if (replay) transcript.endRun();
    else transcript.handle({ method: "reply", params: { text: "done", thinking: "", time: 2 } });
    assert.equal(group.current, false);
    assert.equal(group.calls[0].groupOpen, true);
    assert.equal(group.calls[4].open, true);
    transcript.dispose();
  }
});

test("paged replay groups calls as a single replay does", () => {
  app.set("tools", "coalesced");
  const messages: TranscriptMessage[] = [
    { method: "user_message", params: { text: "go", time: 1, images: [] } },
  ];
  const starts = [1];
  for (let index = 1; index <= 13; index += 1) {
    const id = String(index);
    if (index % 3 === 1) {
      starts.push(messages.length);
      messages.push({ method: "reply_started", params: { time: 1 } });
      messages.push({ method: "thinking_delta", params: "hmm" });
    }
    if (index % 3 !== 1) starts.push(messages.length);
    messages.push({ method: "tool_call", params: { call_id: id, parent: null, name: "bash", summary: empty, body: [] } });
    messages.push({
      method: "tool_result",
      params: { call_id: id, is_error: index === 7, summary: empty, body: [], time: 0, elapsed_ms: null },
    });
  }
  messages.push({ method: "reply", params: { text: "done", thinking: "", time: 2 } });

  const shape = (transcript: Transcript) => transcript.items.map((item) =>
    item.kind === "group" ? `group:${item.calls.map((tool) => tool.call.call_id).join(",")}:${item.current}`
    : item.kind === "tool" ? `tool:${item.call.call_id}`
    : item.kind
  );
  const replay = (transcript: Transcript, page: TranscriptMessage[], from: number, to: number) => {
    transcript.handle({ method: "replay_started", params: { from, to, last: 60 } });
    for (const message of page) transcript.handle(message);
    transcript.handle({ method: "replay_ended", params: { from, to, last: 60 } });
  };

  for (const end of [messages.length, messages.length - 1]) {
    const whole = new Transcript({ running: () => true, fetch: () => {} });
    replay(whole, messages.slice(0, end), 0, 60);
    const expected = shape(whole);
    whole.dispose();

    for (const first of starts) {
      for (const second of starts.filter((start) => start > first)) {
        const paged = new Transcript({ running: () => true, fetch: () => {} });
        replay(paged, messages.slice(second, end), 20, 60);
        replay(paged, messages.slice(first, second), 10, 19);
        while (paged.buildOlder());
        replay(paged, messages.slice(0, first), 0, 9);
        while (paged.buildOlder());
        assert.deepEqual(shape(paged), expected, `pages at ${first} and ${second}, end ${end}`);
        paged.dispose();
      }
    }
  }
});

test("a long replay builds only its last replies until older ones are requested", () => {
  const transcript = new Transcript({ running: () => false, fetch: () => {} });
  transcript.handle({ method: "replay_started", params: { from: 0, to: 499, last: 499 } });
  for (let index = 0; index < 500; index += 1) {
    transcript.handle({ method: "reply", params: { id: index, text: `reply ${index}`, thinking: "", time: index + 1 } });
  }
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 499, last: 499 } });
  assert.equal(transcript.items.length, 200);
  while (transcript.buildOlder());
  assert.equal(transcript.items.length, 500);
  transcript.dispose();
});

test("formatToolElapsed hides durations that would render as zero", () => {
  assert.equal(formatToolElapsed(0, false), "");
  assert.equal(formatToolElapsed(49, false), "");
  assert.equal(formatToolElapsed(50, false), "0.1s");
  assert.equal(formatToolElapsed(1240, false), "1.2s");
  assert.equal(formatToolElapsed(0, true), "");
  assert.equal(formatToolElapsed(999, true), "");
  assert.equal(formatToolElapsed(1000, true), "1s");
});

test("whitespace-only replies and deltas do not insert empty items or split tool groups", () => {
  const transcript = new Transcript({ running: () => true, fetch: () => {} });
  transcript.handle({ method: "replay_started", params: { from: 0, to: 60, last: 60 } });
  transcript.handle({ method: "tool_call", params: { call_id: "c1", parent: null, name: "bash", summary: empty, body: [] } });
  transcript.handle({ method: "tool_result", params: { call_id: "c1", is_error: false, summary: empty, body: [], time: 1, elapsed_ms: null } });
  transcript.handle({ method: "reply", params: { text: "\n", thinking: "  \n", time: 2 } });
  transcript.handle({ method: "reply", params: { text: "   \n\n", thinking: "", time: 3 } });
  transcript.handle({ method: "tool_call", params: { call_id: "c2", parent: null, name: "bash", summary: empty, body: [] } });
  transcript.handle({ method: "tool_result", params: { call_id: "c2", is_error: false, summary: empty, body: [], time: 4, elapsed_ms: null } });
  transcript.handle({ method: "replay_ended", params: { from: 0, to: 60, last: 60 } });

  assert.deepEqual(
    transcript.items.map((item) => item.kind),
    ["group"],
  );

  transcript.handle({ method: "reply_started", params: { time: 5 } });
  transcript.handle({ method: "text_delta", params: "\n" });
  transcript.handle({ method: "thinking_delta", params: "   " });
  assert.deepEqual(
    transcript.items.map((item) => item.kind),
    ["group"],
  );
  transcript.handle({ method: "text_delta", params: "hello" });
  assert.deepEqual(
    transcript.items.map((item) => item.kind),
    ["group", "assistant"],
  );

  transcript.handle({ method: "stream_discarded", params: { text: 5, thinking: 0, calls: [] } });
  assert.deepEqual(
    transcript.items.map((item) => item.kind),
    ["group"],
  );
  transcript.dispose();
});

test("toolElapsedMs uses background job duration once the job ends", async () => {
  const { toolElapsedMs } = await import("../src/transcript/model.svelte.ts");
  const tool = {
    startedMs: 1000,
    elapsedMs: 3,
  } as Parameters<typeof toolElapsedMs>[0];
  const runningJob = {
    id: "j1",
    agent: "s/0",
    call_id: "c1",
    title: "sleep",
    started_ms: 1000,
    ended_ms: null,
    status: null,
    code: null,
    progress: "",
    display: { text: "", runs: [] },
    result: [],
  };
  assert.equal(toolElapsedMs(tool, runningJob, "running", 4500), 3500);
  assert.equal(
    toolElapsedMs(tool, { ...runningJob, status: "completed", ended_ms: 3400 }, "done", 5000),
    2400,
  );
  assert.equal(toolElapsedMs({ startedMs: null, elapsedMs: 650 } as Parameters<typeof toolElapsedMs>[0], undefined, "done", 5000), 650);
});

test("partsText returns the displayed text of each part", () => {
  const diff = "@@ -1 +1 @@\n-a\n+b\n";
  assert.equal(partsText([{ bundle: { "text/plain": "one\n  two\n\n" } }] as Part[]), "one\n  two");
  assert.equal(partsText([{ bundle: { "text/plain": "edited", "text/x-diff": diff } }] as Part[]), diff.trimEnd());
  assert.equal(
    partsText([
      { title: { text: "stdout", runs: [] }, bundle: { "text/plain": "a" } },
      { title: { text: "stderr", runs: [] }, bundle: { "text/plain": "b" } },
    ] as Part[]),
    "stdout\na\nstderr\nb",
  );
  assert.equal(partsText([{ bundle: { "image/png": "aGk=" } }] as Part[]), "");
});

test("inputSource leaves out the notes after a command", () => {
  const note = { bundle: { "application/vnd.jig.segments+json": { text: "in /tmp", runs: [] } } };
  assert.equal(inputSource([{ bundle: { "text/x-shellscript": "ls" } }, note] as Part[]), "ls");
  assert.equal(inputSource([note] as Part[]), "in /tmp");
});

test("streamed text shows gradually and ends complete", async () => {
  const transcript = new Transcript({ running: () => false, fetch: () => {} });
  const text = "word ".repeat(200).trim();
  transcript.handle({ method: "reply_started", params: { time: 5 } });
  transcript.handle({ method: "text_delta", params: text });
  const item = transcript.items[0] as Text;
  const seen = new Set<string>();
  const deadline = Date.now() + 5000;
  transcript.endRun();
  while (item.text !== text && Date.now() < deadline) {
    seen.add(item.text);
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  assert.equal(item.text, text);
  assert.ok(seen.size > 1 && seen.size < 15, `${seen.size} updates`);
  for (const part of seen) assert.ok(text.startsWith(part));
  transcript.dispose();
});

import assert from "node:assert/strict";
import { test } from "node:test";
import { liveOf } from "../src/live.ts";

const idle = { run: null, activity: null, blocked: null, retry: null, failure: null };

test("an agent's status gives its sidebar state and activity", () => {
  assert.deepEqual(liveOf(idle), { state: "idle", activity: null });
  assert.deepEqual(liveOf({ ...idle, run: { started_ms: 1 }, activity: { text: "Reading", progress: null } }), {
    state: "working",
    activity: "Reading",
  });
  assert.deepEqual(liveOf({ ...idle, run: { started_ms: 1 }, blocked: "permission" }), {
    state: "blocked",
    activity: null,
  });
  assert.deepEqual(liveOf({ ...idle, failure: "overloaded" }), { state: "error", activity: "overloaded" });
});

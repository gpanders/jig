import assert from "node:assert/strict";
import { test } from "node:test";
import { agentNumber, rootId, sessionOf } from "../src/ids.ts";

test("rootId strips a trailing /0 and leaves other IDs unchanged", () => {
  assert.equal(rootId("s/0"), "s");
  assert.equal(rootId("s"), "s");
  assert.equal(rootId("s/1"), "s/1");
  assert.equal(rootId("s/10"), "s/10");
  assert.equal(rootId(""), "");
});

test("sessionOf extracts the session ID from root and child agent IDs", () => {
  assert.equal(sessionOf("s"), "s");
  assert.equal(sessionOf("s/0"), "s");
  assert.equal(sessionOf("s/1"), "s");
  assert.equal(sessionOf("20260101T120000-abc/2"), "20260101T120000-abc");
  assert.equal(sessionOf(""), "");
});

test("agentNumber is 0 for a root agent and N for agent N", () => {
  assert.equal(agentNumber("s"), 0);
  assert.equal(agentNumber("s/0"), 0);
  assert.equal(agentNumber("20260101T120000-abc/12"), 12);
});

import assert from "node:assert/strict";
import { test } from "node:test";
import { rootId, sessionOf } from "../src/ids.ts";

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

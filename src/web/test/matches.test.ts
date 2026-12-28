import assert from "node:assert/strict";
import { test } from "node:test";
import { arrange, bestMatch, matchStarts } from "../src/matches.ts";

const hits = (...agents: string[]) => agents.map((agent) => ({ agent }));

test("matches are in transcript order, and the agent with the latest match is last", () => {
  const found = hits("s/0", "s/1", "s", "s/1");
  assert.deepEqual(arrange(found, true), [{ agent: "s/1", at: [3, 1] }, { agent: "s", at: [2, 0] }]);
  assert.deepEqual(arrange(found, false), [{ agent: null, at: [3, 2, 1, 0] }]);
  assert.deepEqual(arrange([], false), []);
});

test("text matches in either case, and its punctuation is literal", () => {
  assert.deepEqual(matchStarts("Test a.b test aXb TEST", "test"), [0, 9, 18]);
  assert.deepEqual(matchStarts("a.b aXb", "A.B"), [0]);
  assert.deepEqual(matchStarts("anything", ""), []);
});

test("a match is found by the text around it", () => {
  const text = "a decltest two tests | test x | | test x |";
  const starts = matchStarts(text, "test");
  const find = (before: string, after: string, skipped = 0) =>
    starts[bestMatch(text, starts, 4, { before, after }, skipped)];
  assert.equal(find("a decl", " two **tests**"), 6);
  assert.equal(find("decltest two", "s | test"), 15);
  assert.equal(find("| ", " x |"), text.lastIndexOf("test"));
  assert.equal(bestMatch(text, [], 4, { before: "", after: "" }, 0), -1);
});

test("equal surroundings pick the match by the number of later ones", () => {
  const text = "- test x\n- test x\n- test x";
  const starts = matchStarts(text, "test");
  const around = { before: "", after: "" };
  assert.equal(bestMatch(text, starts, 4, around, 0), 2);
  assert.equal(bestMatch(text, starts, 4, around, 1), 1);
  assert.equal(bestMatch(text, starts, 4, around, 9), 0);
});

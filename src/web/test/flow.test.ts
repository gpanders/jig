import assert from "node:assert/strict";
import { test } from "node:test";
import { DRAIN_MS, Flow } from "../src/transcript/flow.ts";

/** The text's length after each update of `step` ms, until all of it shows. */
function lengths(text: string, step: number) {
  const flow = new Flow();
  flow.arrive(text.length);
  const shown = [0];
  while (shown.at(-1)! < text.length) shown.push(flow.next(text, shown.at(-1)!, step));
  return shown;
}

test("a burst of text shows in even steps within the drain time", () => {
  const shown = lengths("word ".repeat(120), 60);
  assert.ok(shown.length - 1 <= Math.ceil(DRAIN_MS / 60), `${shown.length - 1} updates`);
  assert.ok(shown.length > 5);
  const steps = shown.slice(1, -1).map((end, index) => end - shown[index]);
  assert.ok(Math.max(...steps) - Math.min(...steps) <= 10, `${steps}`);
});

test("text shows in whole words", () => {
  const text = "several different words arrive together in one long burst of text";
  for (const end of lengths(text, 60).slice(1)) assert.ok(end === text.length || text[end] === " ", text.slice(0, end));
});

test("the last word of a burst shows whole", () => {
  assert.deepEqual(lengths("hello world", 60), [0, 5, 11]);
  assert.deepEqual(lengths("pong", 60), [0, 4]);
});

test("a long run of text without spaces shows without splitting a character", () => {
  const text = "😀".repeat(200);
  const shown = lengths(text, 60);
  assert.ok(shown.length > 5);
  for (const end of shown) assert.equal(end % 2, 0);
});

test("a late update shows the text that its delay covers", () => {
  const flow = new Flow();
  const text = "word ".repeat(120);
  flow.arrive(text.length);
  assert.equal(flow.next(text, 0, DRAIN_MS * 3), text.length);
});

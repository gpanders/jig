import assert from "node:assert/strict";
import { test } from "node:test";
import { partName, usageText, variableRuns } from "../src/footer/value.ts";

const usage = {
  model: "m",
  request: { input: 0, output: 0, cache_read: 0, cache_write: 0 },
  session: { m: { input: 1000, output: 1500, cache_read: 3000, cache_write: 0 } },
  cost: { usd: 1.234, unpriced: 1 },
  costs: {},
  context_tokens: 10,
  context_window: 100,
};

test("usage parts show totals, and nothing without usage", () => {
  assert.deepEqual(
    ["usage.cost", "usage.input", "usage.output", "usage.cache_hit"].map((name) => usageText(name, usage)),
    ["$1.23+", "4K in", "1.5K out", "75% cached"],
  );
  assert.equal(usageText("usage.cost", null), "");
  assert.equal(usageText("usage.cost", { ...usage, cost: { usd: 0, unpriced: 0 } }), "");
});

test("a script variable shows as text, a styled span, or several spans", () => {
  assert.deepEqual(variableRuns("main"), [{ text: "main" }]);
  assert.deepEqual(variableRuns(3), [{ text: "3" }]);
  assert.deepEqual(variableRuns(["1 failing", { role: "warning" }]), [{ text: "1 failing", role: "warning" }]);
  assert.deepEqual(variableRuns([["a", { role: "error" }], "b"]), [{ text: "a", role: "error" }, { text: "b" }]);
  assert.deepEqual(variableRuns(null), []);
  assert.deepEqual(variableRuns(""), []);
});

test("a part's name is its value's name, and fixed text has none", () => {
  assert.equal(partName("cwd"), "cwd");
  assert.equal(partName({ part: "context", as: "ring" }), "context");
  assert.equal(partName({ text: "x" }), null);
});

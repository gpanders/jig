import assert from "node:assert/strict";
import { test } from "node:test";
import type { Footer } from "../src/options.ts";
import { dropIndex, partLabel, placePart, unusedParts } from "../src/settings/footer.ts";
import { findRows } from "../src/settings/rows.ts";

const footer: Footer = { left: ["cwd", "title"], right: ["model", "context"] };

test("a footer part moves within a side, to the other side, in, and out", () => {
  assert.deepEqual(placePart(footer, "cwd", { side: "left", index: 0 }, { side: "left", index: 2 }).left, ["title", "cwd"]);
  assert.deepEqual(placePart(footer, "title", { side: "left", index: 1 }, { side: "left", index: 0 }).left, ["title", "cwd"]);
  assert.deepEqual(placePart(footer, "cwd", { side: "left", index: 0 }, { side: "right", index: 1 }), {
    left: ["title"], right: ["model", "cwd", "context"],
  });
  assert.deepEqual(placePart(footer, "usage.cost", null, { side: "right", index: 2 }).right, ["model", "context", "usage.cost"]);
  assert.deepEqual(placePart(footer, "model", { side: "right", index: 0 }, null).right, ["context"]);
  assert.deepEqual(footer, { left: ["cwd", "title"], right: ["model", "context"] });
});

test("the unused parts leave out the parts in the footer", () => {
  assert.deepEqual(unusedParts({ left: ["var.branch"], right: ["model", { part: "context", as: "bar" }] }, ["branch", "checks"]), [
    "cwd", "title", "thinking", "usage.cost", "usage.input", "usage.output", "usage.cache_hit", "var.checks",
  ]);
  assert.equal(partLabel("var.checks"), "var.checks");
  assert.equal(partLabel("usage.cost"), "Cost");
});

test("a dropped part goes before the first part whose middle is past the pointer", () => {
  const chips = [{ left: 0, right: 40, bottom: 20 }, { left: 50, right: 90, bottom: 20 }, { left: 0, right: 40, bottom: 50 }];
  assert.equal(dropIndex(chips, 10, 10), 0);
  assert.equal(dropIndex(chips, 45, 10), 1);
  assert.equal(dropIndex(chips, 95, 30), 3);
  assert.equal(dropIndex(chips, 5, 30), 2);
  assert.equal(dropIndex([], 5, 5), 0);
});

test("a settings search matches names, pages, and choices", () => {
  const ids = (query: string) => findRows(query).map((row) => row.id);
  assert.deepEqual(ids("finished"), ["notify.finished"]);
  assert.ok(ids("font").includes("font.code"));
  assert.ok(ids("dark").includes("scheme"));
  assert.ok(ids("notif").includes("notifications"));
  assert.deepEqual(ids("zzz"), []);
});

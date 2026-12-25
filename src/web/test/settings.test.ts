import assert from "node:assert/strict";
import { test } from "node:test";
import type { FooterPart } from "../src/options.ts";
import { dropIndex, partLabel, placePart, unusedParts } from "../src/settings/footer.ts";
import { findRows } from "../src/settings/rows.ts";

const footer: FooterPart[] = ["cwd", "title", "spacer", "model"];

test("a footer part moves, comes in, and goes out", () => {
  assert.deepEqual(placePart(footer, "cwd", 0, 2), ["title", "cwd", "spacer", "model"]);
  assert.deepEqual(placePart(footer, "model", 3, 0), ["model", "cwd", "title", "spacer"]);
  assert.deepEqual(placePart(footer, "usage.cost", null, 4), ["cwd", "title", "spacer", "model", "usage.cost"]);
  assert.deepEqual(placePart(footer, "spacer", 2, null), ["cwd", "title", "model"]);
  assert.deepEqual(footer, ["cwd", "title", "spacer", "model"]);
});

test("the unused parts leave out the parts in the footer, but always offer a spacer", () => {
  assert.deepEqual(unusedParts(["var.branch", "spacer", "model", { part: "context", as: "bar" }], ["branch", "checks"]), [
    "spacer", "cwd", "title", "thinking", "usage.cost", "usage.input", "usage.output", "usage.cache_hit", "var.checks",
  ]);
  assert.equal(partLabel("var.checks"), "var.checks");
  assert.equal(partLabel("usage.cost"), "Cost");
  assert.equal(partLabel("spacer"), "Spacer");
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

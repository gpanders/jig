import assert from "node:assert/strict";
import { test } from "node:test";
import { abbreviatePath, fitPath, pathBasename, shortPath } from "../src/path.ts";

test("shortPath replaces leading home directory with tilde", () => {
  assert.equal(shortPath("/Users/alex/Developer/project"), "~/Developer/project");
  assert.equal(shortPath("/home/alex/work"), "~/work");
  assert.equal(shortPath("/Users/alex"), "~");
  assert.equal(shortPath("/var/tmp/work"), "/var/tmp/work");
});

test("abbreviatePath collapses parent segments while preserving hidden prefixes and basename", () => {
  assert.equal(abbreviatePath("/Users/alex/Developer/org/workspaces/feature"), "~/D/o/w/feature");
  assert.equal(abbreviatePath("/Users/alex/Developer/app/.workspaces/fix"), "~/D/a/.w/fix");
  assert.equal(abbreviatePath("/var/lib/service"), "/v/l/service");
  assert.equal(abbreviatePath("/Users/alex/app/"), "~/app");
  assert.equal(abbreviatePath("/Users/alex"), "~");
  assert.equal(abbreviatePath("/"), "/");
});

test("pathBasename returns the final path segment", () => {
  assert.equal(pathBasename("/Users/alex/Developer/org/feature"), "feature");
  assert.equal(pathBasename("/Users/alex/Developer/org/feature/"), "feature");
  assert.equal(pathBasename("/Users/alex"), "~");
  assert.equal(pathBasename("/"), "/");
});

test("fitPath picks the longest representation that fits in the available width", () => {
  const path = "/Users/alex/Developer/org/workspaces/feature";
  const measure = (text: string) => text.length * 10;

  assert.equal(fitPath(path, 500, measure), "~/Developer/org/workspaces/feature");
  assert.equal(fitPath(path, 160, measure), "~/D/o/w/feature");
  assert.equal(fitPath(path, 100, measure), "feature");
  assert.equal(fitPath(path, 40, measure), "feature");
  assert.equal(fitPath(path, 0, measure), "~/Developer/org/workspaces/feature");
});

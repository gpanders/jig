import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInThisContext } from "node:vm";
import { highlightLines } from "../src/render.ts";

runInThisContext(readFileSync(new URL("../public/vendor/highlight.min.js", import.meta.url), "utf8"));

test("extensions, file names, and MIME types select the language of a code block", () => {
  for (const hint of [
    ".bash_profile", ".profile", "htm", "Makefile", "pyi", "toml", "tsx",
    "text/x-csrc", "text/x-diff", "text/x-markdown", "text/x-toml; charset=utf-8", "text/x-yaml", "text/yaml",
  ]) {
    assert.ok(highlightLines("text", hint), hint);
  }
});

test("a language without a highlighter shows as plain text", () => {
  for (const hint of ["", "constructor", "unknown", "text/plain; charset=utf-8"]) {
    assert.equal(highlightLines("text", hint)?.join("") ?? "text", "text", hint);
  }
});

import assert from "node:assert/strict";
import { test } from "node:test";
import { BUILTIN_ICONS, isValidIconsOption, parseIcon, resolveIcon } from "../src/icons.ts";

test("all built-in icons parse into safe whitelisted shapes", () => {
  for (const [name, source] of Object.entries(BUILTIN_ICONS)) {
    const parsed = parseIcon(source);
    assert.ok(parsed, `built-in icon ${name} failed to parse`);
    assert.ok(parsed.shapes.length > 0, `built-in icon ${name} has no shapes`);
  }
});

test("resolveIcon applies overrides, disables, and unknown names", () => {
  assert.ok(resolveIcon("terminal", {}));
  assert.equal(resolveIcon("unknown-icon", {}), null);
  assert.equal(resolveIcon("terminal", false), null);
  assert.equal(resolveIcon("terminal", { terminal: false }), null);

  const custom = resolveIcon("custom", { custom: "M4 4L20 20" });
  assert.ok(custom);
  assert.equal(custom.viewBox, "0 0 24 24");
  assert.equal(custom.shapes.length, 1);
  assert.equal(custom.shapes[0].tag, "path");
});

test("parseIcon strips unsafe elements and rejects malformed inputs", () => {
  const withScript = parseIcon(
    '<svg viewBox="0 0 24 24"><script>alert(1)</script><foreignObject/><path d="M2 2L22 22" onclick="alert(1)"/></svg>',
  );
  assert.ok(withScript);
  assert.equal(withScript.shapes.length, 1);
  assert.equal(withScript.shapes[0].tag, "path");
  assert.equal("onclick" in withScript.shapes[0], false);

  assert.equal(parseIcon(""), null);
  assert.equal(parseIcon("<svg><script>alert(1)</script></svg>"), null);
  assert.equal(parseIcon("javascript:alert(1)"), null);
});

test("isValidIconsOption accepts false, empty array, and string/false map", () => {
  assert.equal(isValidIconsOption(false), true);
  assert.equal(isValidIconsOption([]), true);
  assert.equal(isValidIconsOption({ copy: false, custom: "M0 0L10 10" }), true);
  assert.equal(isValidIconsOption(true), false);
  assert.equal(isValidIconsOption({ copy: true }), false);
  assert.equal(isValidIconsOption({ copy: 123 }), false);
});

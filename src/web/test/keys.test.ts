import assert from "node:assert/strict";
import { test } from "node:test";
import { findBinding, isBinding, keyLabel, labelFor, type KeyBinding } from "../src/keys.ts";

const press = (key: string, modifiers = "", code = "") => ({
  key,
  code,
  ctrlKey: modifiers.includes("ctrl"),
  altKey: modifiers.includes("alt"),
  shiftKey: modifiers.includes("shift"),
  metaKey: modifiers.includes("super"),
});
const always = () => true;
const runs = (key: string, event: ReturnType<typeof press>, typing = false) =>
  findBinding([{ key, action: "compact" }], event, always, typing) !== undefined;

test("a key matches with exactly its modifiers, in any order and by any alias", () => {
  assert.ok(runs("ctrl+m", press("m", "ctrl")));
  assert.ok(!runs("ctrl+m", press("m", "ctrl shift")));
  assert.ok(!runs("ctrl+m", press("m")));
  assert.ok(runs("shift+control+P", press("P", "ctrl shift")));
  assert.ok(runs("cmd+k", press("k", "super")));
  assert.ok(runs("G", press("G", "shift")));
  assert.ok(!runs("G", press("g")));
});

test("named keys, symbols, and keys that Option or another layout changes match", () => {
  assert.ok(runs("alt+left", press("ArrowLeft", "alt")));
  assert.ok(runs("space", press(" ")));
  assert.ok(runs("f5", press("F5")));
  assert.ok(runs("ctrl+?", press("?", "ctrl shift")));
  assert.ok(runs("alt+h", press("˙", "alt", "KeyH")));
  assert.ok(runs("alt+n", press("Dead", "alt", "KeyN")));
  assert.ok(runs("ctrl+k", press("л", "ctrl", "KeyK")));
});

test("the newest available binding of a key runs, and one without an action blocks older ones", () => {
  const bindings: KeyBinding[] = [
    { key: "ctrl+k", action: "web.command_palette" },
    { key: "ctrl+k", action: "compact" },
  ];
  const event = press("k", "ctrl");
  assert.equal(findBinding(bindings, event, always, false)?.action, "compact");
  assert.equal(findBinding(bindings, event, ({ action }) => action !== "compact", false)?.action, "web.command_palette");
  assert.equal(findBinding([...bindings, { key: "ctrl+k" }], event, always, false), undefined);
});

test("a key that types a character does not run a binding in a text field", () => {
  assert.ok(runs("g", press("g")));
  assert.ok(!runs("g", press("g"), true));
  assert.ok(!runs("G", press("G", "shift"), true));
  assert.ok(runs("ctrl+g", press("g", "ctrl"), true));
  assert.ok(runs("f5", press("F5"), true));
});

test("a binding needs one valid key, a known web action, and a table of arguments", () => {
  assert.ok(isBinding({ key: "ctrl+m", action: "web.record" }));
  assert.ok(isBinding({ key: "alt+up", action: "web.prev_prompt" }));
  assert.ok(isBinding({ key: "alt+down", action: "web.next_prompt" }));
  assert.ok(isBinding({ key: "ctrl+shift+c", action: "compact", args: { instructions: "x" } }));
  assert.ok(isBinding({ key: "ctrl+k" }));
  for (const key of ["", "ctrl", "ctrl+", "ctrl+nope", "a+b", "ctrl+s>v", "transcript/j", 3]) {
    assert.ok(!isBinding({ key, action: "compact" }), String(key));
  }
  assert.ok(!isBinding({ key: "ctrl+m", action: "web.nope" }));
  assert.ok(!isBinding({ key: "ctrl+m", action: "compact", args: "x" }));
});

test("a key's label shows its modifiers and base key", () => {
  assert.equal(keyLabel("ctrl+m"), "Ctrl+M");
  assert.equal(keyLabel("shift+alt+pageup"), "Alt+Shift+PageUp");
});

test("an action's label is its newest key that no newer binding uses", () => {
  const bindings = [{ key: "ctrl+m", action: "web.record" }, { key: "alt+r", action: "web.record" }];
  assert.equal(labelFor(bindings, "web.record"), "Alt+R");
  assert.equal(labelFor([...bindings, { key: "opt+r" }], "web.record"), "Ctrl+M");
  assert.equal(labelFor([...bindings, { key: "alt+r", action: "compact" }], "web.record"), "Ctrl+M");
  assert.equal(labelFor(bindings, "compact"), "");
});

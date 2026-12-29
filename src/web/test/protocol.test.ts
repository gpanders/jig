import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

test("the core and proxy export separate TypeScript declarations", () => {
  const generated = new URL("../generated/", import.meta.url);
  const core = readFileSync(new URL("protocol.ts", generated), "utf8");
  const proxy = readFileSync(new URL("proxy.ts", generated), "utf8");
  for (const name of ["Requests", "Results", "Notifications", "AgentSnapshot", "PartInput"]) {
    assert.ok(core.includes(`export interface ${name} `) || core.includes(`export type ${name} `));
    assert.ok(!proxy.includes(name));
  }
  for (const name of ["SessionEntry", "LiveState", "LiveStatus"]) {
    assert.ok(proxy.includes(`export interface ${name} `) || proxy.includes(`export type ${name} `));
    assert.ok(!core.includes(name));
  }
  assert.match(core, /text\?: string \| null;/);
  assert.match(core, /input: Input \| null;/);
  assert.match(core, /actions\?: Array<string>;/);
  assert.match(core, /dialog_opened: Dialog;/);
  assert.match(core, /\/\*\* [^\n]+ \*\/\n  text_delta: string;/);
});

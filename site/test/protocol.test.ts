import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { scenarios, steps, type Entry, type Protocol } from "../src/lib/protocol.ts";
import * as notes from "../src/lib/protocol-notes.ts";

const facts = JSON.parse(readFileSync(new URL("../../zig-out/review/facts.json", import.meta.url), "utf8"));
const protocol: Protocol = facts.protocol;
const traces = new URL("../protocol/traces/", import.meta.url);
const names = (variants: { name: string }[]) => variants.map((v) => v.name).sort();

test("the descriptions name exactly the protocol's requests, messages and errors", () => {
  assert.deepEqual(Object.keys(notes.requests).sort(), names(protocol.requests));
  assert.deepEqual(Object.keys(notes.messages).sort(), names(protocol.messages));
  assert.deepEqual(Object.keys(notes.errors).sort(), names(protocol.errors));
  for (const { group } of Object.values(notes.messages)) assert.ok(notes.groups.includes(group), group);
});

test("each scenario has a trace", () => {
  const files = readdirSync(traces).map((f) => f.replace(/\.json$/, ""));
  assert.deepEqual(files.sort(), scenarios.map((s) => s.name).sort());
});

test("each request in a trace gets exactly one response, after the request", () => {
  for (const { name } of scenarios) {
    const entries: Entry[] = JSON.parse(readFileSync(new URL(`${name}.json`, traces), "utf8"));
    const all = steps(entries);
    for (const step of all.filter((s) => s.kind === "request")) {
      const responses = all.filter((s) => s.request === step.index);
      assert.equal(responses.length, 1, `${name}: ${step.method}`);
      assert.ok(responses[0].index > step.index);
    }

    for (const step of all.filter((s) => s.kind === "message")) assert.ok(step.method in notes.messages, step.method);
  }
});

test("an agent_updated repeats state unless it starts or ends a run, and actions always repeat state", () => {
  const update = (started_ms: number | null) => ({ from: "core" as const, line: { method: "agent_updated", params: { id: "s", started_ms } } });
  const all = steps([
    { from: "core", line: { method: "agent_started", params: { id: "s", started_ms: null } } },
    update(1),
    update(1),
    { from: "core", line: { method: "actions", params: [] } },
    update(null),
    update(null),
  ]);
  assert.deepEqual(
    all.map((s) => s.repeats),
    [false, false, true, true, false, true],
  );
});

test("a response takes the method of its request", () => {
  const all = steps([
    { from: "ui", line: { id: 1, method: "attach", params: { version: 1 } } },
    { from: "core", line: { method: "status", agent: "a", params: {} } },
    { from: "core", line: { id: 1, error: { code: "incompatible", message: "" } } },
  ]);
  assert.deepEqual(
    all.map((s) => [s.kind, s.method, s.request]),
    [
      ["request", "attach", undefined],
      ["message", "status", undefined],
      ["error", "attach", 0],
    ],
  );
});

import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { scenarios, steps, type Entry, type Protocol } from "../src/lib/protocol.ts";
import schema from "../generated/protocol.json" with { type: "json" };
import facts from "../generated/facts.json" with { type: "json" };

const protocol: Protocol = facts.protocol;
const traces = new URL("../protocol/traces/", import.meta.url);
const names = (variants: { name: string }[]) => variants.map((v) => v.name).sort();

test("the reference documents every wire method, result and error", () => {
  for (const key of ["requests", "results", "messages", "errors"] as const) {
    assert.deepEqual(names(schema[key]), names(protocol[key]).filter((name) => name !== "response"));
  }
  for (const item of schema.errors) assert.ok(item.doc, item.name);
  type Field = { kind: string; target: string; fields: Field[] };
  const types = new Set(names(schema.types));
  for (const item of [...schema.types, ...schema.requests, ...schema.messages, ...schema.results]) {
    assert.ok(item.doc, item.name);
    for (const field of item.fields) {
      if (field.name && item.kind !== "enumeration") assert.ok(field.doc, `${item.name}.${field.name}`);
    }
    const pending: Field[] = [item];
    while (pending.length) {
      const field = pending.pop()!;
      if (field.kind === "reference") assert.ok(types.has(field.target), field.target);
      pending.push(...field.fields);
    }
  }
  const attach = schema.requests.find((r) => r.name === "attach")!;
  assert.equal(attach.fields.find((f) => f.name === "version")?.optional, false);
  assert.ok(attach.fields.find((f) => f.name === "option_maps")?.doc);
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

    for (const step of all.filter((s) => s.kind === "message")) assert.ok(schema.messages.some((m) => m.name === step.method), step.method);
  }
});

test("an agent_updated repeats state unless it starts or ends a run, and actions always repeat state", () => {
  const update = (started_ms: number | null) => ({ from: "core" as const, line: { method: "agent_updated", params: { agent: { id: "s" }, state: { started_ms } } } });
  const all = steps([
    { from: "core", line: { method: "agent_started", params: { agent: { id: "s" }, state: { started_ms: null } } } },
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

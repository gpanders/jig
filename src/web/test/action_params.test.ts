import assert from "node:assert/strict";
import test from "node:test";
import type { OptionsResult, Param } from "$protocol";
import { ActionParamFlow, needsParamPrompt } from "../src/header/actionParams.ts";

function makeParam(overrides: Partial<Param> & { name: string }): Param {
  return {
    label: "",
    description: "",
    kind: "text",
    required: true,
    prompt: true,
    placeholder: "",
    value: "",
    options: [],
    selected: [],
    multiple: false,
    custom: false,
    skip_single: false,
    dynamic: false,
    ...overrides,
  };
}

test("needsParamPrompt checks required and interactive prompt flags", () => {
  assert.equal(needsParamPrompt([], true), false);
  assert.equal(needsParamPrompt([makeParam({ name: "a", required: false, prompt: false })], true), false);
  assert.equal(needsParamPrompt([makeParam({ name: "instructions", required: false, prompt: true })], true), true);
  assert.equal(needsParamPrompt([makeParam({ name: "instructions", required: false, prompt: true })], false), false);
  assert.equal(needsParamPrompt([makeParam({ name: "session", required: true, prompt: false })], false), true);
});

test("ActionParamFlow steps through skip_single, dynamic options, and optional text", async () => {
  const params: Param[] = [
    makeParam({
      name: "space",
      label: "Space",
      kind: "choice",
      skip_single: true,
      options: [{ label: "Only", detail: "", value: "sp-1" }],
    }),
    makeParam({
      name: "thread",
      label: "Thread",
      kind: "choice",
      dynamic: true,
    }),
    makeParam({
      name: "note",
      label: "Note",
      kind: "text",
      required: false,
      prompt: true,
      placeholder: "Optional note",
    }),
  ];

  const calls: Array<{ param: string; args: Record<string, unknown> }> = [];
  const load = async (param: string, args: Record<string, unknown>): Promise<OptionsResult> => {
    calls.push({ param, args: { ...args } });
    return {
      options: [
        { label: "First", detail: "older", value: "t-1" },
        { label: "Second", detail: "latest", value: "t-2" },
      ],
      selected: [1],
      value: "",
      placeholder: "Pick thread",
    };
  };

  const flow = new ActionParamFlow(params, {}, true);
  const step1 = await flow.next(load);
  assert.equal(step1.done, false);
  assert.equal(step1.param.name, "thread");
  assert.deepEqual(calls, [{ param: "thread", args: { space: "sp-1" } }]);
  assert.equal(step1.options.length, 2);
  assert.deepEqual(step1.selected, [1]);

  flow.submitChoice(1);
  const step2 = await flow.next(load);
  assert.equal(step2.done, false);
  assert.equal(step2.param.name, "note");
  assert.equal(step2.kind, "text");

  flow.submitText("   ");
  const done = await flow.next(load);
  assert.equal(done.done, true);
  assert.deepEqual(done.args, { space: "sp-1", thread: "t-2" });
});

test("ActionParamFlow handles custom text and multiple choices", async () => {
  const params: Param[] = [
    makeParam({
      name: "tags",
      kind: "choice",
      multiple: true,
      options: [
        { label: "Bug", detail: "", value: "bug" },
        { label: "Docs", detail: "", value: null },
      ],
    }),
    makeParam({
      name: "target",
      kind: "choice",
      custom: true,
      options: [{ label: "Default", detail: "", value: "d1" }],
    }),
  ];
  const flow = new ActionParamFlow(params);
  const load = async (): Promise<OptionsResult> => ({ options: [], selected: [], value: "", placeholder: "" });

  const step1 = await flow.next(load);
  assert.equal(step1.done, false);
  flow.submitMultiple([0, 1]);

  const step2 = await flow.next(load);
  assert.equal(step2.done, false);
  flow.submitCustom("https://example.test/thread/9");

  const done = await flow.next(load);
  assert.equal(done.done, true);
  assert.deepEqual(done.args, {
    tags: ["bug", "Docs"],
    target: "https://example.test/thread/9",
  });
});

test("custom text joins the picked options of a parameter with multiple choices", async () => {
  const flow = new ActionParamFlow([
    makeParam({
      name: "tags",
      kind: "choice",
      multiple: true,
      custom: true,
      options: [
        { label: "Bug", detail: "", value: "bug" },
        { label: "Docs", detail: "", value: null },
      ],
    }),
  ]);
  const load = async (): Promise<OptionsResult> => ({ options: [], selected: [], value: "", placeholder: "" });

  await flow.next(load);
  assert.equal(flow.submitCustom(" urgent ", [1, 0]), true);
  const done = await flow.next(load);
  assert.equal(done.done, true);
  assert.deepEqual(done.args, { tags: ["bug", "Docs", "urgent"] });
});

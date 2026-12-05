import assert from "node:assert/strict";
import { test } from "node:test";
import { Connection } from "../src/connection.svelte.ts";
import { Pane } from "../src/pane.svelte.ts";
import { app } from "../src/state.svelte.ts";

function setup() {
  const sent: { method: string; params: unknown }[] = [];
  const panes: Pane[] = [];
  const host = { panes: () => panes, focused: () => panes[0] };
  const connection = new Connection((method: string, params?: unknown) => {
    sent.push({ method, params });
    return 0;
  }, host);
  connection.connecting = "s";
  const open = (agent: string) => {
    const pane = new Pane(connection, agent);
    panes.push(pane);
    return pane;
  };
  const attach = () => connection.attached({
    session: { id: "s", model: "m", level: null, cwd: "/", models: [], vars: null },
    options: {},
    dialogs: [],
    agents: [
      { id: "s/0", parent: "", call: "", name: "main", title: "", model: "m", level: null },
      { id: "s/1", parent: "s/0", call: "c1", name: "child", title: "", model: "n", level: "low" },
    ],
    jobs: [],
    usage: null,
  });
  return { connection, sent, panes, open, attach };
}

function texts(pane: Pane) {
  return pane.feed.transcript.items.map((item) => ("text" in item ? item.text : item.kind));
}

test("two panes on two agents get their own transcripts", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  const child = open("s/1");
  attach();
  connection.handle({ method: "user_message", params: { text: "to main", time: 1 }, agent: "s" });
  connection.handle({ method: "user_message", params: { text: "to child", time: 2 }, agent: "s/1" });
  connection.handle({ method: "queued_prompt", params: "queued", agent: "s/1" });
  assert.deepEqual(texts(main), ["to main"]);
  assert.deepEqual(texts(child), ["to child"]);
  assert.deepEqual(main.feed.queued, []);
  assert.deepEqual(child.feed.queued, ["queued"]);
});

test("a notice shows in the panes of the agents it lists, or in every pane", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  const child = open("s/1");
  attach();
  connection.handle({ method: "notice", params: { kind: "warning", text: "careful", agents: ["s/1"] } });
  connection.handle({ method: "notice", params: { kind: "info", text: "hello", agents: [] } });
  assert.deepEqual(texts(main), ["hello"]);
  assert.deepEqual(texts(child), ["careful", "hello"]);
});

test("each pane shows its own agent's usage", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  const child = open("s/1");
  attach();
  const usage = { model: "n", request: {}, session: {}, cost: { usd: 1, unpriced: false }, costs: {}, context_tokens: 5, context_window: 10 };
  connection.handle({ method: "usage", params: usage, agent: "s/1" });
  assert.deepEqual(child.feed.usage, usage);
  assert.equal(main.feed.usage, null);
});

test("a pane on a child agent starts with and follows that agent's selection", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  attach();
  const child = open("s/1");
  assert.deepEqual(main.feed.selection, { model: "m", level: null });
  assert.deepEqual(child.feed.selection, { model: "n", level: "low" });
  connection.handle({
    method: "agent_update",
    params: { id: "s/1", parent: "s/0", call: "c1", name: "child", title: "", model: "n", level: "high" },
  });
  assert.deepEqual(child.feed.selection, { model: "n", level: "high" });
});

test("a dialog names the agent that asks when the session has child agents", () => {
  const { connection, attach } = setup();
  attach();
  assert.equal(connection.asker("s/1"), "child");
  connection.handle({ method: "agent_end", params: "s/1" });
  assert.equal(connection.asker("s/0"), "");
});

test("the root's messages reach a pane on it under either of its ids", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  attach();
  connection.handle({ method: "user_message", params: { text: "hi", time: 1 }, agent: "s/0" });
  assert.deepEqual(texts(main), ["hi"]);
});

test("a submit from a pane names its agent", async () => {
  const { sent, open, attach } = setup();
  open("s");
  const child = open("s/1");
  attach();
  child.prompt = "hello";
  await child.submit(false);
  assert.deepEqual(sent.at(-1), { method: "submit", params: { agent: "s/1", text: "hello" } });
  assert.equal(child.prompt, "");
});

test("panes on one agent share one subscription", () => {
  const { sent, open, attach } = setup();
  open("s");
  const first = open("s/1");
  const second = open("s/1");
  attach();
  const calls = (method: string) => sent.filter((call) => call.method === method && call.params === "s/1").length;
  assert.equal(calls("subscribe"), 1);
  assert.equal(first.feed, second.feed);
  first.close();
  assert.equal(calls("unsubscribe"), 0);
  second.close();
  assert.equal(calls("unsubscribe"), 1);
});

test("showing an agent in a pane moves the pane's subscription", () => {
  const { sent, open, attach } = setup();
  const pane = open("s");
  attach();
  pane.show("s/1");
  assert.equal(pane.agent, "s/1");
  assert.deepEqual(sent.slice(-3).map((call) => [call.method, call.params]), [
    ["unsubscribe", "s"],
    ["subscribe", "s/1"],
    ["replay", { agent: "s/1", limit: 120 }],
  ]);
});

test("a pane on a child agent that ends keeps its transcript and follows the agent when it runs again", () => {
  const { connection, sent, open, attach } = setup();
  open("s");
  const child = open("s/1");
  attach();
  connection.handle({ method: "user_message", params: { text: "look", time: 1 }, agent: "s/1" });
  connection.handle({ method: "agent_end", params: "s/1" });
  connection.handle({ method: "subscription_end", params: "s/1" });
  assert.deepEqual(texts(child), ["look"]);
  const subscribes = () => sent.filter((call) => call.method === "subscribe" && call.params === "s/1").length;
  assert.equal(subscribes(), 1);

  connection.handle({
    method: "agent_start",
    params: { id: "s/1", parent: "s/0", call: "c1", name: "child", title: "", model: "n", level: "low" },
  });
  assert.equal(subscribes(), 2);
  assert.deepEqual(texts(child), []);
  assert.deepEqual(sent.at(-1), { method: "replay", params: { agent: "s/1", limit: 120 } });
});

test("attaching clears connection.line, marks absent child feeds ended, and preserves user options", () => {
  const { connection, sent, open, attach } = setup();
  app.optionsLoaded = false;
  app.options.timestamps = false;
  open("s");
  const endedChild = open("s/9");
  attach();
  assert.equal(connection.line, null);
  assert.equal(endedChild.feed.ended, true);
  assert.equal(app.optionsLoaded, true);

  app.options.timestamps = true;
  const second = setup();
  second.open("s");
  second.attach();
  assert.equal(app.options.timestamps, true);

  const before = sent.length;
  connection.handle({
    method: "agent_start",
    params: { id: "s/9", parent: "s/0", call: "c9", name: "child", title: "", model: "n", level: null },
  });
  assert.equal(endedChild.feed.ended, false);
  assert.ok(sent.slice(before).some((call) => call.method === "subscribe" && call.params === "s/9"));
});

test("agentless prompts_returned restores text to the focused pane and disconnect stops unsubscribe", () => {
  const { connection, sent, open, attach } = setup();
  const main = open("s");
  attach();
  connection.handle({ method: "prompts_returned", params: { count: 1, text: "returned text" } });
  assert.equal(main.prompt, "returned text");

  connection.handle({ method: "dialog_open", params: { id: 1, agent: "s", questions: [] } });
  assert.equal(connection.dialogs.length, 1);
  connection.disconnect();
  assert.equal(connection.dialogs.length, 0);
  const before = sent.length;
  main.close();
  assert.equal(sent.length, before);
});

test("pane.submit ignores concurrent submits and aborts if the pane switched agents mid-upload", async () => {
  const { sent, open, attach } = setup();
  const pane = open("s");
  attach();
  let finishUpload!: (path: string) => void;
  pane.prompt = "with image";
  pane.attach(new File(["x"], "a.png", { type: "image/png" }), () => new Promise((resolve) => (finishUpload = resolve)));

  const first = pane.submit(false);
  const second = pane.submit(false);
  pane.show("s/1");
  finishUpload("/tmp/a.png");
  await Promise.all([first, second]);
  assert.equal(sent.filter((call) => call.method === "submit").length, 0);
});

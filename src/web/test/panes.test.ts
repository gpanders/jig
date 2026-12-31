import assert from "node:assert/strict";
import { mock, test } from "node:test";
import { linkifyParts } from "../src/links.ts";
import { Connection } from "../src/connection.svelte.ts";
import { Pane } from "../src/pane.svelte.ts";
import type { AgentSnapshot } from "$protocol";
import type { SessionEntry } from "$proxy";
import { ATTACH_ID, Rpc } from "../src/rpc.ts";
import { applyStatus, groupProgramState, markSeen, reconcileStatusUnread, sessionProject, sidebar } from "../src/sidebar/store.svelte.ts";
import { REPLAY_PAGE } from "../src/transcript/model.svelte.ts";
import { readOptions } from "../src/options.ts";
import { app, shortPath } from "../src/state.svelte.ts";
import { showToast, toast } from "../src/toast.svelte.ts";

function setup() {
  const sent: { method: string; params: unknown }[] = [];
  const dones: (((result: unknown, error?: { code: string; message?: string }) => void) | undefined)[] = [];
  const panes: Pane[] = [];
  const host = { panes: () => panes, focused: () => panes[0] };
  const connection = new Connection((method: string, params?: unknown, done?: (result: unknown, error?: { code: string; message?: string }) => void) => {
    sent.push({ method, params });
    dones.push(done);
    return 0;
  }, host);
  connection.connecting = "s";
  const open = (agent: string) => {
    const pane = new Pane(connection, agent);
    panes.push(pane);
    return pane;
  };
  const idle = { calls: 0, active_ms: 0, started_ms: null, ended: null, activity: null, retry: null };
  const attach = (states: AgentSnapshot[] = []) => connection.attached({
    options: {},
    snapshot: {
      session: { id: "s", model: "m", level: null, cwd: "/", models: [], vars: null },
      dialogs: [],
      agents: states.length > 0 ? states : [
        { agent: { id: "s/0", parent: "", call_id: "", name: "main", title: "", model: "m", level: null, cwd: "/" }, state: idle },
        { agent: { id: "s/1", parent: "s/0", call_id: "c1", name: "child", title: "", model: "n", level: "low", cwd: "/" }, state: idle },
      ],
      jobs: [],
      usage: null,
    },
  });
  return { connection, sent, dones, panes, open, attach };
}

test("a pane follows the turn state that the attach result holds for its agent", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  const child = open("s/1");
  attach([
    {
      agent: { id: "s", parent: "", call_id: "", name: "main", title: "", cwd: "/", model: "m", level: null },
      state: { calls: 0, active_ms: 0, started_ms: null, ended: { reason: "failed", time: 3, error: "boom\nmore" }, activity: null, retry: null },
    },
    {
      agent: { id: "s/1", parent: "s", call_id: "c1", name: "child", title: "", cwd: "/", model: "n", level: null },
      state: { calls: 0, active_ms: 0, started_ms: 5, ended: null, activity: { text: "Reading", progress: null }, retry: null },
    },
  ]);
  assert.equal(main.feed.running, false);
  assert.equal(connection.turn("s").failure, "boom");
  assert.equal(child.feed.running, true);
  assert.equal(connection.turn("s/1").started_ms, 5);
  assert.equal(connection.turn("s/1").activity?.text, "Reading");
});

function texts(pane: Pane) {
  return pane.feed.transcript.items.map((item) => ("text" in item ? item.text : item.kind));
}

test("two panes on two agents get their own transcripts", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  const child = open("s/1");
  attach();
  connection.handle({ method: "user_message", params: { text: "to main", time: 1, id: null, queue_ref: null, queued: false, occurrences: [], payloads: [] }, agent: "s" });
  connection.handle({ method: "user_message", params: { text: "to child", time: 2, id: null, queue_ref: null, queued: false, occurrences: [], payloads: [] }, agent: "s/1" });
  connection.handle({ method: "user_message", params: { queue_ref: 1, queued: true, text: "queued", id: null, time: null, occurrences: [], payloads: [] }, agent: "s/1" });
  assert.deepEqual(texts(main), ["to main"]);
  assert.deepEqual(texts(child), ["to child"]);
  assert.deepEqual(main.feed.queued, []);
  assert.deepEqual(child.feed.queued.map((entry) => [entry.ref, entry.params.text]), [[1, "queued"]]);
});

test("a post from another agent shows as a prompt from that agent, and a named post as an aside", () => {
  const { connection, open, attach } = setup();
  const child = open("s/1");
  attach();
  connection.handle({
    method: "post",
    params: { name: "", text: "again", origin: "agent", from_agent: "s", time: 1 },
    agent: "s/1",
  });
  connection.handle({
    method: "post",
    params: { name: "watch.changed", text: "file changed", origin: "extension", from_agent: "", time: 2 },
    agent: "s/1",
  });
  connection.handle({
    method: "post",
    params: { name: "ci.done", text: "green", origin: "agent", from_agent: "s", time: 3 },
    agent: "s/1",
  });
  connection.handle({
    method: "post",
    params: { name: "", text: "external", origin: "client", from_agent: "", time: 4 },
    agent: "s/1",
  });
  const shown = child.feed.transcript.items.map((item) =>
    item.kind === "user" ? `user ${item.from} ${item.text}` : item.kind === "post" ? `post ${item.label}` : item.kind
  );
  assert.deepEqual(shown, ["user s again", "post watch.changed", "post ci.done", "post client"]);
});

test("an unnamed agent post during a streaming reply waits below the reply", () => {
  const { connection, open, attach } = setup();
  const child = open("s/1");
  attach();
  connection.handle({
    method: "agent_updated",
    params: {
      agent: { id: "s/1", parent: "s", title: "child", cwd: "/w", selection: { model: "fake/m", level: "medium" } },
      state: { started_ms: 10, queued: 0 },
    },
  });
  connection.handle({ method: "reply_started", params: { time: 10 }, agent: "s/1" });
  connection.handle({ method: "text_delta", params: "first ", agent: "s/1" });
  connection.handle({
    method: "post",
    params: { name: "", text: "mid-stream", origin: "agent", from_agent: "s", time: 11 },
    agent: "s/1",
  });
  connection.handle({ method: "text_delta", params: "second", agent: "s/1" });
  assert.equal(child.feed.transcript.items.length, 1);
  assert.equal(child.feed.transcript.items[0].kind, "assistant");
  assert.equal(child.feed.transcript.items[0].raw, "first second");
  connection.handle({
    method: "agent_updated",
    params: {
      agent: { id: "s/1", parent: "s", title: "child", cwd: "/w", selection: { model: "fake/m", level: "medium" } },
      state: { started_ms: null, queued: 0, ended: { reason: "completed" } },
    },
  });
  assert.deepEqual(
    child.feed.transcript.items.map((item) =>
      item.kind === "assistant" ? `assistant ${item.raw}` : item.kind === "user" ? `user ${item.from} ${item.text}` : item.kind
    ),
    ["assistant first second", "user s mid-stream"]
  );
});

test("a notice shows in the panes of the agents it lists, or in every pane", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  const child = open("s/1");
  attach();
  connection.handle({ method: "notice", params: { kind: "warning", content: { "text/plain": "careful" }, agents: ["s/1"], alert: null } });
  connection.handle({ method: "notice", params: { kind: "info", content: { "text/plain": "hello" }, agents: [], alert: null } });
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
    method: "agent_updated",
    params: { agent: { id: "s/1", parent: "s/0", call_id: "c1", name: "child", title: "", model: "n", level: "high", cwd: "/" }, state: { started_ms: null, ended: null, activity: null, retry: null, calls: 0, active_ms: 0 } },
  });
  assert.deepEqual(child.feed.selection, { model: "n", level: "high" });
});

test("an agent update sets the agent's run, its activity and how it ended", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  attach();
  const agent = { id: "s", parent: "", call_id: "", name: "main", title: "", cwd: "/", model: "m", level: null };
  connection.handle({
    method: "agent_updated",
    params: { agent, state: { calls: 1, active_ms: 5, started_ms: 5, ended: null, activity: { text: "Reading", progress: null }, retry: null } },
  });
  assert.equal(connection.turn("s").started_ms, 5);
  assert.equal(connection.turn("s").activity?.text, "Reading");
  assert.equal(main.feed.running, true);
  connection.handle({
    method: "agent_updated",
    params: { agent, state: { calls: 1, active_ms: 5, started_ms: null, ended: { reason: "failed", time: 6, error: "boom\nmore" }, activity: null, retry: null } },
  });
  assert.equal(connection.turn("s").activity, null);
  assert.equal(connection.turn("s").failure, "boom");
  assert.equal(main.feed.running, false);
});

test("a removed agent takes its turn and jobs with it", () => {
  const { connection, attach } = setup();
  attach();
  const job = { id: "s/7", agent: "s/1", tool: "bash", label: "sleep", started_ms: 1, status: null };
  connection.handle({ method: "job_started", params: job });
  connection.handle({ method: "agent_removed", params: "s/1" });
  assert.equal(connection.known("s/1"), false);
  assert.equal(connection.turns.has("s/1"), false);
  assert.equal(connection.jobs.size, 0);
});

test("a dialog names the agent that asks when the session has child agents", () => {
  const { connection, attach } = setup();
  attach();
  assert.equal(connection.asker("s/1"), "child");
});

test("a dialog marks only the agent that owns it as waiting", () => {
  const { connection, attach } = setup();
  attach();
  connection.handle({ method: "dialog_opened", params: { id: 1, agent: "", activity: "Pick one", questions: [] } });
  assert.equal(connection.turn("s").waiting, null);
  assert.equal(connection.turn("s/1").waiting, null);

  connection.handle({ method: "dialog_opened", params: { id: 2, agent: "s/1", activity: "Approve plan", questions: [] } });
  assert.equal(connection.turn("s").waiting, null);
  assert.equal(connection.turn("s/1").waiting, "Approve plan");
});

test("the root's messages reach a pane on it under either of its ids", () => {
  const { connection, open, attach } = setup();
  const main = open("s");
  attach();
  connection.handle({ method: "user_message", params: { text: "hi", time: 1, id: null, queue_ref: null, queued: false, occurrences: [], payloads: [] }, agent: "s/0" });
  assert.deepEqual(texts(main), ["hi"]);
});

test("submitting a draft leaves other panes alone even when they share the agent", async () => {
  for (const index of [0, 1, 2]) {
    const { sent, dones, open, attach } = setup();
    const agents = ["s", "s/1", "s/1"];
    const panes = agents.map(open);
    attach();
    const drafts = ["root", "first", "second"];
    panes.forEach((pane, i) => { pane.prompt = drafts[i]; });
    const target = panes[index];
    await target.submit(false);
    assert.deepEqual(sent.filter((call) => call.method === "prompt_send"), [
      { method: "prompt_send", params: { agent: agents[index], text: drafts[index] } },
    ]);
    assert.deepEqual(panes.map((pane) => pane.prompt), drafts.map((text, i) => i === index ? "" : text));
    target.prompt = "next";
    dones.at(-1)?.(undefined, { code: "invalid" });
    drafts[index] += "\n\nnext";
    assert.deepEqual(panes.map((pane) => pane.prompt), drafts);
  }
});

test("a prompt sends its images and shows them in the transcript", async () => {
  const { connection, sent, open, attach } = setup();
  const pane = open("s");
  attach();
  const image = { media_type: "image/png", data: "aGk=" };
  pane.attach(new File(["x"], "shot.png", { type: "image/png" }), async () => image);
  pane.prompt = "see";
  await pane.submit(false);
  assert.deepEqual(sent.at(-1), {
    method: "prompt_send",
    params: { agent: "s", text: "see", attachments: [{ range: null, kind: { image } }] },
  });
  assert.deepEqual(pane.attachments, []);

  connection.handle({
    method: "user_message",
    params: {
      queue_ref: 4,
      queued: true,
      text: "see",
      id: null,
      time: null,
      occurrences: [{ range: null, payload: 0, value: null }],
      payloads: [{ image }],
    },
    agent: "s",
  });
  connection.handle({
    method: "user_message",
    params: { queue_ref: 4, id: 9, time: 1, queued: false, text: null, occurrences: [], payloads: [] },
    agent: "s",
  });
  const shown = pane.feed.transcript.items.at(-1);
  assert.equal(shown?.kind, "user");
  assert.deepEqual(shown?.kind === "user" && shown.images, [image]);
});

test("a queued post moves into the transcript, and a message without content leaves a gap or a placeholder", () => {
  const { connection, open, attach } = setup();
  const pane = open("s");
  attach();
  const post = { queue_ref: 1, queued: true, name: "bg.ended", text: "job 1 ended", origin: "extension" };
  connection.handle({ method: "post", params: post, agent: "s" });
  assert.deepEqual(pane.feed.transcript.items, []);
  connection.handle({ method: "post", params: { queue_ref: 1, id: 5, time: 9 }, agent: "s" });
  connection.handle({ method: "user_message", params: { queue_ref: 2, id: 6, time: 10, queued: false, text: null, occurrences: [], payloads: [] }, agent: "s" });
  connection.handle({ method: "user_message", params: { queue_ref: 3, id: null, time: 11, queued: false, text: null, occurrences: [], payloads: [] }, agent: "s" });
  assert.deepEqual(pane.feed.queued, []);
  const shown = pane.feed.transcript.items.map((item) =>
    item.kind === "post" ? [item.label, item.text] : item.kind === "gap" ? [item.from, item.to] : item.kind);
  assert.deepEqual(shown, [["bg.ended", "job 1 ended"], [6, 6], ["jig", "A message is missing here"]]);
});

test("panes on one agent share one subscription", () => {
  const { sent, open, attach } = setup();
  open("s");
  const first = open("s/1");
  const second = open("s/1");
  attach();
  const target = (params: unknown) => (typeof params === "object" ? (params as { agent: string }).agent : params);
  const calls = (method: string) => sent.filter((call) => call.method === method && target(call.params) === "s/1").length;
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
    ["subscribe", { agent: "s/1" }],
    ["replay", { agent: "s/1", limit: 120 }],
  ]);
});

test("attaching clears connection.line and preserves user options", () => {
  const { connection, open, attach } = setup();
  app.reset();
  open("s");
  attach();
  assert.equal(connection.line, null);

  app.set("timestamps", true);
  const second = setup();
  second.open("s");
  second.attach();
  assert.equal(app.options.timestamps, true);
  app.reset();
});

test("agentless prompts_returned restores text to the focused pane and disconnect stops unsubscribe", () => {
  const { connection, sent, open, attach } = setup();
  const main = open("s");
  attach();
  connection.handle({ method: "prompts_returned", params: { queue_refs: [1], text: "returned text", attachments: [] } });
  assert.equal(main.prompt, "returned text");

  connection.handle({ method: "dialog_opened", params: { id: 1, agent: "s", activity: "Waiting for review", questions: [] } });
  connection.handle({ method: "dialog_opened", params: { id: 2, agent: "s", activity: "Waiting for input", questions: [] } });
  assert.equal(connection.dialogs.length, 2);
  assert.equal(connection.turn("s").waiting, "Waiting for review");
  connection.disconnect();
  assert.equal(connection.dialogs.length, 0);
  const before = sent.length;
  main.close();
  assert.equal(sent.length, before);
});

test("pane.submit ignores concurrent submits and aborts if the pane switched agents while encoding", async () => {
  const { sent, open, attach } = setup();
  const pane = open("s");
  attach();
  let finishEncode!: (image: { media_type: string; data: string }) => void;
  pane.prompt = "with image";
  pane.attach(new File(["x"], "a.png", { type: "image/png" }), () => new Promise((resolve) => (finishEncode = resolve)));

  const first = pane.submit(false);
  const second = pane.submit(false);
  pane.show("s/1");
  finishEncode({ media_type: "image/png", data: "iVBO" });
  await Promise.all([first, second]);
  assert.equal(sent.filter((call) => call.method === "prompt_send").length, 0);
});

test("prompts_returned restores returned images and failed submits keep attachments", async () => {
  const { sent, dones, connection, open, attach } = setup();
  const pane = open("s");
  attach();
  const img = { media_type: "image/png", data: "iVBO" };
  connection.handle({
    method: "prompts_returned",
    params: { queue_refs: [1], text: "", attachments: [{ range: null, kind: { image: img } }] },
  });
  assert.equal(pane.attachments.length, 1);
  assert.deepEqual(pane.attachments[0].image, img);

  pane.prompt = "   ";
  await pane.submit(false);
  const idx = sent.findIndex((c) => c.method === "prompt_send");
  assert.ok(idx >= 0);
  assert.equal((sent[idx].params as { text: string }).text, "");
  // Simulate failed submit; prompt and attachment should be restored.
  dones[idx]?.(undefined, { code: "unsent", message: "HTTP 413" });
  assert.equal(pane.attachments.length, 1);
  assert.deepEqual(pane.attachments[0].image, img);
});

test("connection tracks live state and only unsubscribes agents it subscribed to", () => {
  const { sent, connection, open, attach } = setup();
  const main = open("s");
  assert.equal(connection.live, false);
  attach();
  assert.equal(connection.live, true);

  const ended = open("s/ended");
  assert.equal(sent.some((c) => c.method === "subscribe" && (c.params as { agent: string }).agent === "s/ended"), false);
  assert.equal(sent.some((c) => c.method === "replay" && (c.params as { agent: string }).agent === "s/ended"), true);

  sent.length = 0;
  ended.close();
  assert.deepEqual(sent, []);

  main.close();
  assert.deepEqual(sent, [{ method: "unsubscribe", params: "s" }]);

  connection.disconnect();
  assert.equal(connection.live, false);
});

test("a toast shows until its time ends, and a later toast replaces it", () => {
  mock.timers.enable({ apis: ["setTimeout"] });
  try {
    showToast("info", "one");
    mock.timers.tick(1000);
    showToast("err", "two");
    mock.timers.tick(3999);
    assert.deepEqual({ ...toast.current }, { kind: "err", text: "two" });
    mock.timers.tick(1);
    assert.equal(toast.current, null);
    showToast("info", "three");
    mock.timers.tick(1499);
    assert.equal(toast.current?.text, "three");
    mock.timers.tick(1);
    assert.equal(toast.current, null);
  } finally {
    mock.timers.reset();
  }
});

test("a request that the core has no room for shows a toast, and other errors stay in the transcript", () => {
  mock.timers.enable({ apis: ["setTimeout"] });
  try {
    const { connection, open, attach } = setup();
    const pane = open("s/0");
    attach();
    const notices = () => pane.feed.transcript.items.filter((item) => item.kind === "notice");

    connection.fail("prompt_send", { code: "busy" });
    assert.deepEqual({ ...toast.current }, { kind: "err", text: "The agent is busy; try again" });
    connection.fail("prompt_send", { code: "refused" });
    assert.equal(toast.current?.text, "Too many queued prompts; try again later");
    assert.equal(notices().length, 0);

    connection.fail("agent_update", { code: "unknown_model", message: "no model x" });
    assert.equal(notices().length, 1);
    assert.equal(toast.current?.text, "Too many queued prompts; try again later");
  } finally {
    mock.timers.runAll();
    mock.timers.reset();
  }
});

test("a request without a connection fails as unsent", async () => {
  const notes: string[] = [];
  const rpc = new Rpc(() => false, (method, error) => notes.push(`${method}: ${error.code}`));
  rpc.request("interrupt", {});
  await Promise.resolve();
  assert.deepEqual(notes, ["interrupt: unsent"]);
});

test("Rpc.settle skips reporting when the done callback returns true", () => {
  const notes: string[] = [];
  const rpc = new Rpc(() => true, (method, error) => notes.push(`${method}: ${error.code} ${error.message}`));

  rpc.expectAttach((_, error) => error?.code === "incompatible");
  rpc.settle({ id: ATTACH_ID, error: { code: "incompatible", message: "version mismatch" } });
  assert.deepEqual(notes, []);

  rpc.expectAttach(() => undefined);
  rpc.settle({ id: ATTACH_ID, error: { code: "busy", message: "try again" } });
  assert.deepEqual(notes, ["attach: busy try again"]);
});

test("sessionProject groups by configured session var and falls back to cwd", () => {
  const base: SessionEntry = {
    id: "20260102T030405-01020304",
    cwd: "/work/workspaces/ws1",
    vars: { project: "/work/repo", ticket: "CC-42", count: 3 },
    mtime_ms: 1,
    preview: "",
    title: "",
    locked: false,
    live: null,
    activity: null,
    jobs: 0,
    older_core: false,
  };

  assert.equal(sessionProject(base), "/work/repo");
  assert.equal(sessionProject(base, "ticket"), "CC-42");
  assert.equal(sessionProject(base, "count"), "3");
  assert.equal(sessionProject(base, "missing"), "/work/workspaces/ws1");
  assert.equal(sessionProject(base, ""), "/work/workspaces/ws1");
  assert.equal(sessionProject({ ...base, vars: null }), "/work/workspaces/ws1");

  const valid = readOptions({ group_by: "ticket" });
  assert.equal(valid.given.group_by, "ticket");
  assert.deepEqual(valid.invalid, []);

  const invalid = readOptions({ group_by: 123 });
  assert.deepEqual(invalid.given, {});
  assert.equal(invalid.invalid.length, 1);

  assert.equal(shortPath("/Users/alice/work/repo"), "~/work/repo");
  assert.equal(shortPath("/home/bob"), "~");
  assert.equal(shortPath("/tmp/work"), "/tmp/work");
});

test("linkifyParts and MIME-bundled notices handle markdown, segments, and plain URLs", () => {
  assert.deepEqual(
    linkifyParts("Open https://example.com/auth?a=1&b=2 (or https://docs.example.com/a_(b)). Check README.md."),
    [
      { text: "Open " },
      { text: "https://example.com/auth?a=1&b=2", href: "https://example.com/auth?a=1&b=2" },
      { text: " (or " },
      { text: "https://docs.example.com/a_(b)", href: "https://docs.example.com/a_(b)" },
      { text: "). Check README.md." },
    ],
  );

  const { connection, open } = setup();
  const pane = open("s");
  const md = "MCP server work requires login: [Sign in](https://auth.example.com/authorize?state=1)";
  connection.handle({
    method: "notice",
    params: {
      kind: "info",
      content: { "text/markdown": md },
      agents: [],
      alert: null,
    },
  });
  const notice = pane.feed.transcript.items[0];
  assert.equal(notice.kind, "notice");
  assert.equal(notice.content["text/markdown"], md);
  assert.equal(notice.text, md);
});

test("messages_dropped clears session and agent vars and requests a replay for each feed, and updates merge deltas with agent precedence", () => {
  const { connection, sent, attach, open } = setup();
  open("s");
  attach();
  connection.handle({ method: "vars", params: { branch: "main", phase: "session" } });
  connection.handle({ method: "vars", params: { ticket: "T-1" } });
  assert.deepEqual(connection.session?.vars, { branch: "main", phase: "session", ticket: "T-1" });

  connection.handle({ agent: "s", method: "agent_vars", params: { phase: "root", step: 1 } });
  connection.handle({ agent: "s", method: "agent_vars", params: { step: 2 } });
  assert.deepEqual(connection.feed("s")?.vars, { phase: "root", step: 2 });
  assert.deepEqual(connection.varsFor("s"), { branch: "main", phase: "root", ticket: "T-1", step: 2 });

  connection.handle({ agent: "s", method: "agent_vars", params: { phase: null } });
  assert.deepEqual(connection.feed("s")?.vars, { step: 2 });
  assert.deepEqual(connection.varsFor("s"), { branch: "main", phase: "session", ticket: "T-1", step: 2 });

  connection.handle({ method: "vars", params: { branch: null, ticket: null, phase: null } });
  assert.equal(connection.session?.vars, null);

  const before = sent.length;
  connection.handle({ method: "messages_dropped" });
  assert.deepEqual(sent.slice(before).map(({ method, params }) => [method, params]), [
    ["replay", { agent: "s", limit: REPLAY_PAGE }],
  ]);
  assert.equal(connection.session?.vars, null);
  assert.equal(connection.feed("s")?.vars, null);
  assert.deepEqual(connection.varsFor("s"), {});

  connection.handle({ method: "vars", params: { branch: "next" } });
  assert.deepEqual(connection.session?.vars, { branch: "next" });
});

test("groupProgramState and reconcileStatusUnread track unread replies without showing idle dots", () => {
  const mk = (id: string, live: SessionEntry["live"] = null): SessionEntry => ({
    id,
    cwd: "/work/repo",
    vars: null,
    mtime_ms: 1,
    preview: "",
    title: "",
    locked: live != null,
    live,
    activity: null,
    jobs: 0,
    older_core: false,
  });

  // Idle loaded sessions do not produce a collapsed project dot; unread replies do.
  const entries = [mk("s1", "idle"), mk("s2", null)];
  assert.equal(groupProgramState(entries, { s1: { state: "idle", activity: null, jobs: 0 } }, {}, new Set()), null);
  assert.equal(groupProgramState(entries, { s1: { state: "idle", activity: null, jobs: 0 } }, {}, new Set(["s1"])), "done");
  assert.equal(
    groupProgramState(entries, { s1: { state: "working", activity: "Thinking" } }, {}, new Set(["s2"])),
    "working",
  );
  assert.equal(
    groupProgramState(
      entries,
      { s1: { state: "working", activity: "Thinking" } },
      { s2: { state: "blocked", activity: "Confirm" } },
      new Set(["s1"]),
    ),
    "blocked",
  );

  // Polling status marks working->idle transitions unread unless the session is visible, and clears on working/error.
  const unread = new Set<string>();
  reconcileStatusUnread(
    { s1: { state: "working", activity: "Run" }, s2: { state: "working", activity: "Run" } },
    { s1: { state: "idle", activity: null, jobs: 0 }, s2: { state: "idle", activity: null, jobs: 0 } },
    unread,
    (id) => id === "s1",
  );
  assert.deepEqual([...unread], ["s2"]);

  reconcileStatusUnread(
    { s2: { state: "idle", activity: null, jobs: 0 } },
    { s2: { state: "working", activity: "Again" } },
    unread,
    () => false,
  );
  assert.deepEqual([...unread], []);
});

test("a turn that finishes in view stays read when its status arrives later", (t) => {
  Object.assign(globalThis, { document: { hidden: false } });
  t.after(() => Reflect.deleteProperty(globalThis, "document"));
  const working = { s9: { state: "working" as const, activity: "Run" } };
  const idle = { s9: { state: "idle" as const, activity: null, jobs: 0 } };

  applyStatus(working);
  markSeen("s9");
  applyStatus(idle);
  assert.equal(sidebar.unread.has("s9"), false);

  applyStatus(working);
  applyStatus(idle);
  assert.equal(sidebar.unread.has("s9"), true);
  applyStatus({});
  sidebar.unread.clear();
});

test("a second attach keeps the device's options, updates those of init.lua, and splits chat vs transcription models", () => {
  const { connection } = setup();
  const prevGiven = app.given;
  try {
    connection.attached({
      options: { timestamps: false, icons: { bash: "<svg/>" } },
      snapshot: {
        session: {
          id: "s",
          model: "openai/gpt-5",
          level: null,
          cwd: "/",
          models: [
            { name: "openai/gpt-5", kind: "chat", levels: [], cost: null },
            { name: "openai/gpt-4o-transcribe", kind: "transcription", levels: [], cost: null },
          ],
          vars: null,
        },
        dialogs: [],
        agents: [],
        jobs: [],
        usage: null,
      },
    });
    assert.deepEqual(connection.chatModels.map((m) => m.name), ["openai/gpt-5"]);
    assert.equal(connection.canTranscribe, false);
    connection.models = connection.models.map((model) => ({ ...model, default: model.kind === "transcription" }));
    assert.equal(connection.canTranscribe, true);
    assert.equal(app.options.timestamps, false);
    assert.deepEqual(app.options.icons, { bash: "<svg/>" });

    app.set("timestamps", true);

    connection.attached({
      options: { timestamps: false, divider: 60, icons: { read: "<svg id='r'/>" } },
      snapshot: {
        session: { id: "s", model: "openai/gpt-5", level: null, cwd: "/", models: [], vars: null },
        dialogs: [],
        agents: [],
        jobs: [],
        usage: null,
      },
    });
    assert.equal(app.options.timestamps, true);
    assert.equal(app.options.divider, 60);
    assert.deepEqual(app.options.icons, { read: "<svg id='r'/>" });
  } finally {
    app.given = prevGiven;
    app.reset();
  }
});

test("panes track attachment providers, undo/redo, recall, failed submits, and cross-pane isolation", async () => {
  mock.timers.enable({ apis: ["setTimeout"] });
  try {
    const { connection, sent, dones, open, attach } = setup();
    const paneA = open("s");
    const paneB = open("s/1");
    attach();

    connection.handle({
      method: "attachment_providers",
      params: [
        { name: "file", prefix: "@", description: "Files", icon: "file", can_complete: true, can_resolve: true },
      ],
    });
    paneA.setPrompt("@main.ts");
    paneA.syncCompletion(8);
    const completeCall = sent.find((item) => item.method === "action_run");
    assert.ok(completeCall);
    assert.equal(paneB.completion, null);

    const completeIdx = sent.indexOf(completeCall);
    dones[completeIdx]?.({
      items: [{ value: "main.ts", label: "main.ts", description: null, icon: "file" }],
      separators: ["/"],
      incomplete: false,
    });
    assert.equal(paneA.completion?.items.length, 1);
    const accepted = paneA.acceptCompletion();
    assert.equal(accepted?.text, "@main.ts");
    assert.equal(paneA.annotations.length, 1);
    assert.equal(paneA.annotations[0].value, "main.ts");

    assert.equal(paneA.undo(), "@main.ts");
    assert.equal(paneA.annotations.length, 0);
    assert.equal(paneA.redo(), "@main.ts");
    assert.equal(paneA.annotations.length, 1);

    connection.handle({ method: "attachment_providers", params: [] });
    assert.equal(paneA.annotations[0].available, false);
    const beforeBlocked = sent.filter((item) => item.method === "prompt_send").length;
    await paneA.submit(false);
    assert.equal(sent.filter((item) => item.method === "prompt_send").length, beforeBlocked);
    assert.equal(paneA.prompt, "@main.ts");

    connection.handle({
      method: "attachment_providers",
      params: [
        { name: "file", prefix: "@", description: "Files", icon: "file", can_complete: true, can_resolve: true },
      ],
    });
    assert.equal(paneA.annotations[0].available, true);
    await paneA.submit(false);
    const sendIdx = sent.findLastIndex((item) => item.method === "prompt_send");
    assert.ok(sendIdx >= 0);

    paneA.setPrompt("newer");
    dones[sendIdx]?.(undefined, { code: "action_failed", message: "missing" });
    assert.equal(paneA.prompt, "@main.ts\n\nnewer");
    assert.equal(paneA.annotations.length, 1);
    assert.deepEqual(paneA.annotations[0].range, { start: 0, end: 8 });

    paneB.restore("check @b.ts", [
      { range: { start: 6, end: 11 }, kind: { reference: { provider: "file", value: "b.ts" } } },
    ]);
    assert.equal(paneB.annotations.length, 1);
    assert.equal(paneB.annotations[0].value, "b.ts");

    paneA.syncCompletion(1);
    connection.disconnect();
    assert.equal(paneA.completion, null);
  } finally {
    mock.timers.runAll();
    mock.timers.reset();
  }
});

test("switching agents in a pane isolates and restores drafts, attachments, and undo history", () => {
  const { open, attach } = setup();
  const pane = open("s");
  attach();
  pane.setPrompt("initial");
  pane.setPrompt("for root @a.ts");
  pane.annotations = [
    { range: { start: 9, end: 14 }, provider: "file", value: "a.ts", available: true },
  ];
  pane.attach(new File(["x"], "shot.png", { type: "image/png" }), async () => ({ media_type: "image/png", data: "aGk=" }));

  pane.show("s/1");
  assert.equal(pane.prompt, "");
  assert.deepEqual(pane.annotations, []);
  assert.deepEqual(pane.attachments, []);
  assert.equal(pane.undo(), null);

  pane.setPrompt("for child");
  pane.showSurface("board");
  assert.equal(pane.prompt, "");

  pane.show("s");
  assert.equal(pane.prompt, "for root @a.ts");
  assert.equal(pane.annotations.length, 1);
  assert.equal(pane.attachments.length, 1);
  assert.equal(pane.undo(), "initial");

  pane.show("s/1");
  assert.equal(pane.prompt, "for child");
  pane.setPrompt("");
  pane.show("s");
  pane.show("s/1");
  assert.equal(pane.prompt, "");

  // Discarding a draft on an empty-agent pane revokes its preview blob URLs.
  const revoked: string[] = [];
  const origRevoke = URL.revokeObjectURL;
  const origCreate = URL.createObjectURL;
  let seq = 0;
  URL.createObjectURL = () => `blob:test-${++seq}`;
  URL.revokeObjectURL = (url: string) => { revoked.push(url); };
  try {
    pane.show("");
    pane.attach(new File(["y"], "orphan.png", { type: "image/png" }), async () => ({ media_type: "image/png", data: "aGk=" }));
    assert.equal(pane.attachments.length, 1);
    pane.show("s");
    assert.deepEqual(revoked, ["blob:test-1"]);
  } finally {
    URL.createObjectURL = origCreate;
    URL.revokeObjectURL = origRevoke;
  }
  pane.close();
});

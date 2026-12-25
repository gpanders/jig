import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { Connection } from "../src/connection.svelte.ts";
import { Pane } from "../src/pane.svelte.ts";
import { app } from "../src/state.svelte.ts";

interface Sent {
  title: string;
  body: string;
  tag?: string;
  onclick?: (() => void) | null;
  closed: boolean;
}

const originalNotification = (globalThis as Record<string, unknown>).Notification;
const originalDocument = (globalThis as Record<string, unknown>).document;
const originalWindow = (globalThis as Record<string, unknown>).window;

function installFakeNotification(permission: NotificationPermission = "granted") {
  const sent: Sent[] = [];
  class FakeNotification {
    static permission: NotificationPermission = permission;
    static async requestPermission(): Promise<NotificationPermission> {
      return FakeNotification.permission;
    }
    record: Sent;
    constructor(title: string, opts?: NotificationOptions) {
      this.record = { title, body: opts?.body ?? "", tag: opts?.tag, onclick: null, closed: false };
      sent.push(this.record);
    }
    get onclick(): (() => void) | null {
      return this.record.onclick ?? null;
    }
    set onclick(fn: (() => void) | null) {
      this.record.onclick = fn;
    }
    close() {
      this.record.closed = true;
    }
  }
  (globalThis as Record<string, unknown>).Notification = FakeNotification;
  return sent;
}

function setHidden(hidden: boolean) {
  (globalThis as Record<string, unknown>).document = { hidden };
}

afterEach(() => {
  app.look.notifications = true;
  app.look.notify = { waiting: true, failed: true, finished: false, alert: true };
  if (originalNotification === undefined) delete (globalThis as Record<string, unknown>).Notification;
  else (globalThis as Record<string, unknown>).Notification = originalNotification;
  if (originalDocument === undefined) delete (globalThis as Record<string, unknown>).document;
  else (globalThis as Record<string, unknown>).document = originalDocument;
  if (originalWindow === undefined) delete (globalThis as Record<string, unknown>).window;
  else (globalThis as Record<string, unknown>).window = originalWindow;
});

test("notice with alert sends a browser notification and empty content skips the transcript", () => {
  const sent = installFakeNotification("granted");
  setHidden(false);
  let focusedPane: Pane | null = null;
  let windowFocused = false;
  (globalThis as Record<string, unknown>).window = { focus: () => { windowFocused = true; } };

  const panes: Pane[] = [];
  const conn = new Connection(() => Promise.resolve(null), {
    panes: () => panes,
    focused: () => panes[0],
    focusPane: (pane) => { focusedPane = pane; },
  });
  const pane = new Pane(conn, "s1");
  panes.push(pane);

  conn.handle({
    method: "notice",
    params: { kind: "info", content: {}, agents: [], alert: { title: "Build", body: "Ready for review" } },
  });

  assert.equal(pane.feed.transcript.items.length, 0);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].title, "Build");
  assert.equal(sent[0].body, "Ready for review");
  sent[0].onclick?.();
  assert.equal(windowFocused, true);
  assert.equal(focusedPane, pane);
  assert.equal(sent[0].closed, true);

  conn.handle({
    method: "notice",
    params: {
      kind: "warning",
      content: { "text/plain": "Line in transcript" },
      agents: [],
      alert: { title: null, body: "Alert body" },
    },
  });
  assert.equal(pane.feed.transcript.items.length, 1);
  assert.equal(sent.length, 2);
  assert.equal(sent[1].title, "Jig");
  assert.equal(sent[1].body, "Alert body");
});

test("a hidden page sends browser notifications for the events that are turned on", () => {
  const sent = installFakeNotification("granted");
  const panes: Pane[] = [];
  const conn = new Connection(() => Promise.resolve(null), {
    panes: () => panes,
    focused: () => panes[0],
  });
  const pane = new Pane(conn, "s1");
  panes.push(pane);
  conn.handle({
    method: "agent_started",
    params: {
      agent: { id: "s1", parent: "", call_id: "", name: "default", title: "Fix deploy", cwd: "/repo", model: "m", level: null },
      state: { started_ms: 1000, ended: null, activity: null, retry: null, calls: 0, active_ms: 0 },
    },
  });

  setHidden(false);
  conn.handle({
    method: "dialog_opened",
    params: { id: 1, agent: "s1", activity: "Need approval", questions: [] },
  });
  assert.equal(sent.length, 0);

  setHidden(true);
  conn.handle({
    method: "dialog_opened",
    params: { id: 2, agent: "s1", activity: "Approve deploy", questions: [] },
  });
  assert.equal(sent.length, 1);
  assert.equal(sent[0].title, "Fix deploy");
  assert.equal(sent[0].body, "Approve deploy");

  conn.connecting = "s1";
  conn.handle({
    method: "dialog_opened",
    params: { id: 3, agent: "", activity: "Pick one", questions: [] },
  });
  assert.equal(sent[1].title, "Fix deploy");
  sent.pop();

  const run = (started_ms: number | null, reason: "completed" | "failed" = "completed") => conn.handle({
    method: "agent_updated",
    params: {
      agent: { id: "s1", parent: "", call_id: "", name: "default", title: "Fix deploy", cwd: "/repo", model: "m", level: null },
      state: { started_ms, ended: started_ms ? null : { reason, time: 2000, error: "" }, activity: null, retry: null, calls: 0, active_ms: 0 },
    },
  });
  run(null);
  assert.equal(sent.length, 1, "a finished run is off by default");
  app.look.notify.finished = true;
  run(3000);
  run(null);
  assert.equal(sent.length, 2);
  assert.equal(sent[1].title, "Fix deploy");
  assert.equal(sent[1].body, "Finished");

  app.look.notify = { waiting: false, failed: false, finished: false, alert: false };
  run(4000);
  run(null, "failed");
  conn.handle({ method: "dialog_opened", params: { id: 4, agent: "s1", activity: "Approve deploy", questions: [] } });
  conn.handle({ method: "notice", params: { kind: "info", content: {}, agents: [], alert: { title: "Off", body: "Ignored" } } });
  assert.equal(sent.length, 2);
  app.look.notify.alert = true;

  app.look.notifications = false;
  conn.handle({
    method: "notice",
    params: { kind: "info", content: {}, agents: [], alert: { title: "Muted", body: "Ignored" } },
  });
  assert.equal(sent.length, 2);
});

import assert from "node:assert/strict";
import { afterEach, beforeEach, test } from "node:test";
import { push, setNotify, setPush, setPushDetails, startPush } from "../src/push.svelte.ts";
import { app } from "../src/state.svelte.ts";

const names = ["location", "pushManager", "fetch"] as const;
const originals = new Map<string, PropertyDescriptor | undefined>();
const set = (name: string, value: unknown) =>
  Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });

const KEY = "AQID";
let requests: { path: string; body: Record<string, unknown> | null }[];
let subscription: Record<string, unknown> | null;
let serverUp: boolean;

function subscribed(key: string) {
  const bytes = (...values: number[]) => new Uint8Array(values).buffer;
  subscription = {
    endpoint: "https://push.example/one",
    options: { applicationServerKey: Uint8Array.from(atob(key), (char) => char.charCodeAt(0)).buffer },
    getKey: (name: string) => (name === "auth" ? bytes(251, 255) : bytes(4, 5, 6)),
    unsubscribe: async () => {
      subscription = null;
      return true;
    },
  };
  return subscription;
}

beforeEach(() => {
  for (const name of names) originals.set(name, Object.getOwnPropertyDescriptor(globalThis, name));
  requests = [];
  subscription = null;
  serverUp = true;
  Object.assign(push, { key: null, on: false, details: true, error: "" });
  set("location", { protocol: "https:", origin: "https://jig.example", pathname: "/", search: "?token=t" });
  set("pushManager", {
    getSubscription: async () => subscription,
    subscribe: async (options: { applicationServerKey: string }) => subscribed(options.applicationServerKey),
  });
  set("fetch", async (url: string, init?: { body: string }) => {
    requests.push({ path: url.split("?")[0], body: init ? JSON.parse(init.body) : null });
    if (init) return { ok: serverUp };
    return { ok: true, json: async () => ({ key: KEY }) };
  });
});

afterEach(() => {
  for (const name of names) {
    const original = originals.get(name);
    if (original) Object.defineProperty(globalThis, name, original);
    else delete (globalThis as Record<string, unknown>)[name];
  }
  app.look.notifications = true;
  app.look.notify = { waiting: true, failed: true, finished: false, alert: true };
});

const registration = (details: boolean, finished = false) => ({
  path: "/push",
  body: { endpoint: "https://push.example/one", p256dh: "BAUG", auth: "-_8", page: "https://jig.example/?token=t", details, events: { waiting: true, failed: true, finished, alert: true } },
});

test("push notifications register the browser, hide details, and unregister", async () => {
  await startPush();
  assert.equal(push.key, KEY);
  assert.equal(push.on, false);
  await setPush(true);
  assert.equal(push.on, true);
  await setPushDetails(false);
  await setPush(false);
  assert.equal(push.on, false);
  assert.equal(subscription, null);
  assert.deepEqual(requests, [
    { path: "/push", body: null },
    registration(true),
    registration(false),
    { path: "/push/remove", body: { endpoint: "https://push.example/one" } },
  ]);
});

test("a change to the events registers a subscribed browser again", async () => {
  await startPush();
  await setNotify("finished", true);
  assert.equal(app.look.notify.finished, true);
  assert.equal(requests.length, 1);
  await setPush(true);
  await setNotify("finished", false);
  assert.deepEqual(requests.slice(1), [registration(true, true), registration(true)]);
});

test("a page with a subscription registers it again", async () => {
  subscribed(KEY);
  await startPush();
  assert.equal(push.on, true);
  assert.deepEqual(requests[1], registration(true));
});

test("a subscription for another server key is removed", async () => {
  subscribed("BBBB");
  await startPush();
  assert.equal(push.on, false);
  assert.equal(subscription, null);
});

test("push notifications stay off when the server does not accept the subscription", async () => {
  await startPush();
  serverUp = false;
  await setPush(true);
  assert.equal(push.on, false);
  assert.equal(subscription, null);
  assert.equal(push.error, "Cannot reach jig");
});

test("a page without https or a push manager does not offer push notifications", async () => {
  set("location", { protocol: "http:" });
  await startPush();
  set("location", { protocol: "https:" });
  set("pushManager", undefined);
  await startPush();
  assert.equal(push.key, null);
  assert.deepEqual(requests, []);
});

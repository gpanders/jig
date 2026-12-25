//! Push notifications that `jig web` sends when no page is open.
import { app, token, type NotifyEvent } from "./state.svelte.ts";

const DETAILS_KEY = "jig.web.pushDetails";

/** `key` is null until the server's key is loaded, or while the server has push notifications off. */
export const push = $state({ key: null as string | null, on: false, details: loadDetails(), error: "" });

function loadDetails(): boolean {
  try {
    return localStorage.getItem(DETAILS_KEY) !== "false";
  } catch {
    return true;
  }
}

/** The page's push manager. Only browsers with Declarative Web Push have one outside a service worker. */
function manager(): PushManager | null {
  if (globalThis.location?.protocol !== "https:") return null;
  return (globalThis as { pushManager?: PushManager }).pushManager ?? null;
}

function post(path: string, body: unknown): Promise<Response | null> {
  return fetch(`${path}?token=${encodeURIComponent(token)}`, { method: "POST", body: JSON.stringify(body) })
    .catch(() => null);
}

function encode(buffer: ArrayBuffer | null): string {
  const text = String.fromCharCode(...new Uint8Array(buffer ?? new ArrayBuffer(0)));
  return btoa(text).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

async function register(subscription: PushSubscription): Promise<boolean> {
  const response = await post("/push", {
    endpoint: subscription.endpoint,
    p256dh: encode(subscription.getKey("p256dh")),
    auth: encode(subscription.getKey("auth")),
    page: `${location.origin}${location.pathname}${location.search}`,
    details: push.details,
    events: app.look.notify,
  });
  return response?.ok ?? false;
}

/** Loads the server's key and registers the browser's subscription again, in case the page's URL changed. */
export async function startPush() {
  const pushes = manager();
  if (!pushes) return;
  const response = await fetch(`/push?token=${encodeURIComponent(token)}`).catch(() => null);
  if (!response?.ok) return;
  push.key = (await response.json()).key;
  const subscription = await pushes.getSubscription();
  if (!subscription) return;
  if (encode(subscription.options.applicationServerKey) !== push.key) {
    await subscription.unsubscribe();
    return;
  }
  push.on = await register(subscription);
}

/** Turns push notifications on or off. Call it from a click, because the browser may ask for permission. */
export async function setPush(on: boolean) {
  const pushes = manager();
  if (!pushes || !push.key) return;
  push.error = "";
  try {
    if (on) {
      const subscription = await pushes.subscribe({ userVisibleOnly: true, applicationServerKey: push.key });
      push.on = await register(subscription);
      if (!push.on) {
        await subscription.unsubscribe();
        push.error = "Cannot reach jig";
      }
    } else {
      const subscription = await pushes.getSubscription();
      if (subscription) {
        await post("/push/remove", { endpoint: subscription.endpoint });
        await subscription.unsubscribe();
      }
      push.on = false;
      setBadge(0);
    }
    app.look.notifications = push.on;
  } catch (error) {
    push.on = false;
    push.error = (error as Error).name === "NotAllowedError" ? "Blocked in system settings" : "Cannot turn on notifications";
  }
}

/** Sets whether notifications show session titles and messages. */
export async function setPushDetails(details: boolean) {
  push.details = details;
  try {
    localStorage.setItem(DETAILS_KEY, String(details));
  } catch {}
  await registerAgain();
}

/** Sets whether to send notifications about `event`. */
export async function setNotify(event: NotifyEvent, on: boolean) {
  app.look.notify[event] = on;
  await registerAgain();
}

async function registerAgain() {
  if (!push.on) return;
  push.error = "";
  const subscription = await manager()?.getSubscription();
  if (subscription && !(await register(subscription))) push.error = "Cannot reach jig";
}

/** Shows the number of sessions that need the user on the app's icon. */
export function setBadge(count: number) {
  navigator.setAppBadge?.(count).catch(() => {});
}

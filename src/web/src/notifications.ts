import { app, type NotifyEvent } from "./state.svelte.ts";

export type Permission = "default" | "granted" | "denied";

export function notificationsSupported(): boolean {
  return typeof globalThis !== "undefined" && "Notification" in globalThis;
}

export function notificationPermission(): Permission {
  if (!notificationsSupported()) return "denied";
  return globalThis.Notification.permission;
}

export async function requestNotificationPermission(): Promise<Permission> {
  if (!notificationsSupported()) return "denied";
  try {
    return await globalThis.Notification.requestPermission();
  } catch {
    return notificationPermission();
  }
}

export function isPageHidden(): boolean {
  return typeof document !== "undefined" && document.hidden === true;
}

export function sendBrowserNotification(
  event: NotifyEvent,
  title: string,
  body: string,
  opts?: { tag?: string; onClick?: () => void },
): Notification | null {
  if (!app.look.notifications || !app.look.notify[event]) return null;
  if (!notificationsSupported() || globalThis.Notification.permission !== "granted") return null;
  const trimmed = body.trim();
  if (!trimmed) return null;
  try {
    const notification = new globalThis.Notification(title.trim() || "Jig", {
      body: trimmed,
      tag: opts?.tag,
    });
    notification.onclick = () => {
      if (typeof window !== "undefined") window.focus();
      opts?.onClick?.();
      notification.close();
    };
    return notification;
  } catch {
    return null;
  }
}

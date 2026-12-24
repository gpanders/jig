//! The screens of the phone layout: the session list, then a session, then its child agents.
//! Each screen is a browser history entry, so the system's back gesture works.
import { flushSync } from "svelte";
import { prefersReducedMotion } from "svelte/motion";
import { sessionOf } from "./ids.ts";
import { listSessions, sidebar } from "./sidebar/store.svelte.ts";
import { small } from "./state.svelte.ts";

function depth(): number | null {
  const value = history.state?.depth;
  return typeof value === "number" ? value : null;
}

/** The depth of the screen that shows. */
let shown = 0;

const bareUrl = () => `${location.pathname}${location.search}`;

/** Whether the session list covers the page. */
export function listShown(): boolean {
  return small.current && sidebar.open;
}

function setList(on: boolean, animate = true) {
  shown = depth() ?? 0;
  const apply = () => {
    flushSync(() => (sidebar.open = on));
    if (on) listSessions();
  };
  if (sidebar.open !== on && animate && !prefersReducedMotion.current && "startViewTransition" in document) {
    document.documentElement.dataset.screen = on ? "back" : "forward";
    document.startViewTransition(apply);
  } else {
    apply();
  }
}

/** Shows the screen of the current history entry. A new page starts on a session if `session` holds, else on the list. */
export function startScreens(session: boolean) {
  if (depth() == null) {
    const url = location.href;
    history.replaceState({ depth: 0 }, "", bareUrl());
    if (session) history.pushState({ depth: 1 }, "", url);
  }
  setList(depth() === 0, false);
}

/** Goes back to the session list, or from it to the focused pane's session. */
export function showList(on: boolean) {
  const at = depth() ?? 0;
  if (!on) {
    if (at === 0) history.pushState({ depth: 1 }, "", bareUrl());
    setList(false);
  } else if (at > 0) {
    history.go(-at);
  } else {
    setList(true);
  }
}

/** Goes back one screen. Returns false if only the session list comes before this screen. */
export function backToAgent(): boolean {
  if ((depth() ?? 0) < 2) return false;
  history.back();
  return true;
}

export function followHistory() {
  addEventListener("popstate", (event) => {
    if (!small.current) return;
    if (depth() == null) history.replaceState({ depth: shown + 1 }, "");
    setList(depth() === 0, !event.hasUAVisualTransition);
  });
}

/** Names `agent` in the URL's fragment. On a phone, a child agent gets a new screen. */
export function showInUrl(agent: string, current: string) {
  if (!agent || agent === current) return;
  const url = `${bareUrl()}#${encodeURIComponent(agent)}`;
  const at = depth();
  const child = agent !== sessionOf(agent) && sessionOf(agent) === sessionOf(current);
  if (small.current && at != null && child) {
    shown = at + 1;
    history.pushState({ depth: shown }, "", url);
  } else {
    history.replaceState(history.state, "", url);
  }
}

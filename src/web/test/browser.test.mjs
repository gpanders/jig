// Drives the built web UI in headless Chrome/Chromium against `jig web` with the
// fake model. Set JIG to the jig executable and CHROMIUM or CHROME to override
// browser auto-detection.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { accessSync, constants, existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join, resolve } from "node:path";
import { after, before, test } from "node:test";

function isExecutable(filePath) {
  try {
    accessSync(filePath, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function findBrowser() {
  const override = process.env.CHROMIUM || process.env.CHROME;
  if (override) return isExecutable(override) ? override : null;
  const candidates = [];
  if (process.platform === "darwin") {
    candidates.push(
      "/Applications/Chromium.app/Contents/MacOS/Chromium",
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
      "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
    );
  }
  const names = ["chromium", "chromium-browser", "google-chrome", "google-chrome-stable"];
  for (const dir of (process.env.PATH ?? "").split(delimiter)) {
    if (!dir) continue;
    for (const name of names) candidates.push(join(dir, name));
  }
  return candidates.find(isExecutable) ?? null;
}

const jig = resolve(process.env.JIG ?? new URL("../../../zig-out/bin/jig", import.meta.url).pathname);
const chromium = findBrowser();
const skip = !existsSync(jig) ? `no jig at ${jig}` : !chromium ? "no Chromium or Chrome executable found" : false;

class Devtools {
  constructor(url) {
    this.socket = new WebSocket(url);
    this.nextId = 1;
    this.calls = new Map();
    this.socket.onmessage = (event) => {
      const message = JSON.parse(event.data);
      const call = this.calls.get(message.id);
      if (!call) return;
      this.calls.delete(message.id);
      if (message.error) call.reject(new Error(message.error.message));
      else call.resolve(message.result);
    };
  }

  open() {
    return new Promise((resolve, reject) => {
      this.socket.onopen = resolve;
      this.socket.onerror = reject;
    });
  }

  send(method, params = {}, sessionId) {
    const id = this.nextId++;
    this.socket.send(JSON.stringify({ id, method, params, sessionId }));
    return new Promise((resolve, reject) => this.calls.set(id, { resolve, reject }));
  }
}

function lineFrom(stream, pattern) {
  return new Promise((resolve, reject) => {
    let text = "";
    const onData = (chunk) => {
      text += chunk;
      const match = text.match(pattern);
      if (match) {
        stream.off("data", onData);
        stream.off("end", onEnd);
        resolve(match[1]);
      }
    };
    const onEnd = () => {
      stream.off("data", onData);
      reject(new Error(`no line matched ${pattern}: ${text}`));
    };
    stream.on("data", onData);
    stream.on("end", onEnd);
  });
}

// Helpers that run in the page. Panes are numbered in page order.
const helpers = `
  window.paneAt = (index) => document.querySelectorAll(".pane")[index];
  window.paneText = (index) => paneAt(index)?.querySelector(".list")?.innerText ?? "";
  window.paneAll = (index) => paneAt(index)?.innerText ?? "";
  window.altClick = (element) => element.dispatchEvent(new MouseEvent("click", { bubbles: true, altKey: true }));
  window.send = (index, text) => {
    const box = paneAt(index).querySelector("textarea");
    box.value = text;
    box.dispatchEvent(new Event("input", { bubbles: true }));
    box.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  };
  window.streams = new Set();
  window.EventSource = class extends window.EventSource {
    constructor(...args) {
      super(...args);
      streams.add(this);
    }
    close() {
      streams.delete(this);
      super.close();
    }
  };
  window.press = (index, label) => {
    const button = [...paneAt(index).querySelectorAll("button")].find((button) => button.title === label);
    button.click();
  };
`;

let root;
let web;
let browser;
let devtools;
let session;
let page;

async function evaluate(expression) {
  const { result, exceptionDetails } = await devtools.send("Runtime.evaluate", {
    expression,
    awaitPromise: true,
    returnByValue: true,
  }, session);
  if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
  return result.value;
}

async function until(expression, timeout = 15000) {
  const deadline = Date.now() + timeout;
  for (;;) {
    const value = await evaluate(expression);
    if (value) return value;
    if (Date.now() > deadline) {
      const shown = await evaluate(`location.href + "\\n" + document.body.innerText`);
      throw new Error(`timed out waiting for ${expression}\n${shown}`);
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
}

async function load() {
  const status = new URL(page);
  status.pathname = "/status";
  await devtools.send("Page.navigate", { url: status.href }, session);
  await until(`location.pathname === "/status"`);
  await evaluate(`sessionStorage.clear()`);
  await devtools.send("Page.navigate", { url: `${page}#new` }, session);
  await until(`typeof paneAt === "function" && paneAt(0)?.querySelector("textarea") && document.body.innerText.includes("Ready")`);
}

before(async () => {
  if (skip) return;
  // macOS limits a socket's path to 104 bytes, which its temporary directory nearly fills.
  root = mkdtempSync(join(process.platform === "darwin" ? "/tmp" : tmpdir(), "jw-"));
  const env = {
    ...process.env,
    HOME: root,
    TMPDIR: root,
    XDG_RUNTIME_DIR: root,
    XDG_STATE_HOME: join(root, "state"),
    XDG_CONFIG_HOME: join(root, "config"),
  };
  web = spawn(jig, ["web", "--port", "0", "--token-file", join(root, "token"), "--", "--no-init", "--model", "fake"], {
    cwd: root,
    env,
    detached: true,
    stdio: ["ignore", "pipe", "ignore"],
  });
  browser = spawn(chromium, [
    "--headless=new",
    "--remote-debugging-port=0",
    `--user-data-dir=${join(root, "chromium")}`,
    "--window-size=1400,1000",
    "--no-first-run",
    "about:blank",
  ], { detached: true, stdio: ["ignore", "ignore", "pipe"] });
  page = await lineFrom(web.stdout, /(http:\/\/127\.0\.0\.1:\d+\/\?token=\S+)/);
  devtools = new Devtools(await lineFrom(browser.stderr, /DevTools listening on (ws:\S+)/));
  await devtools.open();
  const { targetId } = await devtools.send("Target.createTarget", { url: "about:blank" });
  ({ sessionId: session } = await devtools.send("Target.attachToTarget", { targetId, flatten: true }));
  await devtools.send("Page.enable", {}, session);
  await devtools.send("Page.addScriptToEvaluateOnNewDocument", { source: helpers }, session);
});

after(() => {
  devtools?.socket.close();
  for (const child of [browser, web]) {
    try {
      if (child) process.kill(-child.pid, "SIGKILL");
    } catch {}
  }
  if (root) rmSync(root, { recursive: true, force: true });
});

test("a prompt goes to the pane's agent", { skip }, async () => {
  await load();
  await evaluate(`send(0, "ping")`);
  await until(`paneText(0).includes("pong")`);
});

test("a child agent picked in the sidebar shows in the focused pane", { skip }, async () => {
  await load();
  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector(".session.agent")`);
  await evaluate(`document.querySelector(".session.agent").click()`);
  await until(`paneText(0).includes("slow")`);
  assert.ok(!(await evaluate(`paneText(0).includes("starting a child agent")`)));
});

test("each pane's prompt box submits to its own agent", { skip }, async () => {
  await load();
  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector(".session.agent")`);
  await evaluate(`altClick(document.querySelector(".session.agent"))`);
  await until(`document.querySelectorAll(".pane").length === 2 && paneText(1).includes("slow")`);
  await evaluate(`send(1, "to the child")`);
  await evaluate(`send(0, "to the root")`);
  await until(`paneAll(1).includes("to the child") && paneAll(0).includes("to the root")`);
  assert.ok(!(await evaluate(`paneAll(0).includes("to the child")`)));
  assert.ok(!(await evaluate(`paneAll(1).includes("to the root")`)));
});

test("the layout survives a reload", { skip }, async () => {
  await load();
  await until(`document.querySelector(".session-row.current .session")`);
  await evaluate(`altClick(document.querySelector(".session-row.current .session"))`);
  await until(`document.querySelectorAll(".pane").length === 2`);
  await evaluate(`press(1, "Split down")`);
  await until(`document.querySelectorAll(".pane").length === 3`);
  await evaluate(`press(2, "Close pane")`);
  await until(`document.querySelectorAll(".pane").length === 2`);
  await evaluate(`send(1, "ping")`);
  await until(`paneText(1).includes("pong")`);
  const hash = await evaluate(`location.hash`);
  await devtools.send("Page.reload", {}, session);
  await until(`document.querySelectorAll(".pane").length === 2 && paneText(0).includes("pong")`);
  assert.equal(await evaluate(`location.hash`), hash);
  await evaluate(`press(1, "Close pane")`);
  await until(`document.querySelectorAll(".pane").length === 1`);
});

test("panes on two sessions show their own transcripts", { skip }, async () => {
  await load();
  await evaluate(`send(0, "ping")`);
  await until(`paneText(0).includes("pong") && location.hash.length > 1`);
  const id = await evaluate(`decodeURIComponent(location.hash.slice(1))`);
  const first = `document.querySelector(${JSON.stringify(`.session[data-session="${id}"]`)})`;
  await evaluate(`location.hash = "new"`);
  await until(`!paneText(0).includes("pong") && ${first}`);
  await evaluate(`altClick(${first})`);
  await until(`document.querySelectorAll(".pane").length === 2 && paneText(1).includes("pong")`);
  assert.equal(await evaluate(`streams.size`), 2);
  await evaluate(`send(0, "first session")`);
  await evaluate(`send(1, "second session")`);
  await until(`paneAll(0).includes("first session") && paneAll(1).includes("second session")`);
  assert.ok(!(await evaluate(`paneAll(0).includes("second session")`)));
  assert.ok(!(await evaluate(`paneAll(1).includes("first session")`)));
  await evaluate(`press(1, "Close pane")`);
  await until(`document.querySelectorAll(".pane").length === 1 && streams.size === 1`);
});

test("a narrow screen shows only the focused pane", { skip }, async () => {
  await load();
  await until(`document.querySelector(".session-row.current .session")`);
  await evaluate(`altClick(document.querySelector(".session-row.current .session"))`);
  await until(`document.querySelectorAll(".pane").length === 2 && document.querySelector(".pane .header")`);
  await devtools.send("Emulation.setDeviceMetricsOverride", { width: 500, height: 900, deviceScaleFactor: 1, mobile: false }, session);
  try {
    await until(`!document.querySelector(".pane .header")`);
    const shown = `[...document.querySelectorAll(".pane")].filter((pane) => pane.checkVisibility({ visibilityProperty: true })).length`;
    assert.equal(await evaluate(shown), 1);
  } finally {
    await devtools.send("Emulation.clearDeviceMetricsOverride", {}, session);
  }
});

test("the command palette lists Stop while an agent has jobs and hides it when quiescent", { skip }, async () => {
  await load();
  const labels = () =>
    evaluate(`[...document.querySelectorAll('dialog[open] [role="option"] > span:first-child')].map((el) => el.textContent)`);
  const openPalette = async () => {
    await evaluate(`document.querySelector('button[aria-label="Commands"]').click()`);
    await until(`document.querySelector('dialog[open] [role="option"]')`);
  };
  const closePalette = async () => {
    await evaluate(`document.querySelector('dialog[open]')?.close()`);
    await until(`!document.querySelector('dialog[open]')`);
  };

  await openPalette();
  assert.ok(!(await labels()).includes("Stop"));
  await closePalette();

  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector(".session.agent")`);
  await openPalette();
  await until(`[...document.querySelectorAll('dialog[open] [role="option"] > span:first-child')].some((el) => el.textContent === "Stop")`);
  await evaluate(`[...document.querySelectorAll('dialog[open] [role="option"]')].find((el) => el.querySelector("span")?.textContent === "Stop").click()`);
  await until(`!document.querySelector('dialog[open]')`);

  await openPalette();
  await until(`![...document.querySelectorAll('dialog[open] [role="option"] > span:first-child')].some((el) => el.textContent === "Stop")`);
  await closePalette();
});

test("quiescent child agents collapse behind a toggle and open from their spawn tool call", { skip }, async () => {
  await load();
  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector(".session.agent") && document.querySelector(".tool .open-agent")`);

  // Stop the running child so it becomes quiescent.
  await evaluate(`document.querySelector('button[aria-label="Commands"]').click()`);
  await until(`[...document.querySelectorAll('dialog[open] [role="option"] > span:first-child')].some((el) => el.textContent === "Stop")`);
  await evaluate(`[...document.querySelectorAll('dialog[open] [role="option"]')].find((el) => el.querySelector("span")?.textContent === "Stop").click()`);
  await until(`!document.querySelector('dialog[open]')`);

  // Once quiescent, the child folds into the finished toggle rather than cluttering the sidebar.
  await until(`!document.querySelector(".session.agent") && document.querySelector(".finished-toggle")?.textContent?.includes("1 finished")`);

  // Expanding the finished toggle reveals the child agent row.
  await evaluate(`document.querySelector(".finished-toggle").click()`);
  await until(`document.querySelector(".session.agent")`);

  // Collapsing hides it again; clicking the open icon on the spawn tool call still opens the child in a split or pane.
  await evaluate(`document.querySelector(".finished-toggle").click()`);
  await until(`!document.querySelector(".session.agent")`);

  await until(`document.querySelector(".tool .actions .open-agent.icon-button svg")`);
  assert.equal(await evaluate(`document.querySelector(".tool .open-agent").textContent.trim()`), "");
  await evaluate(`altClick(document.querySelector(".tool .open-agent"))`);
  await until(`document.querySelectorAll(".pane").length === 2 && paneText(1).includes("slow")`);
  await evaluate(`press(1, "Close pane")`);
  await until(`document.querySelectorAll(".pane").length === 1`);

  await evaluate(`document.querySelector(".tool .open-agent").click()`);
  await until(`paneText(0).includes("slow") && document.querySelector(".session.agent.current")`);
});

test("tool call and job actions use right-aligned icon buttons", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ sleep 30")`);
  await until(
    `document.querySelector('.tool .actions button[aria-label="Run in background"] svg') && document.querySelector('.tool .actions button[aria-label="Stop"] svg')`,
  );

  // Move the running command into the background using the icon button.
  await evaluate(`document.querySelector('.tool .actions button[aria-label="Run in background"]').click()`);
  await until(
    `document.querySelector('.jobs .job-actions button[aria-label="Open"] svg') && document.querySelector('.jobs .job-actions button[aria-label="Stop"] svg')`,
  );
  assert.equal(await evaluate(`document.querySelector('.jobs .job-actions button[aria-label="Open"]').textContent.trim()`), "");

  // Stop the background job using its icon button.
  await evaluate(`document.querySelector('.jobs .job-actions button[aria-label="Stop"]').click()`);
  await until(`!document.querySelector('.jobs .job')`);
});

test("header and tab bar buttons open splits and tabs", { skip }, async () => {
  await load();
  await until(`document.querySelector('header button[aria-label="Split right"]')`);
  await evaluate(`document.querySelector('header button[aria-label="Split right"]').click()`);
  await until(`document.querySelectorAll(".pane").length === 2`);

  await evaluate(`document.querySelector('header button[aria-label="Split down"]').click()`);
  await until(`document.querySelectorAll(".pane").length === 3`);

  await evaluate(`document.querySelector('header button[aria-label="New tab"]').click()`);
  await until(`document.querySelectorAll('[role="tab"]').length === 2 && document.querySelector('[role="tablist"] button[aria-label="New tab"]')`);

  await evaluate(`document.querySelector('[role="tablist"] button[aria-label="New tab"]').click()`);
  await until(`document.querySelectorAll('[role="tab"]').length === 3`);

  // Clean up extra tabs and panes so later tests start from a single pane.
  await evaluate(`document.querySelector('button[aria-label="Close tab 3"]').click()`);
  await until(`document.querySelectorAll('[role="tab"]').length === 2`);
  await evaluate(`document.querySelector('button[aria-label="Close tab 2"]').click()`);
  await until(`!document.querySelector('[role="tablist"]')`);
  await evaluate(`press(2, "Close pane")`);
  await until(`document.querySelectorAll(".pane").length === 2`);
  await evaluate(`press(1, "Close pane")`);
  await until(`document.querySelectorAll(".pane").length === 1`);
});

test("unloading a loaded session stops its core and allows deleting it", { skip }, async () => {
  await load();
  await evaluate(`send(0, "ping")`);
  await until(`paneText(0).includes("pong") && location.hash.length > 1`);
  const id = await evaluate(`decodeURIComponent(location.hash.slice(1))`);
  const row = `.session-row:has(.session[data-session="${id}"])`;

  await until(`document.querySelector(${JSON.stringify(`${row} .unload-session`)})`);
  assert.equal(await evaluate(`Boolean(document.querySelector(${JSON.stringify(`${row} button[aria-label="Delete session"]`)}))`), false);

  await evaluate(`document.querySelector(${JSON.stringify(`${row} .unload-session`)}).click()`);
  await until(`document.querySelector(${JSON.stringify(`${row} button[aria-label="Delete session"]`)})`);
  assert.equal(await evaluate(`Boolean(document.querySelector(${JSON.stringify(`${row} .unload-session`)}))`), false);

  await evaluate(`document.querySelector(${JSON.stringify(`${row} button[aria-label="Delete session"]`)}).click()`);
  await until(`document.querySelector(".confirm-yes")`);
  await evaluate(`document.querySelector(".confirm-yes").click()`);
  await until(`!document.querySelector(${JSON.stringify(`.session[data-session="${id}"]`)})`);
});

test("session info button opens a dialog with session details", { skip }, async () => {
  await load();
  await evaluate(`send(0, "ping")`);
  await until(`paneText(0).includes("pong") && location.hash.length > 1`);
  const id = await evaluate(`decodeURIComponent(location.hash.slice(1))`);

  await until(`document.querySelector('header button[aria-label="Session info"]')`);
  await evaluate(`document.querySelector('header button[aria-label="Session info"]').click()`);
  await until(`document.querySelector('dialog.session-info[open] .fields')`);
  const text = await evaluate(`document.querySelector('dialog.session-info[open]').textContent`);
  assert.ok(text.includes(id));
  assert.ok(text.includes("fake/fake"));
  assert.ok(text.includes("1 prompts"));
  await evaluate(`document.querySelector('dialog.session-info button[aria-label="Close session info"]').click()`);
  await until(`!document.querySelector('dialog.session-info[open]')`);
});

test("display tool renders an isolated sandboxed iframe with synced theme vars and auto height", { skip }, async () => {
  await load();
  await evaluate(`send(0, "display")`);
  await until(`document.querySelector("details.display[open] iframe.artifact-frame")`);
  await until(`parseInt(document.querySelector("details.display iframe.artifact-frame").style.height, 10) >= 280`);

  const info = await evaluate(`(() => {
    const frame = document.querySelector("details.display iframe.artifact-frame");
    return {
      title: document.querySelector("details.display .display-title")?.textContent?.trim(),
      sandbox: frame.getAttribute("sandbox"),
      height: parseInt(frame.style.height, 10),
      hasBgVar: frame.srcdoc.includes("--bg:"),
      sameOriginBlocked: frame.contentDocument === null,
    };
  })()`);
  assert.equal(info.title, "Demo Card");
  assert.equal(info.sandbox, "allow-scripts");
  assert.ok(info.height >= 280);
  assert.equal(info.hasBgVar, true);
  assert.equal(info.sameOriginBlocked, true);
});

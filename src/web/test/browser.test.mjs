// Drives the built web UI in headless Chrome/Chromium against `jig web` with the
// fake model. Set JIG to the jig executable and CHROMIUM or CHROME to override
// browser auto-detection.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { accessSync, constants, existsSync, mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { createServer, request } from "node:http";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { delimiter, join, resolve } from "node:path";
import { after, before, test } from "node:test";
import { cleanupOf } from "./cleanup.mjs";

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
  window.composer = (index) => paneAt(index).querySelector("textarea");
  window.draft = (index, text) => {
    const box = composer(index);
    box.focus();
    box.value = text;
    box.dispatchEvent(new Event("input", { bubbles: true }));
  };
  window.send = (index, text) => {
    if (text !== undefined) draft(index, text);
    const box = composer(index);
    box.focus();
    box.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  };
  window.tapSend = (text) => {
    draft(0, text);
    setTimeout(() => paneAt(0).querySelector(".send").click());
  };
  window.streams = new Set();
  // Tests set onSend(message, deliver) to hold a request, for which it returns true,
  // and onReceive(message) to read the messages from the server.
  window.WebSocket = class extends WebSocket {
    constructor(url) {
      super(url);
      streams.add(this);
      this.addEventListener("message", ({ data }) => window.onReceive?.(JSON.parse(data)));
      this.addEventListener("close", () => streams.delete(this));
    }
    send(data) {
      const deliver = () => super.send(data);
      if (!window.onSend?.(JSON.parse(data), deliver)) deliver();
    }
    close() {
      streams.delete(this);
      super.close();
    }
  };
  window.searchFor = (text) => {
    const box = document.querySelector("search input");
    box.value = text;
    box.dispatchEvent(new Event("input", { bubbles: true }));
  };
  window.matched = (more = 0) => {
    const range = [...(CSS.highlights.get("search-current") ?? [])][0];
    if (!range) return "";
    const { data = "" } = range.endContainer;
    return data.slice(range.startOffset, range.endOffset + more).trim();
  };
  window.inView = (elements, text) => {
    const view = document.querySelector("#transcript").getBoundingClientRect();
    const rect = [...elements].find((element) => element.innerText.includes(text))?.getBoundingClientRect();
    return rect !== undefined && rect.top >= view.top && rect.top < view.bottom;
  };
  window.press = (index, label) => {
    const button = [...paneAt(index).querySelectorAll("button")].find((button) => button.title === label);
    button.click();
  };
`;

let root;
let cleanup;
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
  await devtools.send("Page.resetNavigationHistory", {}, session);
  await devtools.send("Page.navigate", { url: `${page}#new` }, session);
  await until(`typeof paneAt === "function" && paneAt(0)?.querySelector("textarea") && paneAt(0).querySelector("footer .status")?.textContent.includes("Ready")`);
}

/** Runs `body` with the page at the size of a phone. */
async function onPhone(body) {
  await devtools.send("Emulation.setDeviceMetricsOverride", {
    width: 390, height: 844, deviceScaleFactor: 2, mobile: true,
  }, session);
  await devtools.send("Emulation.setTouchEmulationEnabled", { enabled: true }, session);
  try {
    await body();
  } finally {
    await devtools.send("Emulation.setTouchEmulationEnabled", { enabled: false }, session);
    await devtools.send("Emulation.clearDeviceMetricsOverride", {}, session);
  }
}

/** Moves one finger from `from` to `to`. */
async function swipe(from, to) {
  const touch = (type, point) => devtools.send("Input.dispatchTouchEvent", { type, touchPoints: point ? [point] : [] }, session);
  await touch("touchStart", from);
  for (let step = 1; step <= 8; step++) {
    await touch("touchMove", { x: from.x + ((to.x - from.x) * step) / 8, y: from.y + ((to.y - from.y) * step) / 8 });
  }
  await touch("touchEnd");
}

before(async () => {
  if (skip) return;
  // macOS limits a socket's path to 104 bytes, which its temporary directory nearly fills.
  root = mkdtempSync(join(process.platform === "darwin" ? "/tmp" : tmpdir(), "jw-"));
  cleanup = cleanupOf(root);
  const configDir = join(root, "config", "jig");
  mkdirSync(configDir, { recursive: true });
  mkdirSync(join(root, "sub"), { recursive: true });
  writeFileSync(join(root, "sub", "nested.txt"), "nested content\n");
  writeFileSync(join(root, "my café file.txt"), "café content\n");
  writeFileSync(join(root, "big.txt"), Array.from({ length: 2005 }, (_, i) => String(i + 1)).join("\n") + "\n");
  writeFileSync(
    join(configDir, "init.lua"),
    [
      "jig.attachment {",
      '  name = "task",',
      '  prefix = "#",',
      '  description = "Tasks",',
      '  icon = "file",',
      "  complete = function(_, query)",
      '    if query:match("^jig%-ui/") then',
      "      return {",
      '        items = { { value = "jig-ui/T-210", label = "T-210", description = "Spec", icon = "file" }, "jig-ui/log" },',
      '        separators = { "/" },',
      "      }",
      "    end",
      '    return { items = { "jig-ui/", { value = "notes/", label = "notes/", description = "Notes" } }, separators = { "/" } }',
      "  end,",
      "  resolve = function(_, value)",
      '    if value == "jig-ui/log" then',
      '      return { content = string.rep("source\\n", 32), presentation = { body = { { layout = "tabs", parts = {',
      '        { title = "Preview", bundle = { ["text/plain"] = "short" } },',
      '        { title = "Log", bundle = { ["text/plain"] = string.rep("line\\n", 60) } },',
      "      } } } } }",
      "    end",
      "    return {",
      '      content = "Task " .. value,',
      '      presentation = {',
      '      summary = "Summary " .. value,',
      '      body = { { bundle = { ["text/plain"] = "Body " .. value .. string.rep("\\nrow", 40) } } },',
      "    } }",
      "  end,",
      "}",
      "jig.tool {",
      '  name = "question",',
      '  description = "Ask a test question",',
      '  parameters = { type = "object", properties = {} },',
      "  advance = function()",
      '    if jig.store.get("input_render_result") then return "ok" end',
      "    local answer = jig.ui.dialog({ items = { {",
      '      header = "Choice",',
      '      text = "Pick a side?",',
      '      options = { { label = "Left" }, { label = "Right" } },',
      "    } } }):wait()",
      '    return answer and answer[1] or "cancelled"',
      "  end,",
      "  renderresult = function()",
      '    if not jig.store.get("input_render_result") then return nil end',
      '    return "Input card", { { bundle = {',
      '      ["application/vnd.jig.input+json"] = { action = "surface.echo", placeholder = "Transcript ask...", label = "Go", args = { source = "transcript" } },',
      "    } } }",
      "  end,",
      "}",
      "local secret_called = false",
      "jig.action {",
      '  name = "surface.echo",',
      '  label = "Surface echo",',
      "  execute = function(ctx, args)",
      "    return { ok = true, echoed = args, agent = ctx.agent and ctx.agent.id or nil }",
      "  end,",
      "}",
      "jig.action {",
      '  name = "surface.secret",',
      '  label = "Surface secret",',
      "  execute = function()",
      "    secret_called = true",
      "    return { secret = true }",
      "  end,",
      "}",
      "jig.action {",
      '  name = "surface.secret_check",',
      '  label = "Surface secret check",',
      "  execute = function()",
      "    return { secret_called = secret_called }",
      "  end,",
      "}",
      "jig.action {",
      '  name = "test.greet",',
      '  label = "Greet",',
      '  params = { { name = "who", label = "Who", required = true } },',
      "  execute = function(_, args)",
      '    jig.notify("Hello " .. args.who .. (args.mark or ""))',
      "  end,",
      "}",
      "jig.converter {",
      '  from = { lang = "boxes" },',
      '  to = "image/svg+xml",',
      "  convert = function(_, input)",
      '    if input.data:find("none") then return nil end',
      '    local fill = input.options.roles.normal',
      `    return '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="40"><title>' .. fill .. '</title><script>parent.hacked = true</script><rect width="120" height="40" fill="' .. fill .. '"/></svg>'`,
      "  end,",
      "}",
      "jig.converter {",
      '  from = { lang = "page" },',
      '  to = "text/html",',
      `  convert = function() return '<div style="height:234px">page</div><script>try { parent.hacked = true } catch {}</script>' end,`,
      "}",
      'jig.on("ui_attach", function(_, event)',
      '  if event.name ~= "web" then return end',
      "  local keys = event.options.keys",
      '  table.insert(keys, { key = "ctrl+alt+g", action = "test.greet", args = { who = "Ada" } })',
      '  table.insert(keys, { key = "ctrl+alt+h", action = "test.greet", args = { mark = "!" } })',
      "end)",
      "jig.action {",
      '  name = "surface.fail",',
      '  label = "Surface fail",',
      "  execute = function()",
      '    error("input rejected")',
      "  end,",
      "}",
      "",
    ].join("\n"),
  );
  const env = {
    ...process.env,
    HOME: root,
    TMPDIR: root,
    XDG_RUNTIME_DIR: root,
    XDG_STATE_HOME: join(root, "state"),
    XDG_CONFIG_HOME: join(root, "config"),
  };
  web = cleanup.own(spawn(jig, ["web", "--port", "0", "--token-file", join(root, "token"), "--", "--model", "fake"], {
    cwd: root,
    env,
    detached: true,
    stdio: ["ignore", "pipe", "ignore"],
  }));
  browser = cleanup.own(spawn(chromium, [
    "--headless=new",
    "--remote-debugging-port=0",
    `--user-data-dir=${join(root, "chromium")}`,
    "--window-size=1400,1000",
    "--no-first-run",
    "about:blank",
  ], { detached: true, stdio: ["ignore", "ignore", "pipe"] }));
  page = await lineFrom(web.stdout, /(http:\/\/127\.0\.0\.1:\d+\/\?token=\S+)/);
  devtools = new Devtools(await lineFrom(browser.stderr, /DevTools listening on (ws:\S+)/));
  await devtools.open();
  const { targetId } = await devtools.send("Target.createTarget", { url: "about:blank" });
  ({ sessionId: session } = await devtools.send("Target.attachToTarget", { targetId, flatten: true }));
  await devtools.send("Page.enable", {}, session);
  await devtools.send("Page.addScriptToEvaluateOnNewDocument", { source: helpers }, session);
});

after(async () => {
  devtools?.socket.close();
  await cleanup?.run();
});

test("a prompt goes to the pane's agent", { skip }, async () => {
  await load();
  await evaluate(`send(0, "ping")`);
  await until(`paneText(0).includes("pong")`);
  assert.equal(await evaluate(`document.querySelector(".meta button[title='Compact the conversation']")`), null);
});

test("a connected page gets the status of a running session without requests", { skip }, async () => {
  await load();
  await evaluate(`performance.clearResourceTimings()`);
  await evaluate(`send(0, "sleep")`);
  await until(`Number.parseInt(document.querySelector(".tool .elapsed")?.textContent.replace("·", "")) >= 3`);
  assert.deepEqual(await evaluate(`[...new Set(document.querySelector(".tool .mark").getAnimations({ subtree: true })
    .flatMap((animation) => animation.effect.getKeyframes())
    .flatMap((frame) => Object.keys(frame).filter((key) => !["offset", "computedOffset", "easing", "composite"].includes(key))))]`), ["transform"]);
  await until(`document.querySelector(".session .live.working")`);
  assert.deepEqual(await evaluate(`document.querySelector(".session .live.working").getAnimations()
    .flatMap((animation) => animation.effect.getKeyframes().map((frame) => frame.opacity))`), ["1", "0.35", "1"]);
  const requests = await evaluate(`performance.getEntriesByType("resource").filter((entry) => entry.name.includes("/status")).length`);
  assert.equal(requests, 0);
});

test("a child agent picked in the sidebar shows in the focused pane", { skip }, async () => {
  await load();
  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector(".session.agent")`);
  await evaluate(`document.querySelector(".session.agent").click()`);
  await until(`paneAt(0)?.querySelector(".agent-message")`);
  assert.ok(!(await evaluate(`paneText(0).includes("starting a child agent")`)));
});

test("a tap in a pane's transcript focuses the pane", { skip }, async () => {
  await load();
  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector(".session.agent")`);
  await evaluate(`altClick(document.querySelector(".session.agent"))`);
  await until(`document.querySelectorAll(".pane").length === 2 && paneAt(1)?.querySelector(".agent-message")`);
  const focused = (index) => `paneAt(${index}).querySelector(".header.focused")`;
  await devtools.send("Emulation.setTouchEmulationEnabled", { enabled: true }, session);
  try {
    for (const index of [0, 1, 0]) {
      const point = await evaluate(`(() => {
        const box = paneAt(${index}).querySelector("main").getBoundingClientRect();
        return { x: box.x + box.width / 2, y: box.bottom - 20 };
      })()`);
      await devtools.send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [point] }, session);
      await devtools.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] }, session);
      await until(focused(index));
    }
  } finally {
    await devtools.send("Emulation.setTouchEmulationEnabled", { enabled: false }, session);
  }
});

test("each pane's prompt box submits to its own agent", { skip }, async () => {
  await load();
  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector(".session.agent")`);
  await evaluate(`altClick(document.querySelector(".session.agent"))`);
  await until(`document.querySelectorAll(".pane").length === 2 && paneAt(1)?.querySelector(".agent-message")`);
  await evaluate(`draft(1, "to the child")`);
  await evaluate(`draft(0, "to the root")`);
  await evaluate(`send(1)`);
  await until(`composer(1).value === "" && paneAll(1).includes("to the child")`);
  assert.equal(await evaluate(`composer(0).value`), "to the root");
  await evaluate(`send(0)`);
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
  const expand = `[...document.querySelectorAll("button.more:not(.agent-more)")]
    .find((button) => button.textContent.trim() !== "Show less")?.click()`;
  await until(`(${expand}, !paneText(0).includes("pong") && ${first})`);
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

test("a prompt runs while eight sessions are open", { skip }, async () => {
  await load();
  const ids = [];
  for (let count = 1; count <= 8; count += 1) {
    await evaluate(`location.hash = "new"`);
    await until(`${JSON.stringify(ids)}.every((id) => !location.hash.includes(id)) && location.hash.length > 5 && paneAll(0).includes("Ready") && !paneText(0).includes("pong")`);
    await evaluate(`send(0, "ping")`);
    await until(`paneText(0).includes("pong")`);
    ids.push(await evaluate(`decodeURIComponent(location.hash.slice(1))`));
  }
  const expand = `[...document.querySelectorAll("button.more:not(.agent-more)")]
    .find((button) => button.textContent.trim() !== "Show less")?.click()`;
  for (const [index, id] of ids.slice(0, -1).entries()) {
    const button = `document.querySelector('.session-row:has(.session[data-session=${JSON.stringify(id)}]) .tab-session')`;
    await until(`(${expand}, ${button})`);
    await evaluate(`${button}.click()`);
    await until(`document.querySelectorAll('[role="tablist"] [role="tab"]').length === ${index + 2}`);
  }
  await until(`streams.size === 8 && paneText(7).includes("pong")`);
  await evaluate(`send(7, "$ echo eighth")`);
  await until(`paneText(7).includes("done")`);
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
  await until(`document.querySelectorAll(".pane").length === 2 && paneAt(1)?.querySelector(".agent-message")`);
  await evaluate(`press(1, "Close pane")`);
  await until(`document.querySelectorAll(".pane").length === 1`);

  await evaluate(`document.querySelector(".tool .open-agent").click()`);
  await until(`paneAt(0)?.querySelector(".agent-message") && document.querySelector(".session.agent.current")`);
});

test("incoming agent messages disclose their Markdown and open the sender separately", { skip }, async () => {
  await load();
  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector(".tool .open-agent")`);
  await evaluate(`document.querySelector('button[aria-label="Commands"]').click()`);
  const stop = `[...document.querySelectorAll('dialog[open] [role="option"]')].find(el => el.querySelector("span")?.textContent === "Stop")`;
  await until(`${stop}`);
  await evaluate(`(${stop}).click()`);
  await until(`document.querySelector(".finished-toggle")`);
  await evaluate(`altClick(document.querySelector(".tool .open-agent"))`);
  await until(`paneAt(1)?.querySelector("textarea")`);
  const post = (text) => `jig.post({ to = jig.agent.parent, text = ${JSON.stringify(text)}, visibility = "user" })`;
  const body = "**First line**\n\nA complete second paragraph.";
  const script = `lua ${post(body)}; ${post("Another agent message")}`;
  await evaluate(`send(1, ${JSON.stringify(script)}); composer(0).focus()`);
  const messages = `paneAt(0).querySelectorAll(".agent-message")`;
  const first = `${messages}[0]`;
  const toggle = `${first}.querySelector("button[aria-expanded]")`;
  const open = `${first}.querySelector('button[aria-label="Open agent 1"]')`;
  for (const replay of [false, true]) {
    if (replay) await devtools.send("Page.reload", {}, session);
    await until(`typeof paneAt === "function" && paneAt(0) && ${messages}.length === 2`);
    assert.equal(await evaluate(`${toggle}.querySelector(".sender").textContent`), "From agent 1");
    assert.equal(await evaluate(`getComputedStyle(${toggle}).textAlign`), "left");
    assert.equal(await evaluate(`getComputedStyle(${toggle}.querySelector(".sender")).textDecorationLine`), "none");
    assert.equal(await evaluate(`${toggle}.getAttribute("aria-expanded")`), "false");
    assert.equal(await evaluate(`${first}.textContent.includes("First line")`), false);
    assert.equal(await evaluate(`paneAt(0).querySelector(".user").innerText`), "agent");
    await evaluate(`${first}.style.maxWidth = "140px"`);
    assert.ok(await evaluate(`${open}.getBoundingClientRect().right <= ${first}.getBoundingClientRect().right`));
    await evaluate(`${toggle}.click()`);
    await until(`${first}.querySelector("strong")?.textContent === "First line"`);
    assert.ok(await evaluate(`${first}.textContent.includes("A complete second paragraph.")`));
    assert.ok(await evaluate(`${first}.scrollWidth <= ${first}.clientWidth`));
    assert.equal(await evaluate(`${messages}[1].querySelector("button[aria-expanded]").getAttribute("aria-expanded")`), "false");
    assert.equal(await evaluate(`${open}.title`), "Open agent 1");
    if (!replay) {
      assert.ok(await evaluate(`paneAt(0).querySelector("#transcript")`));
      await evaluate(`${open}.click()`);
      await until(`paneAt(1).querySelector("#transcript")`);
      assert.equal(await evaluate(`${toggle}.getAttribute("aria-expanded")`), "true");
    } else {
      await evaluate(`${toggle}.click()`);
      await until(`!${first}.querySelector("strong")`);
    }
  }
});

test("grouped calls retain order, nesting and presentation across replay", { skip }, async () => {
  await load();
  await evaluate(`send(0, "tools")`);
  const summary = 'document.querySelector(".group .toggle")';
  for (const replay of [false, true]) {
    if (replay) await devtools.send("Page.reload", {}, session);
    await until(`${summary}?.textContent.trim() === "4 tool calls"`);
    assert.equal(await evaluate(`${summary}.querySelector(".mark, .tool-icon")`), null);
    await evaluate(`${summary}.click()`);
    await until(`document.querySelectorAll(".group .tool").length === 4`);
    assert.deepEqual(await evaluate(`Array.from(document.querySelectorAll(".tool .toggle"), s => s.title)`),
      ["write", "write", "bash", "bash"]);
    assert.equal(await evaluate(`document.querySelectorAll(".tool .tool-icon").length`), 4);
    assert.deepEqual(
      await evaluate(`Array.from(document.querySelectorAll(".tool .toggle > span.muted"), e => e.textContent).filter(t => t === "")`),
      [],
    );
    assert.deepEqual(
      await evaluate(`Array.from(document.querySelectorAll(".group .tool .toggle .elapsed"), e => e.textContent.trim()).filter(t => /^0(\\.0)?s$/.test(t))`),
      [],
    );
    assert.equal(await evaluate(`document.querySelectorAll(".tool .name").length`), 0);
    assert.equal(await evaluate(`getComputedStyle(document.querySelector(".group")).borderTopWidth`), "0px");
    assert.equal(await evaluate(`getComputedStyle(document.querySelector(".group")).marginLeft`), "0px");
    assert.equal(await evaluate(`getComputedStyle(document.querySelector(".group .calls")).marginLeft`), "16px");
    assert.equal(await evaluate(`getComputedStyle(document.querySelector(".tool")).marginLeft`), "0px");
    await evaluate(`document.querySelector('.tool .toggle[title="bash"]').click()`);
    await until(`document.querySelector(".tool .output")?.textContent.includes("hi")`);
    assert.equal(await evaluate(`getComputedStyle(document.querySelector(".tool .body")).marginLeft`), "22px");
  }
});

async function clickAt(x, y) {
  for (const type of ["mouseMoved", "mousePressed", "mouseReleased"]) {
    const button = type === "mouseMoved" ? "none" : "left";
    await devtools.send("Input.dispatchMouseEvent", { type, x, y, button, clickCount: button === "left" ? 1 : 0 }, session);
  }
}

test("only the text and chevron of a tool row or group row toggle it", { skip }, async () => {
  const point = (row, side) => evaluate(`(() => {
    const row = document.querySelector(${JSON.stringify(row)}).getBoundingClientRect();
    const chevron = document.querySelector(${JSON.stringify(`${row} .chevron`)}).getBoundingClientRect();
    const y = row.top + row.height / 2;
    const x = ${side === "blank" ? "(chevron.right + row.right) / 2" : "chevron.left + chevron.width / 2"};
    const hit = document.elementFromPoint(x, y);
    return { x, y, cursor: getComputedStyle(hit).cursor, title: hit.closest("[title]")?.title ?? "" };
  })()`);
  for (const [prompt, row, title, opened] of [
    ["$ echo hi", ".tool .row", "bash", ".tool .body"],
    ["tools", ".group .row", "", ".group .calls"],
  ]) {
    await load();
    await evaluate(`send(0, ${JSON.stringify(prompt)})`);
    await until(`paneText(0).includes("done") && document.querySelector(${JSON.stringify(row)})`);
    const blank = await point(row, "blank");
    assert.notEqual(blank.cursor, "pointer");
    assert.equal(blank.title, "");
    await clickAt(blank.x, blank.y);
    assert.equal(await evaluate(`document.querySelector(${JSON.stringify(opened)})`), null);

    const chevron = await point(row, "chevron");
    assert.equal(chevron.cursor, "pointer");
    assert.equal(chevron.title, title);
    await clickAt(chevron.x, chevron.y);
    await until(`document.querySelector(${JSON.stringify(opened)})`);
  }
});

async function checkRegionCopy(section, expected) {
  const selected = await evaluate(`(() => {
    const region = document.querySelector("${section}");
    const selection = getSelection();
    selection.selectAllChildren(region.querySelector("pre"));
    const text = selection.toString();
    selection.removeAllRanges();
    navigator.clipboard.writeText = async (value) => { window.copied = value; };
    region.querySelector(".copy").click();
    return text;
  })()`);
  assert.equal(selected.trimEnd(), expected.trimEnd());
  assert.equal(await evaluate("window.copied"), expected);
}

test("tall tool output scrolls in a region with a footer that shows all of it", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ seq 1 200")`);
  await until(`paneText(0).includes("done") && document.querySelector(".tool .toggle")`);
  await evaluate(`document.querySelector(".tool .toggle").click()`);
  const height = `document.querySelector(".tool .output .view").clientHeight`;
  const full = `document.querySelector(".tool .output .view").scrollHeight`;
  const footer = `document.querySelector(".tool .output .footer")`;
  const visible = (selector) => evaluate(`(() => {
    const view = document.querySelector("#transcript").getBoundingClientRect();
    const box = document.querySelector(${JSON.stringify(selector)}).getBoundingClientRect();
    return box.top >= view.top && box.bottom <= view.bottom;
  })()`);
  await until(`${footer}?.innerText.replace(/\\s+/g, " ").trim() === "200 lines Show all"`);
  assert.equal(await evaluate(`document.querySelector(".tool .input .footer")`), null);
  await checkRegionCopy(".tool .output", Array.from({ length: 200 }, (_, i) => i + 1).join("\n"));
  const limit = await evaluate(height);
  assert.ok(limit < 500, `the region is ${limit}px tall`);
  assert.ok(await evaluate(full) > 2000);
  assert.equal(await evaluate(`document.querySelector(".tool .output .view").scrollTop`), 0);

  await evaluate(`${footer}.querySelector("button").click()`);
  await until(`${height} === ${full} && ${footer}.querySelector("button").textContent.includes("Show less")`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  assert.equal(await visible(".tool .toggle"), true);
  assert.equal(await visible(".tool .output .footer button"), true);
  assert.equal(await evaluate(`document.querySelector(".jump").textContent.trim()`), "Jump to bottom");

  await evaluate(`document.querySelector("#transcript").scrollTop = 1500`);
  await evaluate(`${footer}.querySelector("button").click()`);
  await until(`${height} === ${limit}`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  assert.equal(await visible(".tool .toggle"), true);
  await until(`!document.querySelector(".jump")`);
  await evaluate(`send(0, "$ seq 1 60; echo last")`);
  await until(`document.querySelectorAll(".tool").length === 2 && !document.querySelector(".jump")`);
});

test("opening a call does not show the new output button, and a reply does", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ seq 1 200")`);
  await until(`paneText(0).includes("done") && document.querySelector(".tool .toggle")`);
  await evaluate(`document.querySelector(".tool .toggle").click()`);
  await until(`document.querySelector(".tool .output .footer")`);
  await evaluate(`send(0, "$ seq 1 300")`);
  await until(`document.querySelectorAll(".tool .toggle").length === 2 && paneText(0).split("done").length === 3`);
  const frames = () => evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => requestAnimationFrame(resolve))))`);
  const label = `document.querySelector(".jump")?.textContent.trim()`;
  await evaluate(`document.querySelector("#transcript").scrollTop = 0`);
  await until(`${label} === "Jump to bottom"`);
  await frames();
  await evaluate(`[...document.querySelectorAll(".tool .toggle")].at(-1).click()`);
  await until(`document.querySelectorAll(".tool .output").length === 2`);
  await frames();
  assert.equal(await evaluate(label), "Jump to bottom");

  await evaluate(`send(0, "$ sleep 0.3; echo hi")`);
  await evaluate(`document.querySelector("#transcript").scrollTop = 0`);
  await until(`${label} === "New output"`);
});

test("the pill and its keys jump between user prompts", { skip }, async () => {
  await load();
  for (const [index, name] of ["first", "second", "third"].entries()) {
    await evaluate(`send(0, ${JSON.stringify(name + "\n" + "line\n".repeat(60))})`);
    await until(`document.querySelectorAll(".list > .user:not(.queued)").length === ${index + 1} && document.querySelector("footer .status")?.textContent.trim() === "Ready"`);
  }
  await until(`[...document.querySelectorAll(".reply")].filter((reply) => reply.textContent.split("line").length === 61).length === 3`);
  await until(`!document.querySelector(".pill")`);
  const atTop = (index) => until(`(() => {
    const view = document.querySelector("#transcript").getBoundingClientRect();
    const prompt = document.querySelectorAll(".list > .user")[${index}].getBoundingClientRect();
    return Math.abs(prompt.top - view.top - 20) < 3;
  })()`);
  const press = (key) => evaluate(`(() => {
    const event = new KeyboardEvent("keydown", { key: "${key}", altKey: true, bubbles: true, cancelable: true });
    composer(0).focus();
    composer(0).dispatchEvent(event);
    return event.defaultPrevented;
  })()`);
  const click = (label) => evaluate(`document.querySelector('.pill button[aria-label="${label}"]').click()`);

  assert.equal(await press("ArrowDown"), false);
  assert.equal(await press("ArrowUp"), true);
  await atTop(2);
  await until(`document.querySelector(".pill")?.innerText.replace(/\\s+/g, " ").trim() === "↑ Jump to bottom ↓"`);
  await click("Previous prompt");
  await atTop(1);
  await click("Previous prompt");
  await atTop(0);
  await click("Next prompt");
  await atTop(1);
  assert.equal(await press("ArrowDown"), true);
  await atTop(2);

  const shown = () => evaluate(`[...document.querySelectorAll(".pill button")].map((button) => button.getClientRects().length > 0)`);
  assert.deepEqual(await shown(), [true, true, true]);
  await evaluate(`document.querySelector("#transcript").parentElement.style.maxWidth = "160px"`);
  assert.deepEqual(await shown(), [false, true, false]);
  await evaluate(`document.querySelector("#transcript").parentElement.style.maxWidth = ""`);
  await atTop(2);
  await click("Next prompt");
  await until(`!document.querySelector(".pill")`);
});

test("a jump to the bottom hides the pill", { skip }, async () => {
  await load();
  await evaluate(`send(0, ${JSON.stringify("line\n".repeat(120))})`);
  await until(`document.querySelectorAll(".list > .user:not(.queued)").length === 1 && document.querySelector("footer .status")?.textContent.trim() === "Ready"`);
  await until(`!document.querySelector(".pill")`);
  const frames = () => evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => requestAnimationFrame(resolve))))`);
  for (const button of [".jump", '[aria-label="Next prompt"]']) {
    await evaluate(`document.querySelector("#transcript").scrollTop = 200`);
    await until(`document.querySelector(".pill")`);
    await frames();
    await evaluate(`document.querySelector(${JSON.stringify(".pill " + button)}).click()`);
    await until(`(() => {
      const view = document.querySelector("#transcript");
      return view.scrollHeight - view.scrollTop - view.clientHeight < 2;
    })()`);
    await frames();
    assert.equal(await evaluate(`document.querySelector(".pill") === null`), true, button);
  }
});

test("a jump to the previous prompt loads older history until it finds one", { skip }, async () => {
  await load();
  const ready = `document.querySelector("footer .status")?.textContent.trim() === "Ready"`;
  const prompts = `document.querySelectorAll(".list > .user:not(.queued)")`;
  const turns = 30;
  for (let turn = 1; turn <= turns; turn++) {
    await evaluate(`send(0, "turn ${turn}\\n\\ntools")`);
    await until(`${prompts}.length === ${turn} && ${ready}`);
  }
  await evaluate(`location.reload()`);
  await until(`typeof paneAt === "function" && document.querySelector(".pill") === null && ${prompts}.length > 0 && ${ready}`);
  const { loaded, first } = await evaluate(`(() => {
    const loaded = ${prompts}.length;
    const first = Number(${prompts}[0].innerText.match(/turn (\\d+)/)[1]);
    composer(0).focus();
    for (let jump = 0; jump <= loaded; jump++) {
      composer(0).dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowUp", altKey: true, bubbles: true, cancelable: true }));
    }
    return { loaded, first };
  })()`);
  assert.ok(first > 1, `all ${loaded} prompts were loaded at first`);
  await until(`(() => {
    const top = document.querySelector("#transcript").getBoundingClientRect().top;
    const shown = [...${prompts}].find((prompt) => Math.abs(prompt.getBoundingClientRect().top - top - 20) < 3);
    return shown?.innerText.includes("turn ${first - 1}");
  })()`);

  await evaluate(`location.reload()`);
  await until(`typeof paneAt === "function" && document.querySelector(".list > .gap") && ${ready}`);
  await evaluate(openSearch);
  await evaluate(`searchFor("turn 5")`);
  await until(`matched() === "turn 5" && inView(${prompts}, "turn 5")`);
});

const openSearch = `document.body.dispatchEvent(new KeyboardEvent("keydown", {
  key: "F", code: "KeyF", ctrlKey: true, shiftKey: true, bubbles: true, cancelable: true,
}))`;

test("a search steps through every match in transcript order", { skip }, async () => {
  await load();
  const ready = `document.querySelector("footer .status")?.textContent.trim() === "Ready"`;
  const prompts = `document.querySelectorAll(".list > .user:not(.queued)")`;
  for (const [index, text] of ["alpha needle", "needle one, needle two"].entries()) {
    await evaluate(`send(0, "${text}")`);
    await until(`${prompts}.length === ${index + 1} && ${ready}`);
  }
  await evaluate(openSearch);
  await evaluate(`[...document.querySelectorAll("search label")].find((label) => label.textContent.trim() === "Prompts").click()`);
  await evaluate(`searchFor("needle")`);
  const count = `document.querySelector("search [role=status]").textContent`;
  const key = (name) => evaluate(`document.querySelector("search input").dispatchEvent(
    new KeyboardEvent("keydown", { key: "${name}", bubbles: true, cancelable: true }))`);
  await until(`${count} === "1 of 3" && matched(4) === "needle two"`);
  assert.equal(await evaluate(`CSS.highlights.get("search").size`), 3);
  for (const [name, at, text] of [
    ["ArrowUp", 2, "needle one"], ["Enter", 3, "needle"], ["ArrowUp", 3, "needle"], ["ArrowDown", 2, "needle one"], ["ArrowDown", 1, "needle two"],
  ]) {
    await key(name);
    await until(`${count} === "${at} of 3" && matched(4) === "${text}"`);
  }

  await evaluate(`document.querySelector("search [aria-label='List of matches']").click()`);
  await until(`document.querySelectorAll("search .match").length === 3`);
  assert.deepEqual(await evaluate(`[...document.querySelectorAll("search .match")].map((match) => match.getAttribute("aria-current"))`), ["false", "false", "true"]);
  await evaluate(`document.querySelector("search .match").click()`);
  await until(`${count} === "3 of 3" && matched(4) === "needle"`);
  await key("Escape");
  await until(`!document.querySelector("search") && !CSS.highlights.has("search") && document.activeElement === composer(0)`);
});

test("older matches load above the selected one, which keeps its place in the list", { skip }, async () => {
  await load();
  await evaluate(`send(0, "needle ".repeat(250))`);
  await until(`document.querySelector("footer .status")?.textContent.trim() === "Ready" && document.querySelector(".list > .user:not(.queued)")`);
  await evaluate(openSearch);
  await evaluate(`[...document.querySelectorAll("search label")].find((label) => label.textContent.trim() === "Prompts").click()`);
  await evaluate(`document.querySelector("search [aria-label='List of matches']").click()`);
  await evaluate(`searchFor("needle")`);
  await until(`document.querySelectorAll("search .match").length === 200`);
  await evaluate(`document.querySelectorAll("search .match")[20].click()`);
  const top = `document.querySelector("search .match[aria-current=true]").getBoundingClientRect().top`;
  await until(`document.querySelector("search [role=status]").textContent === "180 of 200+"`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  const before = await evaluate(top);
  await evaluate(`document.querySelector("search .more").click()`);
  await until(`document.querySelectorAll("search .match").length === 250 && !document.querySelector("search .more")`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  assert.equal(await evaluate(`[...document.querySelectorAll("search .match")].findIndex((match) => match.ariaCurrent === "true")`), 70);
  const moved = Math.abs((await evaluate(top)) - before);
  assert.ok(moved < 2, `the selected match moved by ${moved}px`);
});

test("a search of all agents groups the matches and shows each in its agent's transcript", { skip }, async () => {
  await load();
  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector(".tool .open-agent")`);
  await evaluate(openSearch);
  await evaluate(openSearch);
  const groups = `document.querySelectorAll("search details")`;
  await evaluate(`searchFor("a")`);
  await until(`${groups}.length === 2 && document.querySelector("search .match[aria-current=true]")`);
  assert.equal(await evaluate(`paneAt(0).querySelector(".list > .agent-message") === null`), true);

  await evaluate(`[...${groups}].at(-1).querySelector("summary").click()`);
  await until(`![...${groups}].at(-1).open`);
  await evaluate(`[...document.querySelectorAll("search label")].find((label) => label.textContent.trim() === "By time").click()`);
  await until(`${groups}.length === 0 && document.querySelector("search .match .agent")`);
  await evaluate(`[...document.querySelectorAll("search .match")].find((match) => !match.querySelector(".agent").textContent.includes("agent")
    || match.querySelector(".agent").textContent.startsWith("Agent"))?.click()`);
  await until(`document.querySelector(".session.agent.current") && matched().toLowerCase() === "a"`);
});

test("an answer to an earlier query is not shown", { skip }, async () => {
  await load();
  await evaluate(`send(0, "alpha needle")`);
  await until(`document.querySelector("footer .status")?.textContent.trim() === "Ready" && document.querySelector(".list > .user:not(.queued)")`);
  await evaluate(openSearch);
  await evaluate(`(() => {
    window.statuses = [];
    window.onSend = (message) => {
      if (JSON.stringify(message).includes('"needle"')) {
        searchFor("missing");
        const status = document.querySelector("search [role=status]");
        new MutationObserver(() => statuses.push(status.textContent)).observe(status, { childList: true, characterData: true, subtree: true });
      }
    };
  })()`);
  await evaluate(`searchFor("needle")`);
  await until(`statuses.at(-1) === "No matches"`);
  assert.deepEqual(await evaluate(`statuses.filter((status) => status.includes(" of "))`), []);
});

test("a search moves to the focused pane, and leaves focus on its controls", { skip }, async () => {
  await load();
  await evaluate(`send(0, "needle " + "line\\n".repeat(200))`);
  await until(`document.querySelector("footer .status")?.textContent.trim() === "Ready" && document.querySelector(".list > .user:not(.queued)")`);
  await evaluate(openSearch);
  await evaluate(`searchFor("needle")`);
  await until(`matched() === "needle"`);

  await evaluate(`document.querySelector("search .scope input").focus()`);
  await evaluate(`document.activeElement.click()`);
  await until(`document.querySelector("search.side")`);
  assert.equal(await evaluate(`document.activeElement === document.querySelector("search .scope input")`), true);

  await evaluate(`[...paneAt(0).querySelectorAll("button")].find((button) => button.textContent.trim() === "Jump to bottom")?.click()`);
  const atEnd = `(() => { const view = document.querySelector("#transcript"); return view.scrollHeight - view.scrollTop - view.clientHeight < 40; })()`;
  await until(atEnd);
  await evaluate(`document.querySelector("search").style.width = "300px"`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  assert.equal(await evaluate(atEnd), true);

  await evaluate(`document.querySelector('header button[aria-label="Split right"]').click()`);
  await until(`paneAt(1)?.querySelector("textarea")`);
  await evaluate(`paneAt(1).querySelector("textarea").focus()`);
  await evaluate(openSearch);
  await until(`paneAt(1).querySelector("search") && !paneAt(0).querySelector("search")`);
  await evaluate(`paneAt(0).querySelector("textarea").focus()`);
  await evaluate(`document.body.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }))`);
  await until(`!document.querySelector("search") && !CSS.highlights.has("search")`);
  assert.equal(await evaluate(`document.activeElement === composer(0)`), true);
});

test("scrolling into unloaded history loads it and keeps the text in view in place", { skip }, async () => {
  await load();
  const ready = `document.querySelector("footer .status")?.textContent.trim() === "Ready"`;
  const prompts = `document.querySelectorAll(".list > .user:not(.queued)")`;
  const frames = `new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`;
  const turns = 60;
  for (let turn = 1; turn <= turns; turn++) {
    await evaluate(`send(0, "turn ${turn}\\n\\ntools")`);
    await until(`${prompts}.length === ${turn} && ${ready}`);
  }
  await evaluate(`location.reload()`);
  await until(`document.querySelector(".list > .gap") && ${ready}`);
  await evaluate(frames);

  const view = `document.querySelector("#transcript")`;
  const offset = `shown.getBoundingClientRect().top - ${view}.getBoundingClientRect().top`;
  const [count, before] = await evaluate(`(() => {
    const gap = [...document.querySelectorAll(".list > .gap")].at(-1);
    window.shown = gap.nextElementSibling;
    ${view}.scrollTop += ${offset} - 50;
    return [${prompts}.length, ${offset}];
  })()`);
  await until(`${prompts}.length > ${count}`);
  await evaluate(frames);
  const moved = Math.abs((await evaluate(offset)) - before);
  assert.ok(moved < 2, `the text in view moved by ${moved}px`);

  await evaluate(`${view}.scrollTop = 0`);
  await until(`Number(${prompts}[0]?.innerText.match(/turn (\\d+)/)?.[1]) === 1`);
});

test("short tool output has no footer", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ echo hi")`);
  await until(`paneText(0).includes("done") && document.querySelector(".tool .toggle")`);
  await evaluate(`document.querySelector(".tool .toggle").click()`);
  await until(`document.querySelector('.tool button[title="Copy output"]')`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  assert.equal(await evaluate(`document.querySelector(".tool .footer")`), null);
});

test("an open call shows its input only when the input says more than the row", { skip }, async () => {
  await load();
  writeFileSync(join(root, "input.txt"), "first line\n");
  await evaluate(`send(0, 'lua local r = jig.tools.read({ path = "input.txt" })')`);
  await until(`paneText(0).includes("done") && document.querySelector(".tool .toggle")`);
  await evaluate(`document.querySelector(".tool .toggle").click()`);
  await until(`document.querySelector(".tool .children .toggle")`);
  assert.ok(await evaluate(`document.querySelector(".tool .input")?.textContent.includes("tools.read")`));
  await evaluate(`document.querySelector(".tool .children .toggle").click()`);
  await until(`document.querySelector(".children .output")?.textContent.includes("first line")`);
  assert.equal(await evaluate(`document.querySelector(".children .input")`), null);
});

test("a running call's output follows its end until the user scrolls up", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ seq 1 100; while [ ! -e more ]; do sleep 0.05; done; seq 101 200; while [ ! -e end ]; do sleep 0.05; done; seq 201 300; sleep 30")`);
  await until(`document.querySelector(".tool .toggle")`);
  await evaluate(`document.querySelector(".tool .toggle").click()`);
  const output = `document.querySelector(".tool .output .view")`;
  const atEnd = `${output}.scrollHeight - ${output}.clientHeight - ${output}.scrollTop < 2`;
  await until(`${output}?.textContent.includes("100") && ${output}.scrollTop > 0 && ${atEnd}`);
  writeFileSync(join(root, "more"), "");
  await until(`${output}.textContent.includes("200") && ${atEnd}`);

  await evaluate(`${output}.scrollTop = 40`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  writeFileSync(join(root, "end"), "");
  await until(`${output}.textContent.includes("300")`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  assert.equal(await evaluate(`${output}.scrollTop`), 40);
  await evaluate(`document.querySelector('.tool .actions button[aria-label="Stop"]').click()`);
  await until(`!document.querySelector('.tool .actions button[aria-label="Stop"]')`);
});

test("an image that cannot be sent shows a toast in the focused pane and leaves the transcript alone", { skip }, async () => {
  await load();
  await evaluate(`(() => {
    window.fades = [];
    for (const name of ["introstart", "outrostart"]) {
      document.addEventListener(name, (event) => event.target.matches(".toast") && window.fades.push(name), true);
    }
    const data = new DataTransfer();
    data.items.add(new File(["x"], "broken.bmp", { type: "image/bmp" }));
    composer(0).dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }));
    send(0, "look");
  })()`);
  await until(`paneAt(0).querySelector(".toast.err")?.innerText.includes("Image failed")`);
  await until(`window.fades.join() === "introstart"`);
  assert.equal(await evaluate(`paneText(0).includes("mage failed")`), false);
  await until(`!document.querySelector(".toast")`);
  await until(`window.fades.join() === "introstart,outrostart"`);
});

test("each section of an open call has a button that copies it", { skip }, async () => {
  await load();
  await evaluate(`Object.defineProperty(navigator, "clipboard", { value: { writeText: async (text) => { window.copiedText = text; } } })`);
  await evaluate(`send(0, "$ printf 'one\\\\n  two\\\\n'")`);
  await until(`paneText(0).includes("done") && document.querySelector(".tool .toggle")`);
  await evaluate(`document.querySelector(".tool .toggle").click()`);
  for (const [section, text] of [["output", "one\n  two"], ["input", "printf 'one\\n  two\\n'"]]) {
    await until(`document.querySelector('.tool .${section} button[title="Copy ${section}"]')`);
    await evaluate(`document.querySelector('.tool .${section} button[title="Copy ${section}"]').click()`);
    await until(`document.querySelector('.tool .${section} button[title="Copied"]')`);
    assert.equal(await evaluate(`window.copiedText`), text);
  }
  assert.ok(await evaluate(`document.querySelector(".tool .body")`));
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
  assert.equal(await evaluate(`document.querySelector('.jobs .job .job-tool .tool-icon') !== null`), true);
  assert.equal(await evaluate(`document.querySelector('.jobs .job .job-tool .bold')`), null);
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

  const info = await evaluate(`(async () => {
    const frame = document.querySelector("details.display iframe.artifact-frame");
    return {
      title: document.querySelector("details.display .display-title")?.textContent?.trim(),
      sandbox: frame.getAttribute("sandbox"),
      height: parseInt(frame.style.height, 10),
      hasBgVar: (await (await fetch(frame.src)).text()).includes("--bg:"),
      sameOriginBlocked: frame.contentDocument === null,
    };
  })()`);
  assert.equal(info.title, "Demo Card");
  assert.equal(info.sandbox, "allow-scripts");
  assert.ok(info.height >= 280);
  assert.equal(info.hasBgVar, true);
  assert.equal(info.sameOriginBlocked, true);
});

test("blocked session dialog stays on its own tab while highlighting tab bar and sidebar", { skip }, async () => {
  await load();
  await evaluate(`send(0, "ping")`);
  await until(`paneText(0).includes("pong")`);
  const firstSession = await evaluate(`location.hash.slice(1)`);

  // Open a second tab with a new session.
  await evaluate(`document.querySelector('header button[aria-label="New tab"]').click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]').length === 2`);
  await evaluate(`document.querySelector('aside button[aria-label="New session"]').click()`);
  await until(`location.hash.slice(1) && location.hash.slice(1) !== ${JSON.stringify(firstSession)} && document.body.innerText.includes("Ready")`);
  const blockedSession = await evaluate(`location.hash.slice(1)`);

  // Trigger a question dialog on Tab 2.
  await evaluate(`send(1, "question")`);
  await until(`paneAt(1)?.querySelector(".dialog")`);

  // Switch back to Tab 1 and verify Tab 1 has no dialog while Tab 2 and the sidebar highlight blocked state.
  await evaluate(`document.querySelectorAll('[role="tablist"] [role="tab"]')[0].click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[0].getAttribute("aria-selected") === "true"`);
  await until(`document.querySelector('.session-row.blocked button[data-session=${JSON.stringify(blockedSession)}]')`);

  const state = await evaluate(`(() => {
    const tabItems = [...document.querySelectorAll('[role="tablist"] .tab')];
    const row = document.querySelector('.session-row.blocked button[data-session=${JSON.stringify(blockedSession)}]')?.closest(".session-row");
    return {
      tab1Dialogs: paneAt(0)?.querySelectorAll(".dialog").length ?? -1,
      tab2Dialogs: paneAt(1)?.querySelectorAll(".dialog").length ?? -1,
      tab1Blocked: tabItems[0]?.classList.contains("blocked") ?? false,
      tab2Blocked: tabItems[1]?.classList.contains("blocked") ?? false,
      tab2HasBlockedDot: Boolean(tabItems[1]?.querySelector(".tab-dot.blocked")),
      tab2HasRunningDot: Boolean(tabItems[1]?.querySelector(".tab-dot.working")),
      sidebarHasBlockedDot: Boolean(row?.querySelector(".live.blocked")),
      sidebarActivity: row?.querySelector(".activity.blocked")?.textContent?.trim() ?? "",
    };
  })()`);
  assert.equal(state.tab1Dialogs, 0);
  assert.equal(state.tab2Dialogs, 1);
  assert.equal(state.tab1Blocked, false);
  assert.equal(state.tab2Blocked, true);
  assert.equal(state.tab2HasBlockedDot, true);
  assert.equal(state.tab2HasRunningDot, false);
  assert.equal(state.sidebarHasBlockedDot, true);
  assert.equal(state.sidebarActivity, "Waiting for input");

  // Switch to Tab 2, answer the dialog, and verify the blocked indicators clear.
  await evaluate(`document.querySelectorAll('[role="tablist"] [role="tab"]')[1].click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[1].getAttribute("aria-selected") === "true"`);
  await evaluate(`[...paneAt(1).querySelectorAll(".dialog button")].find((b) => b.textContent.trim() === "Left").click()`);
  await until(`!paneAt(1)?.querySelector(".dialog")`);
  await until(`!document.querySelectorAll('[role="tablist"] .tab')[1]?.classList.contains("blocked")`);
});

test("queued prompts render in the transcript above jobs with submitted prompt layout", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ sleep 30")`);
  await until(`document.querySelector('.tool .actions button[aria-label="Run in background"]')`);
  await evaluate(`document.querySelector('.tool .actions button[aria-label="Run in background"]').click()`);
  await until(`document.querySelector('.jobs .job')`);

  await evaluate(`send(0, "$ sleep 30")`);
  await until(`document.querySelector('.tool .actions button[aria-label="Stop"]')`);
  await evaluate(`send(0, "> quoted note\\n\\nFollow up")`);
  await until(`document.querySelector('main .list .user.queued')`);

  const queued = await evaluate(`(() => {
    const q = document.querySelector('main .list .user.queued');
    const jobs = document.querySelector('footer .jobs');
    const qr = q.getBoundingClientRect();
    const jr = jobs.getBoundingClientRect();
    return {
      hasBlockquote: Boolean(q.querySelector("blockquote")),
      aboveJobs: qr.bottom <= jr.top,
      opacity: Number(getComputedStyle(q).opacity),
      left: Math.round(qr.left),
      right: Math.round(qr.right),
      width: Math.round(qr.width),
      height: Math.round(qr.height),
    };
  })()`);
  assert.equal(queued.hasBlockquote, true);
  assert.equal(queued.aboveJobs, true);
  assert.ok(queued.opacity < 1);

  await evaluate(`document.querySelector('.actions button.link').click()`);
  await until(`!document.querySelector('main .list .user.queued') && [...document.querySelectorAll('main .list .user')].some((el) => el.textContent.includes("Follow up"))`);

  const submitted = await evaluate(`(() => {
    const el = [...document.querySelectorAll('main .list .user')].find((node) => node.textContent.includes("Follow up"));
    const r = el.getBoundingClientRect();
    return {
      hasBlockquote: Boolean(el.querySelector("blockquote")),
      opacity: Number(getComputedStyle(el).opacity),
      left: Math.round(r.left),
      right: Math.round(r.right),
      width: Math.round(r.width),
      height: Math.round(r.height),
    };
  })()`);
  assert.equal(submitted.hasBlockquote, true);
  assert.equal(submitted.opacity, 1);
  assert.equal(submitted.left, queued.left);
  assert.equal(submitted.right, queued.right);
  assert.equal(submitted.width, queued.width);
  assert.equal(submitted.height, queued.height);

  await evaluate(`document.querySelector('.jobs .job-actions button[aria-label="Stop"]').click()`);
  await until(`!document.querySelector('.jobs .job')`);
});

test("live HTML surface updates JSON data without iframe reload and enforces allowlisted window.jig.action", { skip }, async () => {
  await load();

  async function evalFrame(expression) {
    const { targetInfos } = await devtools.send("Target.getTargets");
    const target = targetInfos.find((info) => info.type === "iframe");
    if (!target) return null;
    const { sessionId: frameSession } = await devtools.send("Target.attachToTarget", {
      targetId: target.targetId,
      flatten: true,
    });
    const { result, exceptionDetails } = await devtools.send("Runtime.evaluate", {
      expression,
      awaitPromise: true,
      returnByValue: true,
    }, frameSession);
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
    return result.value;
  }

  async function untilFrame(expression, timeout = 15000) {
    const deadline = Date.now() + timeout;
    let lastError = "";
    for (;;) {
      const value = await evalFrame(expression).catch((err) => {
        lastError = String(err);
        return null;
      });
      if (value) return value;
      if (Date.now() > deadline) {
        const snapshot = await evalFrame(`document.body?.innerHTML ?? ""`).catch((err) => `ERR: ${err}`);
        const { targetInfos } = await devtools.send("Target.getTargets");
        throw new Error(
          `timed out waiting for frame ${expression}\nlastError=${lastError}\nsnapshot=${snapshot}\ntargets=${JSON.stringify(targetInfos)}`,
        );
      }
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
  }

  const html = [
    '<div id="app">',
    '  <input id="note" type="text" value="" />',
    '  <div id="updates">0</div>',
    '  <div id="data">none</div>',
    '  <div id="echo"></div>',
    '  <div id="secret"></div>',
    '  <div id="check"></div>',
    '  <button id="btn-echo" type="button">Echo</button>',
    '  <button id="btn-secret" type="button">Secret</button>',
    '  <button id="btn-check" type="button">Check</button>',
    "</div>",
    "<script>",
    "  let count = 0;",
    "  window.jig.onUpdate((d) => {",
    "    count += 1;",
    '    document.getElementById("updates").textContent = String(count);',
    '    document.getElementById("data").textContent = JSON.stringify(d);',
    "  });",
    '  document.getElementById("btn-echo").addEventListener("click", async () => {',
    '    try { const res = await window.jig.action("surface.echo", { n: 7 }); document.getElementById("echo").textContent = JSON.stringify(res); }',
    '    catch (e) { document.getElementById("echo").textContent = "ERR:" + e.message; }',
    "  });",
    '  document.getElementById("btn-secret").addEventListener("click", async () => {',
    '    try { const res = await window.jig.action("surface.secret", {}); document.getElementById("secret").textContent = JSON.stringify(res); }',
    '    catch (e) { document.getElementById("secret").textContent = "ERR:" + e.message; }',
    "  });",
    '  document.getElementById("btn-check").addEventListener("click", async () => {',
    '    try { const res = await window.jig.action("surface.secret_check"); document.getElementById("check").textContent = JSON.stringify(res); }',
    '    catch (e) { document.getElementById("check").textContent = "ERR:" + e.message; }',
    "  });",
    "</script>",
  ].join("");

  const luaSurface = (dataLua) =>
    `lua jig.ui.surfaces.set("live-dash", { title = "Live Dash", body = { { bundle = { ["text/html"] = ${JSON.stringify(html)}, ["text/markdown"] = "# Live Dash", ["application/vnd.jig.segments+json"] = { text = "Live Dash", runs = jig.json.array() }, ["text/plain"] = "Live Dash" } } }, data = ${dataLua}, actions = { "surface.echo", "surface.secret_check" } }, { persist = true, open = true })`;

  await evaluate(`send(0, ${JSON.stringify(luaSurface('{ step = 1, label = "init" }'))})`);
  await until(`document.querySelector(".surface-view iframe.artifact-frame")`);

  const surfaceMeta = await evaluate(`(() => {
    const view = document.querySelector(".surface-view");
    const frame = view.querySelector("iframe.artifact-frame");
    return {
      sandbox: frame.getAttribute("sandbox"),
      sameOriginBlocked: frame.contentDocument === null,
      codeBlocks: view.querySelectorAll("pre.surface-code").length,
      frameFill: view.classList.contains("frame-fill"),
    };
  })()`);
  assert.equal(surfaceMeta.sandbox, "allow-scripts");
  assert.equal(surfaceMeta.sameOriginBlocked, true);
  assert.equal(surfaceMeta.codeBlocks, 0);
  assert.equal(surfaceMeta.frameFill, true);

  await untilFrame(`document.getElementById("data")?.textContent?.includes('"step":1')`);
  assert.equal(await evalFrame(`document.getElementById("updates").textContent`), "1");

  // Mutate iframe DOM state and send an incremental update with unchanged HTML and new JSON data.
  await evalFrame(`document.getElementById("note").value = "keep-me"`);
  await evaluate(`send(0, ${JSON.stringify(luaSurface('{ step = 2, label = "updated" }'))})`);
  await untilFrame(`document.getElementById("data")?.textContent?.includes('"step":2')`);

  assert.equal(await evalFrame(`document.getElementById("note").value`), "keep-me");
  assert.equal(await evalFrame(`document.getElementById("updates").textContent`), "2");
  assert.deepEqual(await evalFrame(`window.jig.data`), { step: 2, label: "updated" });
  const lateAndUnsub = await evalFrame(`(() => {
    const seen = [];
    const unsub = window.jig.onUpdate((d) => seen.push(d.step));
    unsub();
    return seen;
  })()`);
  assert.deepEqual(lateAndUnsub, [2]);

  // Allowlisted action round-trips through action_run and resolves with the returned JSON value.
  await evalFrame(`document.getElementById("btn-echo").click()`);
  await untilFrame(`document.getElementById("echo")?.textContent?.includes('"ok":true')`);
  const echoParsed = JSON.parse(await evalFrame(`document.getElementById("echo").textContent`));
  assert.equal(echoParsed.ok, true);
  assert.deepEqual(echoParsed.echoed, { n: 7 });

  // Non-allowlisted action rejects immediately and never reaches core.
  await evalFrame(`document.getElementById("btn-secret").click()`);
  await untilFrame(`document.getElementById("secret")?.textContent?.includes("action not allowed")`);

  await evalFrame(`document.getElementById("btn-check").click()`);
  await untilFrame(`document.getElementById("check")?.textContent?.includes('"secret_called":false')`);

  // Reload the page and verify attach snapshot restores both latest JSON data and actions allowlist.
  await devtools.send("Page.reload", {}, session);
  await until(`document.querySelector(".surface-view iframe.artifact-frame")`);
  await untilFrame(`document.getElementById("data")?.textContent?.includes('"step":2')`);
  await evalFrame(`document.getElementById("btn-echo").click()`);
  await untilFrame(`document.getElementById("echo")?.textContent?.includes('"ok":true')`);
  await evalFrame(`document.getElementById("btn-secret").click()`);
  await untilFrame(`document.getElementById("secret")?.textContent?.includes("action not allowed")`);

  // Removing the surface via jig.ui.surfaces.set(id, nil) closes the surface pane cleanly.
  await evaluate(`send(0, ${JSON.stringify('lua jig.ui.surfaces.set("live-dash", nil)')})`);
  await until(`!document.querySelector(".surface-view")`);
});

test("clicking a Part.actions button in a foldable summary runs action_run without toggling details", { skip }, async () => {
  await load();
  await evaluate(`send(0, ${JSON.stringify(
    'lua jig.ui.surfaces.set("act-part", { title = "Part Actions", body = { { title = "Foldable Item", fold = "collapsed", id = "item", actions = { { name = "surface.echo", label = "Ping", args = { n = 11 } } }, bundle = { ["text/plain"] = "secret-inside" } } } }, { open = true })',
  )})`);
  await until(`document.querySelector(".surface-view details summary button.part-action")`);

  const before = await evaluate(`(() => {
    const details = document.querySelector(".surface-view details");
    const btn = details.querySelector("summary button.part-action");
    return {
      open: details.open,
      label: btn.textContent.trim(),
      title: btn.getAttribute("title"),
    };
  })()`);
  assert.equal(before.open, false);
  assert.equal(before.label, "Ping");
  assert.equal(before.title, "Ping (surface.echo)");

  // Intercept action_run request and verify button click dispatches it without opening <details>.
  await evaluate(`(() => {
    window.__partActionCalls = [];
    window.onSend = ({ method, params }) => {
      if (method === "action_run") window.__partActionCalls.push(params);
    };
    document.querySelector(".surface-view details summary button.part-action").click();
  })()`);
  await until(`window.__partActionCalls.length === 1`);

  const afterClick = await evaluate(`({
    open: document.querySelector(".surface-view details").open,
    call: window.__partActionCalls[0],
  })`);
  assert.equal(afterClick.open, false);
  assert.equal(afterClick.call.name, "surface.echo");
  assert.deepEqual(afterClick.call.args, { n: 11 });
  assert.equal(afterClick.call.surface, undefined);

  // Clicking the summary title itself still toggles <details> open.
  await evaluate(`document.querySelector(".surface-view details summary .block").click()`);
  await until(`document.querySelector(".surface-view details").open === true`);
});

test("typing in an application/vnd.jig.input+json part and pressing Enter dispatches merged action_run and clears on success", { skip }, async () => {
  await load();
  await evaluate(`send(0, ${JSON.stringify(
    'lua jig.ui.surfaces.set("input-part", { title = "Ask Surface", body = { { bundle = { ["application/vnd.jig.input+json"] = { action = "surface.echo", placeholder = "Ask something...", label = "Ask", field = "question", args = { surface_id = "input-part", question = "base" } }, ["text/plain"] = "fallback" } }, { bundle = { ["application/vnd.jig.input+json"] = { action = "surface.fail", placeholder = "Fails...", label = "Fail" } } } } }, { open = true })',
  )})`);
  await until(`document.querySelectorAll(".surface-view form.part-input-bar").length === 2`);

  const initial = await evaluate(`(() => {
    const form = document.querySelector(".surface-view form.part-input-bar");
    const input = form.querySelector("textarea");
    const btn = form.querySelector("button");
    return {
      placeholder: input.getAttribute("placeholder"),
      label: btn.textContent.trim(),
      title: btn.getAttribute("title"),
      height: input.getBoundingClientRect().height,
    };
  })()`);
  assert.equal(initial.placeholder, "Ask something...");
  assert.equal(initial.label, "Ask");
  assert.equal(initial.title, "Ask (surface.echo)");

  await evaluate(`(() => {
    window.__inputActionCalls = [];
    window.onSend = ({ method, params }) => {
      if (method === "action_run") window.__inputActionCalls.push(params);
    };
    const form = document.querySelector(".surface-view form.part-input-bar");
    const input = form.querySelector("textarea");
    input.focus();
    input.value = "Line one";
    input.dispatchEvent(new Event("input", { bubbles: true }));
    input.setSelectionRange(input.value.length, input.value.length);
  })()`);
  await devtools.send("Input.dispatchKeyEvent", {
    type: "keyDown",
    key: "Enter",
    code: "Enter",
    modifiers: 8,
    windowsVirtualKeyCode: 13,
    nativeVirtualKeyCode: 13,
    text: "\r",
  }, session);
  await devtools.send("Input.dispatchKeyEvent", {
    type: "keyUp",
    key: "Enter",
    code: "Enter",
    modifiers: 8,
    windowsVirtualKeyCode: 13,
    nativeVirtualKeyCode: 13,
  }, session);
  await devtools.send("Input.insertText", { text: "Line two" }, session);

  const afterShiftEnter = await evaluate(`(() => {
    const input = document.querySelector(".surface-view form.part-input-bar textarea");
    return {
      calls: window.__inputActionCalls.length,
      value: input.value,
      height: input.getBoundingClientRect().height,
    };
  })()`);
  assert.equal(afterShiftEnter.calls, 0);
  assert.equal(afterShiftEnter.value, "Line one\nLine two");
  assert.ok(afterShiftEnter.height > initial.height, `expected textarea to grow: ${JSON.stringify({ initial: initial.height, after: afterShiftEnter.height })}`);

  await devtools.send("Input.dispatchKeyEvent", {
    type: "keyDown",
    key: "Enter",
    code: "Enter",
    windowsVirtualKeyCode: 13,
    nativeVirtualKeyCode: 13,
    text: "\r",
  }, session);
  await devtools.send("Input.dispatchKeyEvent", {
    type: "keyUp",
    key: "Enter",
    code: "Enter",
    windowsVirtualKeyCode: 13,
    nativeVirtualKeyCode: 13,
  }, session);

  await until(`window.__inputActionCalls.length === 1 && document.querySelector(".surface-view form.part-input-bar textarea").value === ""`);
  const firstCall = await evaluate(`window.__inputActionCalls[0]`);
  assert.equal(firstCall.name, "surface.echo");
  assert.deepEqual(firstCall.args, { surface_id: "input-part", question: "Line one\nLine two" });

  // When the action fails, the typed text stays intact.
  await evaluate(`(() => {
    const form = document.querySelectorAll(".surface-view form.part-input-bar")[1];
    const input = form.querySelector("textarea");
    input.focus();
    input.value = "keep my draft";
    input.dispatchEvent(new Event("input", { bubbles: true }));
    form.requestSubmit();
  })()`);
  await until(`window.__inputActionCalls.length === 2 && document.querySelectorAll(".surface-view form.part-input-bar")[1].querySelector("button").disabled === false`);
  const keptValue = await evaluate(`document.querySelectorAll(".surface-view form.part-input-bar")[1].querySelector("textarea").value`);
  assert.equal(keptValue, "keep my draft");

  // Surface owned by a child agent routes PartInput action_run to that child agent.
  await evaluate(`send(0, ${JSON.stringify(
    'lua jig.tools.agent.spawn({ title = "child", prompt = \'lua jig.ui.surfaces.set("child-input", { title = "Child Ask", body = { { bundle = { ["application/vnd.jig.input+json"] = { action = "surface.echo", placeholder = "Child prompt...", label = "ChildAsk" } } } } }, { open = true })\', background = false })',
  )})`);
  await until(`document.querySelector('.surface-view textarea[placeholder="Child prompt..."]') !== null`);
  await evaluate(`(() => {
    const form = document.querySelector('.surface-view textarea[placeholder="Child prompt..."]').closest("form");
    const input = form.querySelector("textarea");
    input.value = "from child surface";
    input.dispatchEvent(new Event("input", { bubbles: true }));
    form.requestSubmit();
  })()`);
  await until(`window.__inputActionCalls.length === 3`);
  const childCall = await evaluate(`window.__inputActionCalls[2]`);
  assert.match(childCall.agent, /\/1$/);
  assert.equal(childCall.name, "surface.echo");
  assert.deepEqual(childCall.args, { text: "from child surface" });

  // A surface with one HTML frame and a bottom input bar keeps frame-fill height with the input pinned at the bottom.
  await evaluate(`send(0, ${JSON.stringify(
    'lua jig.ui.surfaces.set("frame-with-input", { title = "Thread", body = { { bundle = { ["text/html"] = "<p>hello</p>" } }, { bundle = { ["application/vnd.jig.input+json"] = { action = "surface.echo", placeholder = "Reply...", label = "Send" } } } } }, { open = true })',
  )})`);
  await until(`document.querySelector(".surface-view.frame-fill iframe.artifact-frame") !== null && document.querySelector('.surface-view textarea[placeholder="Reply..."]') !== null`);
  const fillLayout = await evaluate(`(() => {
    const view = document.querySelector(".surface-view");
    const frame = view.querySelector("iframe.artifact-frame");
    const form = view.querySelector("form.part-input-bar");
    const inputPart = form.closest(".part");
    const vr = view.getBoundingClientRect();
    const fr = frame.getBoundingClientRect();
    const ir = form.getBoundingClientRect();
    return {
      hasFrameFill: view.classList.contains("frame-fill"),
      viewHeight: vr.height,
      frameHeight: fr.height,
      inputHeight: ir.height,
      bottomGap: vr.bottom - ir.bottom,
      inputFlexGrow: getComputedStyle(inputPart).flexGrow,
    };
  })()`);
  assert.equal(fillLayout.hasFrameFill, true);
  assert.equal(fillLayout.inputFlexGrow, "0");
  assert.ok(fillLayout.frameHeight > fillLayout.viewHeight * 0.6, `expected frame to fill pane: ${JSON.stringify(fillLayout)}`);
  assert.ok(fillLayout.bottomGap >= 0 && fillLayout.bottomGap < 40, `expected input pinned near bottom: ${JSON.stringify(fillLayout)}`);

  // Long surface title in PaneHeader's surface switcher expands to available width without arbitrary truncation and switches via popover.
  const beforeLongDone = await evaluate(`paneText(0).split("done").length`);
  await evaluate(`send(0, ${JSON.stringify(
    'lua jig.ui.surfaces.set("long-title-surface", { title = "Prevent retry storms from cold image pulls in region", body = "ok" }, { open = true })',
  )})`);
  await until(`document.querySelector(".pane .header .surface-select-label")?.textContent === "Prevent retry storms from cold image pulls in region" && paneText(0).split("done").length > ${beforeLongDone} && !document.querySelector(".running")`);
  const switcherCheck = await evaluate(`(() => {
    const label = document.querySelector(".pane .header .surface-select-label");
    return { scrollWidth: label.scrollWidth, clientWidth: label.clientWidth };
  })()`);
  assert.ok(switcherCheck.scrollWidth <= switcherCheck.clientWidth + 1, `expected full title without truncation: ${JSON.stringify(switcherCheck)}`);
  await evaluate(`document.querySelector(".pane .header .surface-select").click()`);
  await until(`document.querySelectorAll(".pane .header .surface-option").length >= 2`);
  await evaluate(`[...document.querySelectorAll(".pane .header .surface-option")].find((el) => el.textContent.includes("Thread")).click()`);
  await until(`document.querySelector(".pane .header .surface-select-label")?.textContent === "Thread" && document.querySelector(".pane .header .surface-dropdown") === null`);

  // PartInput inside a transcript tool result (Body.svelte) renders and dispatches action_run.
  const beforeStoreDone = await evaluate(`paneText(0).split("done").length`);
  await evaluate(`send(0, 'lua jig.store.set("input_render_result", true)')`);
  await until(`paneText(0).split("done").length > ${beforeStoreDone} && !document.querySelector(".running")`);
  await evaluate(`send(0, "question")`);
  await until(`[...document.querySelectorAll(".tool")].some((el) => el.textContent.includes("Input card")) && !document.querySelector(".running")`);
  await evaluate(`(() => {
    const tool = [...document.querySelectorAll(".tool")].find((el) => el.textContent.includes("Input card"));
    tool.querySelector(".toggle").click();
  })()`);
  await until(`document.querySelector('.tool form.part-input-bar textarea[placeholder="Transcript ask..."]') !== null`);
  await evaluate(`(() => {
    const form = document.querySelector('.tool form.part-input-bar textarea[placeholder="Transcript ask..."]').closest("form");
    const input = form.querySelector("textarea");
    input.value = "in transcript";
    input.dispatchEvent(new Event("input", { bubbles: true }));
    form.requestSubmit();
  })()`);
  await until(`window.__inputActionCalls.length === 4`);
  const transcriptCall = await evaluate(`window.__inputActionCalls[3]`);
  assert.equal(transcriptCall.name, "surface.echo");
  assert.deepEqual(transcriptCall.args, { source: "transcript", text: "in transcript" });
  await evaluate(`send(0, 'lua jig.store.set("input_render_result", nil)')`);
});

test("surface pane reports viewport pixels and monospace cols/rows via surface_view", { skip }, async () => {
  await load();
  await evaluate(
    `send(0, ${JSON.stringify('lua jig.ui.surfaces.set("grid-view", { title = "Grid", body = "line 1\\nline 2" }, { open = true })')})`,
  );
  await until(`document.querySelector(".surface-view .surface-code") && paneText(0).includes("done")`);

  await evaluate(
    `send(0, ${JSON.stringify('lua local s = jig.ui.surfaces.get("grid-view"); print("VIEWS:" .. jig.json.encode(s and s.views or {}))')})`,
  );
  await until(`document.querySelectorAll(".tool .toggle").length >= 2 && paneText(0).split("done").length >= 3`);
  await evaluate(`[...document.querySelectorAll(".tool .toggle")].at(-1).click()`);
  await until(`paneText(0).includes("VIEWS:") && paneText(0).includes('"ui":"web"')`);
  const beforeClose = await evaluate(`paneText(0)`);
  const match = beforeClose.match(/VIEWS:(\[[^\n]*\])/);
  assert.ok(match, beforeClose);
  const views = JSON.parse(match[1]);
  assert.equal(views.length, 1);
  assert.equal(views[0].ui, "web");
  assert.ok(views[0].width > 0 && views[0].height > 0);
  assert.ok(views[0].cols > 0 && views[0].rows > 0);

  await evaluate(`[...document.querySelectorAll('button[aria-label="Close pane"]')].at(-1)?.click()`);
  await until(`!document.querySelector(".surface-view")`);
  await evaluate(
    `send(0, ${JSON.stringify('lua local s = jig.ui.surfaces.get("grid-view"); print("AFTER_CLOSE:" .. #(s and s.views or {}))')})`,
  );
  await until(`document.querySelectorAll(".tool .toggle").length >= 3 && paneText(0).split("done").length >= 4`);
  await evaluate(`[...document.querySelectorAll(".tool .toggle")].at(-1).click()`);
  await until(`paneText(0).includes("AFTER_CLOSE:0")`);
});

test("a transcript keeps its place when its pane changes width", { skip }, async () => {
  await load();
  const words = Array.from({ length: 60 }, (_, i) => `- Line ${i} ${"has words that wrap ".repeat(12)}`).join("\\n");
  await evaluate(`send(0, "${words}")`);
  await until(`paneAt(0).querySelectorAll("main li").length === 120`);
  const first = `(() => {
    const view = paneAt(0).querySelector("main").getBoundingClientRect();
    const shown = [...paneAt(0).querySelectorAll("main li")].find((line) => line.getBoundingClientRect().bottom > view.top + 4);
    return Number(shown.textContent.split(" ")[1]);
  })()`;
  await evaluate(`paneAt(0).querySelectorAll("main li")[100].scrollIntoView({ block: "start" })`);
  await until(`${first} >= 39 && ${first} <= 41`);
  await new Promise((done) => setTimeout(done, 100));
  await evaluate(`document.querySelector('header button[aria-label="Split right"]').click()`);
  await until(`document.querySelectorAll(".pane").length === 2`);
  await until(`${first} >= 38 && ${first} <= 42`);
  await evaluate(`press(1, "Close pane")`);
  await until(`document.querySelectorAll(".pane").length === 1`);
  await until(`${first} >= 38 && ${first} <= 42`);

  await evaluate(`send(0, "$ seq 1 100")`);
  const all = `[...paneAt(0).querySelectorAll("button")].find((button) => button.textContent.trim() === "Show all")`;
  await until(`paneText(0).includes("done") && paneAt(0).querySelector(".tool .toggle")`);
  await evaluate(`paneAt(0).querySelector(".tool .toggle").click()`);
  await until(all);
  await evaluate(`${all}.click()`);
  await new Promise((done) => setTimeout(done, 100));
  const line = await evaluate(first);
  await evaluate(`document.querySelector('header button[aria-label="Split right"]').click()`);
  await until(`document.querySelectorAll(".pane").length === 2`);
  await new Promise((done) => setTimeout(done, 200));
  assert.ok(Math.abs(await evaluate(first) - line) <= 1);
});

test("split dividers resize panes with mouse drag, persist across reload, and equalize on double-click", { skip }, async () => {
  await load();
  await until(`document.querySelector('header button[aria-label="Split right"]')`);
  await evaluate(`document.querySelector('header button[aria-label="Split right"]').click()`);
  await until(`document.querySelectorAll(".pane").length === 2`);
  await until(`document.querySelector(".divider.row")`);

  const before = await evaluate(`(() => {
    const panes = [...document.querySelectorAll(".pane")].map((el) => el.getBoundingClientRect().width);
    const d = document.querySelector(".divider.row").getBoundingClientRect();
    return { panes, x: d.left + d.width / 2, y: d.top + d.height / 2 };
  })()`);
  assert.ok(Math.abs(before.panes[0] - before.panes[1]) < 4);

  await devtools.send("Input.dispatchMouseEvent", {
    type: "mousePressed", x: before.x, y: before.y, button: "left", clickCount: 1,
  }, session);
  await devtools.send("Input.dispatchMouseEvent", {
    type: "mouseMoved", x: before.x + 120, y: before.y, button: "left", buttons: 1,
  }, session);
  await devtools.send("Input.dispatchMouseEvent", {
    type: "mouseReleased", x: before.x + 120, y: before.y, button: "left", clickCount: 1,
  }, session);

  const afterDrag = await evaluate(`[...document.querySelectorAll(".pane")].map((el) => el.getBoundingClientRect().width)`);
  assert.ok(afterDrag[0] - before.panes[0] > 90, `expected left pane to grow: ${before.panes[0]} -> ${afterDrag[0]}`);
  assert.ok(before.panes[1] - afterDrag[1] > 90, `expected right pane to shrink: ${before.panes[1]} -> ${afterDrag[1]}`);

  await devtools.send("Page.reload", {}, session);
  await until(`document.querySelectorAll(".pane").length === 2`);
  const afterReload = await evaluate(`[...document.querySelectorAll(".pane")].map((el) => el.getBoundingClientRect().width)`);
  assert.ok(Math.abs(afterReload[0] - afterDrag[0]) < 4);

  await evaluate(`document.querySelector(".divider.row").dispatchEvent(new MouseEvent("dblclick", { bubbles: true }))`);
  await until(`(() => {
    const w = [...document.querySelectorAll(".pane")].map((el) => el.getBoundingClientRect().width);
    return Math.abs(w[0] - w[1]) < 4;
  })()`);
});

test("a split keeps the panes that are already open", { skip }, async () => {
  await load();
  await evaluate(`paneAt(0).kept = true`);
  await evaluate(`document.querySelector('header button[aria-label="Split down"]').click()`);
  await until(`document.querySelectorAll(".pane").length === 2`);
  await evaluate(`press(0, "Split right")`);
  await until(`document.querySelectorAll(".pane").length === 3`);
  assert.equal(await evaluate(`paneAt(0).kept`), true);
});

/** The visible panes of the page, as "surface" or "agent" and the frame in percent of the area. */
const shownPanes = `[...document.querySelectorAll(".area .cell")].filter((cell) => !cell.inert).map((cell) => {
  const area = cell.parentElement.getBoundingClientRect();
  const pane = cell.getBoundingClientRect();
  const part = (value, whole) => Math.round((value / whole) * 100);
  return [
    cell.querySelector(".surface-view") ? "surface" : "agent",
    part(pane.x - area.x, area.width), part(pane.y - area.y, area.height),
    part(pane.width, area.width), part(pane.height, area.height),
  ].join(" ");
})`;

async function mouse(type, [x, y]) {
  await devtools.send("Input.dispatchMouseEvent", {
    type, x, y, button: "left", buttons: type === "mouseReleased" ? 0 : 1, clickCount: 1,
  }, session);
}

const pointIn = (selector, u, v) => evaluate(`(() => {
  const rect = (${selector}).getBoundingClientRect();
  return [rect.x + rect.width * ${u}, rect.y + rect.height * ${v}];
})()`);

/** Presses at `from` and moves to the point that `to` returns once the drag started. */
async function dragTo(from, to) {
  await mouse("mousePressed", from);
  await mouse("mouseMoved", [from[0] + 6, from[1] + 6]);
  await mouse("mouseMoved", [from[0] + 10, from[1] + 50]);
  const point = await to();
  await mouse("mouseMoved", [point[0] - 2, point[1]]);
  await mouse("mouseMoved", point);
  return point;
}

const inArea = (u, v) => () => pointIn(`document.querySelector(".area")`, u, v);
const inTabs = (u) => () => pointIn(`document.querySelector('[role="tablist"]')`, u, 0.5);
const paneHeader = (kind) => pointIn(
  `[...document.querySelectorAll(".area .cell")].find((cell) => !cell.inert && Boolean(cell.querySelector(".surface-view")) === ${kind === "surface"}).querySelector(".header")`,
  0.02, 0.2,
);

const untilPanes = (expected) => until(`${shownPanes}.join() === ${JSON.stringify(expected.join())}`);

test("panes and tabs move by drag, and Escape cancels the move", { skip }, async () => {
  await load();
  await evaluate(`document.querySelector('header button[aria-label="Split right"]').click()`);
  await until(`document.querySelectorAll(".pane").length === 2`);
  await evaluate(`draft(0, "kept draft")`);
  const split = ["agent 0 0 50 100", "agent 50 0 50 100"];
  await untilPanes(split);

  let at = await dragTo(await pointIn(`paneAt(1).querySelector(".header")`, 0.05, 0.5), inArea(0.2, 0.95));
  await until(`document.querySelector(".hole")`);
  await untilPanes(["agent 0 0 100 50", "agent 0 50 100 50"]);
  await devtools.send("Input.dispatchKeyEvent", { type: "keyDown", key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 }, session);
  await mouse("mouseReleased", at);
  await until(`!document.querySelector(".hole")`);
  await untilPanes(split);

  at = await dragTo(await pointIn(`paneAt(0).querySelector(".header")`, 0.05, 0.5), inTabs(0.8));
  await until(`document.querySelector(".tabs .slot")`);
  await mouse("mouseReleased", at);
  await until(`document.querySelectorAll('[role="tablist"] .tab').length === 2`);
  await untilPanes(["agent 0 0 100 100"]);
  assert.equal(await evaluate(`composer(0).value`), "kept draft");

  at = await dragTo(await pointIn(`document.querySelectorAll('[role="tablist"] .tab')[1]`, 0.4, 0.5), inArea(0.5, 0.05));
  await mouse("mouseReleased", at);
  await until(`!document.querySelector('[role="tablist"]')`);
  await untilPanes(["agent 0 0 100 50", "agent 0 50 100 50"]);
  assert.equal(await evaluate(`composer(0).value`), "kept draft");
});

test("a tab opens while a dragged pane stays over it", { skip }, async () => {
  await load();
  await evaluate(`document.querySelector('header button[aria-label="Split right"]').click()`);
  await until(`document.querySelectorAll(".pane").length === 2`);
  await evaluate(`press(1, "Split right")`);
  await until(`document.querySelectorAll(".pane").length === 3`);
  let at = await dragTo(await pointIn(`paneAt(0).querySelector(".header")`, 0.05, 0.5), inTabs(0.8));
  await mouse("mouseReleased", at);
  await until(`document.querySelectorAll('[role="tablist"] .tab').length === 2`);
  await until(`(() => {
    const tab = document.querySelectorAll('[role="tablist"] [role="tab"]')[0];
    tab.click();
    return tab.getAttribute("aria-selected") === "true";
  })()`);
  await untilPanes(["agent 0 0 50 100", "agent 50 0 50 100"]);

  await dragTo(await pointIn(`[...document.querySelectorAll(".area .cell")].find((cell) => !cell.inert).querySelector(".header")`, 0.05, 0.5),
    () => pointIn(`document.querySelectorAll('[role="tablist"] .tab')[1]`, 0.4, 0.5));
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[1].getAttribute("aria-selected") === "true"`);
  at = await inArea(0.95, 0.5)();
  await mouse("mouseMoved", at);
  await mouse("mouseReleased", at);
  await untilPanes(["agent 0 0 50 100", "agent 50 0 50 100"]);
  assert.equal(await evaluate(`document.querySelectorAll('[role="tablist"] [role="tab"]')[1].getAttribute("aria-selected")`), "true");
  await until(`(() => {
    const tab = document.querySelectorAll('[role="tablist"] [role="tab"]')[0];
    tab.click();
    return tab.getAttribute("aria-selected") === "true";
  })()`);
  await untilPanes(["agent 0 0 100 100"]);
});

test("a surface moves by drag without loading again", { skip }, async () => {
  await load();
  await evaluate(`send(0, ${JSON.stringify(
    'lua jig.ui.surfaces.set("moved", { title = "Moved", body = { { bundle = { ["text/html"] = "<p>frame</p>", ["text/plain"] = "frame" } } } })',
  )})`);
  await until(`document.querySelector(".surface-pill")`);
  await evaluate(`document.querySelector(".surface-pill").click()`);
  await until(`document.querySelector(".surface-item")`);
  let at = await dragTo(await pointIn(`document.querySelector(".surface-item")`, 0.2, 0.5), inArea(0.95, 0.5));
  assert.equal(await evaluate(`document.querySelector(".surface-menu")`), null);
  await mouse("mouseReleased", at);
  await until(`document.querySelector(".surface-view iframe")`);
  await untilPanes(["agent 0 0 50 100", "surface 50 0 50 100"]);
  await new Promise((done) => setTimeout(done, 200));
  await evaluate(`(window.loads = 0, document.querySelector(".surface-view iframe").addEventListener("load", () => loads++), true)`);

  at = await dragTo(await paneHeader("surface"), inArea(0.25, 0.5));
  await mouse("mouseReleased", at);
  await untilPanes(["agent 50 0 50 100", "surface 0 0 50 100"]);

  at = await dragTo(await paneHeader("surface"), inTabs(0.8));
  await mouse("mouseReleased", at);
  await untilPanes(["surface 0 0 100 100"]);

  at = await dragTo(await pointIn(`document.querySelectorAll('[role="tablist"] .tab')[1]`, 0.4, 0.5), inArea(0.5, 0.95));
  await mouse("mouseReleased", at);
  await untilPanes(["agent 0 0 100 50", "surface 0 50 100 50"]);
  assert.equal(await evaluate(`loads`), 0);
});

test("a surface removed during its drag does not open", { skip }, async () => {
  await load();
  await evaluate(`send(0, ${JSON.stringify('lua jig.ui.surfaces.set("gone", { title = "Gone", body = "text" })')})`);
  await until(`document.querySelector(".surface-pill")`);
  await evaluate(`document.querySelector(".surface-pill").click()`);
  await until(`document.querySelector(".surface-item")`);
  const at = await dragTo(await pointIn(`document.querySelector(".surface-item")`, 0.2, 0.5), inArea(0.95, 0.5));
  await until(`document.querySelector(".hole")`);
  await evaluate(`send(0, ${JSON.stringify('lua jig.ui.surfaces.set("gone", nil)')})`);
  await until(`!document.querySelector(".hole")`);
  await mouse("mouseReleased", at);
  await until(`!document.body.classList.contains("moving-pane")`);
  await untilPanes(["agent 0 0 100 100"]);
});

test("mobile header keeps title readable, surfaces menu in viewport, and pane header actions reachable", { skip }, async () => {
  await load();
  await evaluate(`send(0, ${JSON.stringify('lua jig.ui.surfaces.set("surf-a", { title = "Long Surface Title Alpha With Extra Words", body = "alpha" }, { persist = true }); jig.ui.surfaces.set("surf-b", { title = "Long Surface Title Beta With Extra Words", body = "beta" }, { persist = true })')})`);
  await until(`document.querySelector("header .surface-pill")?.textContent?.includes("(2)")`);

  await evaluate(`document.querySelector("header .title").click()`);
  await until(`document.querySelector("header .title-input")`);
  await evaluate(`(() => {
    const input = document.querySelector("header .title-input");
    input.value = "Fix mobile web UI layout issues";
    input.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  })()`);
  await until(`document.querySelector("header .title")?.textContent === "Fix mobile web UI layout issues"`);

  await devtools.send("Emulation.setDeviceMetricsOverride", {
    width: 390, height: 844, deviceScaleFactor: 2, mobile: true,
  }, session);
  try {
    await until(`document.querySelector('header button[aria-label="More actions"]')`);
    const titleRect = await evaluate(`(() => {
      const r = document.querySelector("header .title").getBoundingClientRect();
      return { left: r.left, right: r.right, width: r.width };
    })()`);
    assert.ok(titleRect.width >= 180, `expected readable mobile title width >= 180px, got ${titleRect.width}`);

    const project = await evaluate(`document.querySelector("header .subtitle").textContent.trim()`);
    assert.ok(project, "the header shows the session's directory while the agent is idle");
    assert.ok(await evaluate(`!document.querySelector("[role=tablist]") && !document.querySelector("footer .cwd")?.checkVisibility()`));

    await evaluate(`document.querySelector("header .surface-pill").click()`);
    await until(`document.querySelector(".surface-menu")`);
    const menuRect = await evaluate(`(() => {
      const r = document.querySelector(".surface-menu").getBoundingClientRect();
      return { left: r.left, right: r.right, width: r.width };
    })()`);
    assert.ok(menuRect.left >= 0, `expected surface menu left >= 0, got ${menuRect.left}`);
    assert.ok(menuRect.right <= 390, `expected surface menu right <= 390, got ${menuRect.right}`);
    assert.ok(menuRect.width >= 200, `expected surface menu width >= 200, got ${menuRect.width}`);

    // Closing the sheet ends the delete confirmation in it.
    await evaluate(`document.querySelector(".surface-menu .surface-delete").click()`);
    await until(`document.activeElement?.matches(".surface-menu .confirm-no")`);
    await evaluate(`document.activeElement.closest("dialog").querySelector(".handle").click()`);
    await until(`!document.querySelector("dialog[open] .surface-menu")`);
    await evaluate(`document.querySelector("header .surface-pill").click()`);
    await until(`document.querySelector("dialog[open] .surface-menu")`);
    assert.equal(await evaluate(`document.querySelectorAll(".surface-menu .confirm").length`), 0);

    // Open a surface and check that PaneHeader's Close pane button stays within the mobile viewport.
    await evaluate(`document.querySelector(".surface-item").click()`);
    await until(`document.querySelector(".pane .header button[aria-label='Close pane']")`);
    const paneHeader = await evaluate(`(() => {
      const close = document.querySelector(".pane .header button[aria-label='Close pane']").getBoundingClientRect();
      const select = document.querySelector(".pane .header .surface-select")?.getBoundingClientRect() ?? null;
      return {
        closeRight: close.right,
        closeWidth: close.width,
        select: select ? { left: select.left, right: select.right } : null,
      };
    })()`);
    assert.ok(paneHeader.select !== null, "expected .surface-select when 2 surfaces exist");
    assert.ok(paneHeader.select.left >= 0 && paneHeader.select.right <= 390, `expected .surface-select within viewport, got ${JSON.stringify(paneHeader.select)}`);
    assert.ok(paneHeader.closeRight <= 390, `expected Close pane right <= 390, got ${paneHeader.closeRight}`);
    assert.ok(paneHeader.closeWidth >= 20, `expected Close pane visible, got width ${paneHeader.closeWidth}`);

    // Secondary actions remain reachable via the mobile More menu and stay in viewport.
    await evaluate(`document.querySelector('header button[aria-label="More actions"]').click()`);
    await until(`document.querySelector(".more-menu")`);
    const moreRect = await evaluate(`(() => {
      const r = document.querySelector(".more-menu").getBoundingClientRect();
      return { left: r.left, right: r.right };
    })()`);
    assert.ok(moreRect.left >= 0 && moreRect.right <= 390, `expected More menu within viewport, got ${JSON.stringify(moreRect)}`);

    await evaluate(`document.querySelector('.more-menu button[data-action="session-info"]').click()`);
    await until(`document.querySelector("dialog.session-info[open]")`);
    await evaluate(`document.querySelector('dialog.session-info button[aria-label="Close session info"]').click()`);
    await until(`!document.querySelector("dialog.session-info[open]")`);

    await evaluate(`document.querySelector('header button[aria-label="More actions"]').click()`);
    await until(`document.querySelector(".more-menu")`);
    await evaluate(`document.querySelector('.more-menu button[data-action="settings"]').click()`);
    await until(`document.querySelector("dialog.settings[open]")`);
    const settingsRect = await evaluate(`(() => {
      const r = document.querySelector("dialog.settings").getBoundingClientRect();
      return { left: r.left, right: r.right };
    })()`);
    assert.ok(settingsRect.left >= 0 && settingsRect.right <= 390, `expected Settings within viewport, got ${JSON.stringify(settingsRect)}`);
    await evaluate(`document.querySelector('dialog.settings button[aria-label="Close settings"]').click()`);
    await until(`!document.querySelector("dialog.settings[open]")`);

    // Close the surface pane back to the agent pane.
    await evaluate(`document.querySelector(".pane .header button[aria-label='Close pane']").click()`);
    await until(`!document.querySelector(".surface-view")`);
  } finally {
    await devtools.send("Emulation.clearDeviceMetricsOverride", {}, session);
  }
});

test("each delete confirmation focuses Cancel, and Escape returns to its button", { skip }, async () => {
  await load();
  await evaluate(`send(0, "ping")`);
  await until(`paneText(0).includes("pong") && document.querySelector(".unload-session")`);
  await evaluate(`document.querySelector(".unload-session").click()`);
  await until(`document.querySelector('.session-row button[aria-label="Delete session"]')`);
  await load();
  await evaluate(`send(0, ${JSON.stringify('lua jig.ui.surfaces.set("esc-a", { title = "Alpha", body = "alpha" }, { persist = true, open = true })')})`);
  await until(`document.querySelector(".pane .header .surface-delete")`);
  const escape = async () => {
    for (const type of ["keyDown", "keyUp"]) {
      await devtools.send("Input.dispatchKeyEvent", { type, key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 }, session);
    }
  };
  for (const [open, trash] of [
    ["", '.session-row button[aria-label="Delete session"]'],
    ["", ".pane .header .surface-delete"],
    ["header .surface-pill", "header .surface-menu .surface-delete"],
  ]) {
    if (open) await evaluate(`document.querySelector(${JSON.stringify(open)}).click()`);
    await until(`document.querySelector(${JSON.stringify(trash)})`);
    await evaluate(`(window.trash = document.querySelector(${JSON.stringify(trash)})).focus(), window.trash.click()`);
    await until(`document.activeElement?.matches(".confirm .confirm-no")`);
    await escape();
    await until(`!document.querySelector(".confirm")`);
    assert.equal(await evaluate(`document.activeElement === window.trash`), true, trash);
  }
  assert.ok(await evaluate(`Boolean(document.querySelector("header .surface-menu"))`), "the menu stays open");
});

test("surfaces menu and pane header trash buttons confirm before deleting a surface and close its pane", { skip }, async () => {
  await load();
  await evaluate(`send(0, ${JSON.stringify('lua jig.ui.surfaces.set("trash-a", { title = "Alpha Surface", body = "alpha" }, { persist = true, open = true }); jig.ui.surfaces.set("trash-b", { title = "Beta Surface", body = "beta" }, { persist = true, open = true })')})`);
  await until(`document.querySelector("header .surface-pill")?.textContent?.includes("(2)")`);
  await until(`document.querySelector(".surface-view")`);

  // Clicking the pane header trash button confirms inline; Cancel keeps the surface.
  await evaluate(`document.querySelector('.pane .header .surface-delete[aria-label="Delete surface Beta Surface"]').click()`);
  await until(`document.querySelector(".pane .header .confirm")`);
  await evaluate(`document.querySelector(".pane .header .confirm .confirm-no").click()`);
  await until(`!document.querySelector(".pane .header .confirm")`);
  assert.equal(await evaluate(`document.querySelector("header .surface-pill")?.textContent?.includes("(2)")`), true);

  // Confirming Delete in the pane header removes Beta Surface and closes its pane.
  await evaluate(`document.querySelector('.pane .header .surface-delete[aria-label="Delete surface Beta Surface"]').click()`);
  await until(`document.querySelector(".pane .header .confirm .confirm-yes")`);
  await evaluate(`document.querySelector(".pane .header .confirm .confirm-yes").click()`);
  await until(`document.querySelector("header .surface-pill")?.textContent?.includes("(1)")`);
  await until(`!document.querySelector(".surface-view")`);

  // Surfaces menu trash button still confirms before deleting remaining surfaces.
  await evaluate(`document.querySelector("header .surface-pill").click()`);
  await until(`document.querySelectorAll("header .surface-row").length === 1`);
  await evaluate(`document.querySelector('header .surface-delete[aria-label="Delete surface Alpha Surface"]').click()`);
  await until(`document.querySelector("header .confirm")`);
  await evaluate(`document.querySelector("header .confirm .confirm-no").click()`);
  await until(`!document.querySelector("header .confirm")`);
  assert.equal(await evaluate(`document.querySelectorAll("header .surface-row").length`), 1);

  await evaluate(`document.querySelector('header .surface-delete[aria-label="Delete surface Alpha Surface"]').click()`);
  await until(`document.querySelector("header .confirm .confirm-yes")`);
  await evaluate(`document.querySelector("header .confirm .confirm-yes").click()`);
  await until(`!document.querySelector("header .surface-pill")`);
  await until(`!document.querySelector("header .surface-menu")`);
});

test("tabs reorder by drag, sessions open in new tabs, and unread replies show done dots", { skip }, async () => {
  await load();
  await evaluate(`send(0, "ping")`);
  await until(`paneText(0).includes("pong") && location.hash.length > 1`);
  const firstId = await evaluate(`decodeURIComponent(location.hash.slice(1))`);
  await until(`document.querySelector('.session[data-session=${JSON.stringify(firstId)}]')?.closest(".session-row")?.querySelector(".live.none")`);

  // Create a second session in the focused pane so the first session is in the sidebar.
  await evaluate(`location.hash = "new"`);
  await until(`!paneText(0).includes("pong")`);
  await evaluate(`send(0, "second tab seed")`);
  await until(`paneText(0).includes("second tab seed") && location.hash.length > 1`);
  const secondId = await evaluate(`decodeURIComponent(location.hash.slice(1))`);
  assert.notEqual(firstId, secondId);

  // Idle loaded sessions keep normal styling with no dot.
  await until(`document.querySelector('.session-row:has(.session[data-session=${JSON.stringify(firstId)}]) .live.none')`);
  const idleRow = await evaluate(`(() => {
    const row = document.querySelector('.session[data-session=${JSON.stringify(firstId)}]')?.closest(".session-row");
    return {
      unloaded: row?.classList.contains("unloaded") ?? null,
      dotNone: Boolean(row?.querySelector(".live.none")),
      dotDone: Boolean(row?.querySelector(".live.done")),
    };
  })()`);
  assert.deepEqual(idleRow, { unloaded: false, dotNone: true, dotDone: false });

  // Middle-clicking the first session opens it in a new tab while keeping Tab 1 on the second session.
  await evaluate(`(() => {
    const btn = document.querySelector('.session[data-session=${JSON.stringify(firstId)}]');
    btn.dispatchEvent(new MouseEvent("auxclick", { bubbles: true, button: 1 }));
  })()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]').length === 2`);
  await until(`paneText(1).includes("pong") && (paneAt(0)?.querySelector(".list")?.textContent ?? "").includes("second tab seed")`);

  // Hover "Open in new tab" button opens a third tab.
  const openInTab = `document.querySelector('.session-row:has(.session[data-session=${JSON.stringify(secondId)}]) .tab-session')`;
  await until(openInTab);
  await evaluate(`${openInTab}.click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]').length === 3`);

  // Drag Tab 3 across Tab 1 to reorder it to index 0, verifying visual drag offset and sibling shift.
  const dragState = await evaluate(`(async () => {
    const tabs = [...document.querySelectorAll('[role="tablist"] [role="tab"]')];
    const from = tabs[2].getBoundingClientRect();
    const to = tabs[0].getBoundingClientRect();
    tabs[2].dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, button: 0, clientX: from.left + from.width / 2, clientY: from.top + from.height / 2 }));
    window.dispatchEvent(new PointerEvent("pointermove", { bubbles: true, clientX: from.left + from.width / 2 - 12, clientY: from.top + from.height / 2 }));
    await new Promise((resolve) => requestAnimationFrame(resolve));
    const lifted = document.querySelector('[role="tablist"] .tab.dragging');
    const liftedTransform = lifted?.style.transform ?? "";
    window.dispatchEvent(new PointerEvent("pointermove", { bubbles: true, clientX: to.left + 2, clientY: to.top + to.height / 2 }));
    const shifted = [...document.querySelectorAll('[role="tablist"] .tab:not(.dragging)')].some((el) => el.style.transition.includes("transform"));
    window.dispatchEvent(new PointerEvent("pointerup", { bubbles: true, clientX: to.left + 2, clientY: to.top + to.height / 2 }));
    return { lifted: Boolean(lifted), liftedTransform, shifted };
  })()`);
  assert.equal(dragState.lifted, true);
  assert.match(dragState.liftedTransform, /translateX\(/);
  assert.equal(dragState.shifted, true);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[0].getAttribute("aria-selected") === "true"`);

  // Close the extra duplicate tab so Tab 1 holds secondId and Tab 2 holds firstId.
  await evaluate(`document.querySelector('button[aria-label="Close tab 1"]').click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]').length === 2`);
  await evaluate(`document.querySelectorAll('[role="tablist"] [role="tab"]')[0].click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[0].getAttribute("aria-selected") === "true"`);

  // Start a slow reply in Tab 2, switch back to Tab 1, and wait for the reply to finish unread.
  await evaluate(`document.querySelectorAll('[role="tablist"] [role="tab"]')[1].click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[1].getAttribute("aria-selected") === "true"`);
  await evaluate(`send(1, "$ sleep 0.4")`);
  await evaluate(`document.querySelectorAll('[role="tablist"] [role="tab"]')[0].click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[0].getAttribute("aria-selected") === "true"`);
  await until(`document.querySelectorAll('[role="tablist"] .tab')[1]?.querySelector(".tab-dot.done")`);
  await until(`document.querySelector('.session[data-session=${JSON.stringify(firstId)}] .live.done')`);

  // Switching to Tab 2 by clicking its session in the sidebar focuses Tab 2 instead of replacing Tab 1,
  // and clears the unread dot on both the tab and the sidebar row.
  await evaluate(`document.querySelector('.session[data-session=${JSON.stringify(firstId)}]').click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[1].getAttribute("aria-selected") === "true"`);
  await until(`!document.querySelectorAll('[role="tablist"] .tab')[1]?.querySelector(".tab-dot.done")`);
  await until(`!document.querySelector('.session[data-session=${JSON.stringify(firstId)}] .live.done')`);
  assert.equal(
    await evaluate(`(paneAt(0)?.querySelector(".list")?.textContent ?? "").includes("second tab seed")`),
    true,
  );

  // Clean up Tab 2 so later tests start from a single tab.
  await evaluate(`document.querySelector('button[aria-label="Close tab 2"]').click()`);
  await until(`!document.querySelector('[role="tablist"]')`);

  // Clicking a child agent in the sidebar focuses its existing tab instead of replacing the root tab,
  // and open sessions keep their child agent trees visible even while viewing another session's tab.
  await evaluate(`send(0, "agent")`);
  await until(`document.querySelector('.finished-toggle') || document.querySelector('.session.agent')`);
  await evaluate(`if (!document.querySelector('.session.agent')) document.querySelector('.finished-toggle')?.click()`);
  await until(`document.querySelector('.session.agent')`);
  await evaluate(`(() => {
    const btn = document.querySelector('.session.agent');
    btn.dispatchEvent(new MouseEvent("auxclick", { bubbles: true, button: 1 }));
  })()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]').length === 2`);
  await evaluate(`document.querySelectorAll('[role="tablist"] [role="tab"]')[0].click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[0].getAttribute("aria-selected") === "true"`);
  await evaluate(`if (!document.querySelector('.session.agent')) document.querySelector('.finished-toggle')?.click()`);
  await until(`document.querySelector('.session.agent')`);
  await evaluate(`document.querySelector('.session.agent').click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[1].getAttribute("aria-selected") === "true"`);
  // Tab 1 still holds the root session (not replaced with the child agent).
  await until(`(paneAt(0)?.querySelector(".list")?.textContent ?? "").includes("second tab seed")`);
  // Open firstId in Tab 3; secondId's child agent tree remains visible in the sidebar while Tab 3 is active.
  await evaluate(`document.querySelector('.session-row:has(.session[data-session=${JSON.stringify(firstId)}]) .tab-session').click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]').length === 3`);
  await until(`document.querySelector('.session.agent')`);
  // Clicking that child agent from Tab 3 jumps straight back to Tab 2 without modifying Tab 3.
  await evaluate(`document.querySelector('.session.agent').click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]')[1].getAttribute("aria-selected") === "true"`);
  await evaluate(`document.querySelector('button[aria-label="Close tab 3"]').click()`);
  await until(`document.querySelectorAll('[role="tablist"] [role="tab"]').length === 2`);
  await evaluate(`document.querySelector('button[aria-label="Close tab 2"]').click()`);
  await until(`!document.querySelector('[role="tablist"]')`);
});

test("a reconnect preserves the visible transcript, scroll position, and open tools without flashing empty", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ seq 1 200")`);
  await until(`paneText(0).includes("done") && document.querySelector(".tool .toggle")`);
  await evaluate(`send(0, "$ seq 1 300")`);
  await until(`document.querySelectorAll(".tool .toggle").length === 2 && paneText(0).split("done").length === 3`);
  await evaluate(`document.querySelector(".tool .toggle").click()`);
  await until(`document.querySelector(".tool .output .footer button")`);
  await evaluate(`document.querySelector(".tool .output .footer button").click()`);
  await until(`document.querySelector("#transcript").scrollHeight > document.querySelector("#transcript").clientHeight + 500`);

  const label = `document.querySelector(".jump")?.textContent.trim()`;
  await evaluate(`(() => {
    const el = document.querySelector("#transcript");
    el.scrollTop = el.scrollHeight;
  })()`);
  await until(`!document.querySelector(".jump")`);
  await evaluate(`document.querySelector("#transcript").scrollTop = 120`);
  await until(`${label} === "Jump to bottom"`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  const beforeTop = await evaluate(`document.querySelector("#transcript").scrollTop`);
  assert.ok(beforeTop >= 100 && beforeTop <= 140, `expected scrollTop near 120, got ${beforeTop}`);

  await evaluate(`(() => {
    const list = document.querySelector("#transcript .list");
    window.__reconnect = { minChildren: list.children.length, replaysEnded: 0, observer: null };
    const observer = new MutationObserver(() => {
      window.__reconnect.minChildren = Math.min(window.__reconnect.minChildren, list.children.length);
    });
    observer.observe(list, { childList: true });
    window.__reconnect.observer = observer;
    window.onReceive = ({ method }) => {
      if (method === "replay_ended") window.__reconnect.replaysEnded += 1;
    };
    [...streams][0].close();
  })()`);

  await until(`window.__reconnect.replaysEnded >= 1`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);

  const after = await evaluate(`(() => {
    window.__reconnect.observer.disconnect();
    return {
      minChildren: window.__reconnect.minChildren,
      scrollTop: document.querySelector("#transcript").scrollTop,
      jump: document.querySelector(".jump")?.textContent.trim() ?? null,
      openTools: document.querySelectorAll(".tool .output").length,
    };
  })()`);
  assert.ok(after.minChildren > 0, `transcript flashed empty during reconnect (minChildren=${after.minChildren})`);
  assert.equal(after.scrollTop, beforeTop, `scrollTop jumped across reconnect (${beforeTop} -> ${after.scrollTop})`);
  assert.equal(after.jump, "Jump to bottom");
  assert.equal(after.openTools, 1);
});

test("footer status line shows a ticking elapsed counter while a turn has an activity", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ sleep 30")`);
  await until(`document.querySelector('footer .status.working') && document.querySelector('.tool .actions button[aria-label="Stop"]')`);

  const first = await evaluate(`document.querySelector('footer .status.working')?.textContent.trim() ?? ""`);
  assert.match(first, /^.+ · \d+s$/, `expected activity with elapsed time, got: ${JSON.stringify(first)}`);
  const firstSeconds = Number(first.match(/ · (\d+)s$/)[1]);

  await until(`(() => {
    const text = document.querySelector('footer .status.working')?.textContent.trim() ?? "";
    const match = text.match(/ · (\\d+)s$/);
    return match != null && Number(match[1]) > ${firstSeconds};
  })()`);

  await evaluate(`document.querySelector('.tool .actions button[aria-label="Stop"]').click()`);
  await until(`document.querySelector('footer .status')?.textContent.trim() === "Ready"`);
});

test("tabbed surface switches panels by click and keyboard and preserves nested fold state across updates", { skip }, async () => {
  await load();
  const makeSurface = (rev) =>
    `lua local lines = {}; for i = 1, 80 do lines[i] = "Overview v${rev} line " .. i end; jig.ui.surfaces.set("tab-surf", { title = "Design", body = { { id = "views", layout = "tabs", parts = { { id = "overview", title = "Overview", bundle = { ["text/plain"] = table.concat(lines, "\\n") }, parts = { { id = "details", title = "Details", fold = "collapsed", bundle = { ["text/plain"] = "Hidden detail v${rev}" } } } }, { id = "arch", title = "Architecture", bundle = { ["text/plain"] = "Arch body v${rev}" } }, { id = "logs", title = "Logs", bundle = { ["text/plain"] = "Logs body v${rev}" } } } } } }, { open = true })`;

  await evaluate(`send(0, ${JSON.stringify(makeSurface(1))})`);
  await until(`document.querySelectorAll('.surface-view [role="tab"]').length === 3`);

  const initial = await evaluate(`(() => {
    const tabs = [...document.querySelectorAll('.surface-view [role="tab"]')].map((el) => ({
      text: el.textContent.trim(),
      selected: el.getAttribute("aria-selected"),
      id: el.id,
      controls: el.getAttribute("aria-controls"),
    }));
    const panels = [...document.querySelectorAll('.surface-view [role="tabpanel"]')].map((el) => ({
      hidden: el.hidden,
      text: el.textContent,
      id: el.id,
      labelledBy: el.getAttribute("aria-labelledby"),
    }));
    return { tabs, panels };
  })()`);
  assert.deepEqual(
    initial.tabs.map(({ text, selected }) => ({ text, selected })),
    [
      { text: "Overview", selected: "true" },
      { text: "Architecture", selected: "false" },
      { text: "Logs", selected: "false" },
    ],
  );
  assert.equal(initial.panels.length, 1);
  assert.equal(initial.panels[0].hidden, false);
  assert.ok(initial.tabs[0].id.length > 0);
  assert.equal(initial.tabs[0].controls, initial.panels[0].id);
  assert.equal(initial.panels[0].labelledBy, initial.tabs[0].id);
  assert.ok(initial.panels[0].text.includes("Overview v1 line 1"));

  await evaluate(`document.querySelector('.surface-view [role="tabpanel"] details summary').click()`);
  await until(`document.querySelector('.surface-view [role="tabpanel"] details')?.open === true`);
  await until(`document.querySelector('.surface-view').scrollHeight > document.querySelector('.surface-view').clientHeight + 200`);
  await evaluate(`document.querySelector('.surface-view').scrollTop = 180`);
  const beforeScroll = await evaluate(`document.querySelector('.surface-view').scrollTop`);
  assert.ok(beforeScroll >= 150, `expected scrolled overview, got ${beforeScroll}`);

  await evaluate(`document.querySelectorAll('.surface-view [role="tab"]')[1].click()`);
  await until(`document.querySelectorAll('.surface-view [role="tab"]')[1].getAttribute("aria-selected") === "true"`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);
  const archScroll = await evaluate(`document.querySelector('.surface-view').scrollTop`);
  assert.equal(archScroll, 0);

  const afterClick = await evaluate(`(() => {
    const panels = [...document.querySelectorAll('.surface-view [role="tabpanel"]')].map((el) => ({
      hidden: el.hidden,
      text: el.textContent,
    }));
    return {
      panelCount: panels.length,
      firstHidden: panels[0].hidden,
      secondHidden: panels[1].hidden,
      secondText: panels[1].text,
    };
  })()`);
  assert.equal(afterClick.panelCount, 2);
  assert.equal(afterClick.firstHidden, true);
  assert.equal(afterClick.secondHidden, false);
  assert.ok(afterClick.secondText.includes("Arch body v1"));

  await evaluate(`send(0, ${JSON.stringify(makeSurface(2))})`);
  await until(`(() => {
    const visible = [...document.querySelectorAll('.surface-view [role="tabpanel"]')].find((el) => !el.hidden);
    return visible?.textContent.includes("Arch body v2") ?? false;
  })()`);

  await evaluate(`(() => {
    const tab = document.querySelectorAll('.surface-view [role="tab"]')[1];
    tab.focus();
    tab.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }));
  })()`);
  await until(`document.querySelectorAll('.surface-view [role="tab"]')[2].getAttribute("aria-selected") === "true"`);

  await evaluate(`(() => {
    const tab = document.querySelectorAll('.surface-view [role="tab"]')[2];
    tab.focus();
    tab.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowLeft", bubbles: true }));
  })()`);
  await until(`document.querySelectorAll('.surface-view [role="tab"]')[1].getAttribute("aria-selected") === "true"`);

  await evaluate(`(() => {
    const tab = document.querySelectorAll('.surface-view [role="tab"]')[1];
    tab.focus();
    tab.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowLeft", bubbles: true }));
  })()`);
  await until(`document.querySelectorAll('.surface-view [role="tab"]')[0].getAttribute("aria-selected") === "true"`);
  await evaluate(`new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)))`);

  const restored = await evaluate(`(() => {
    const details = document.querySelector('.surface-view [role="tabpanel"]:not([hidden]) details');
    return {
      open: details?.open ?? false,
      text: details?.textContent ?? "",
      scrollTop: document.querySelector('.surface-view').scrollTop,
    };
  })()`);
  assert.equal(restored.open, true);
  assert.ok(restored.text.includes("Hidden detail v2"));
  assert.equal(restored.scrollTop, beforeScroll);
});

test("a pane whose connection closed reconnects after a delay, or when the page becomes visible or online", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ echo kept")`);
  await until(`paneText(0).includes("done") && paneAll(0).includes("Ready")`);
  await evaluate(`[...streams][0].close()`);
  await until(`paneAll(0).includes("Reconnecting")`);
  await until(`paneAll(0).includes("Ready") && streams.size === 1`);
  // Without the delayed attempt, only the event can reconnect the pane.
  await evaluate(`(() => {
    const later = window.setTimeout;
    window.setTimeout = (run, ms, ...args) => (ms === 500 ? 0 : later(run, ms, ...args));
  })()`);
  for (const wake of [
    `document.dispatchEvent(new Event("visibilitychange"))`,
    `window.dispatchEvent(new Event("online"))`,
  ]) {
    await evaluate(`[...streams][0].close()`);
    await until(`paneAll(0).includes("Reconnecting") && streams.size === 0`);
    await evaluate(wake);
    assert.ok(await evaluate(`paneText(0).includes("$ echo kept")`), "the transcript stays while the pane reconnects");
    await until(`paneAll(0).includes("Ready")`);
    assert.equal(await evaluate(`streams.size`), 1);
  }
  await evaluate(`send(0, "$ echo after")`);
  await until(`paneText(0).split("done").length === 3`);
});

test("the page links an app icon and a manifest that keeps the page's URL as the start URL", { skip }, async () => {
  await load();
  const app = await evaluate(`(async () => {
    const link = document.querySelector('link[rel="manifest"]');
    const response = await fetch(link.href);
    const manifest = await response.json();
    const sizes = [];
    for (const icon of [document.querySelector('link[rel="apple-touch-icon"]').href, ...manifest.icons.map(({ src }) => new URL(src, link.href).href)]) {
      const image = new Image();
      image.src = icon;
      await image.decode();
      sizes.push(image.naturalWidth);
    }
    return { type: response.headers.get("content-type"), manifest, sizes };
  })()`);
  assert.equal(app.type, "application/manifest+json");
  assert.equal(app.manifest.display, "standalone");
  assert.equal(app.manifest.start_url, undefined);
  assert.deepEqual(app.sizes, [180, 512]);
});

test("the header is an opaque bar that sticks to the top edge on a phone", { skip }, async () => {
  await onPhone(async () => {
    await load();
    const bar = (selector) => evaluate(`(() => {
      const header = document.querySelector(${JSON.stringify(selector)});
      const { position, top, backgroundColor } = getComputedStyle(header);
      const rect = header.getBoundingClientRect();
      const page = getComputedStyle(document.body).backgroundColor;
      return { position, top, opaque: backgroundColor === page, y: rect.top, width: rect.width };
    })()`);
    const expected = { position: "sticky", top: "0px", opaque: true, y: 0, width: 390 };
    assert.deepEqual(await bar(".main header"), expected);
    await evaluate(`document.querySelector('header button[aria-label="Back to sessions"]').click()`);
    await until(`document.querySelector(".home header")`);
    assert.deepEqual(await bar(".home header"), expected);
  });
});

test("on a phone the session list is a full screen, and back returns to it from a session", { skip }, async () => {
  await onPhone(async () => {
    await load();
    await evaluate(`tapSend("ping")`);
    await until(`paneText(0).includes("pong")`);
    const opened = await evaluate(`location.hash.slice(1)`);
    assert.equal(await evaluate(`document.querySelector("aside, .home")`), null);

    await evaluate(`document.querySelector('header button[aria-label="Back to sessions"]').click()`);
    await until(`document.querySelector(".home")`);
    const size = await evaluate(`(({ width, height }) => ({ width, height }))(document.querySelector(".home").getBoundingClientRect())`);
    assert.deepEqual(size, { width: 390, height: 844 });
    assert.ok(await evaluate(`document.querySelector(".main").inert`));

    const row = `document.querySelector('.home [data-session=${JSON.stringify(opened)}]')`;
    await until(row);
    assert.ok(await evaluate(`${row}.getBoundingClientRect().height >= 44`));
    const project = `document.querySelector(".home .project")`;
    await until(`${project}?.closest("section").contains(${row})`);
    assert.ok(await evaluate(`${project}.getBoundingClientRect().height >= 44`));
    await evaluate(`${project}.click()`);
    await until(`!${row} && ${project}.ariaExpanded === "false"`);
    await evaluate(`${project}.click()`);
    await until(row);
    await evaluate(`${row}.click()`);
    await until(`!document.querySelector(".home") && location.hash.slice(1) === ${JSON.stringify(opened)}`);
    assert.ok(await evaluate(`paneText(0).includes("pong")`));

    await evaluate(`history.back()`);
    await until(`document.querySelector(".home")`);
    await evaluate(`history.forward()`);
    await until(`!document.querySelector(".home") && location.hash.slice(1) === ${JSON.stringify(opened)}`);

    await evaluate(`document.querySelector('header button[aria-label="Back to sessions"]').click()`);
    await until(`document.querySelector(".home")`);
    await devtools.send("Page.reload", {}, session);
    await until(`document.readyState === "complete" && document.querySelector(".home")`);
  });
});

test("the session list marks idle sessions with jobs, and a phone lists loaded sessions first", { skip }, async () => {
  await load();
  await evaluate(`send(0, "$ sleep 31")`);
  const background = `document.querySelector('.tool .actions button[aria-label="Run in background"]')`;
  await until(background);
  await evaluate(`${background}.click()`);
  const busy = await evaluate(`location.hash.slice(1)`);
  const side = (id) => `document.querySelector('aside .session[data-session=${JSON.stringify(id)}]')`;
  await until(`${side(busy)}?.querySelector(".live.jobs .mark.background") && ${side(busy)}.textContent.includes("1 job running")`);
  assert.equal(await evaluate(`Math.round(${side(busy)}.querySelector(".live.jobs .ring").getBoundingClientRect().width)`), 8);
  const offCenter = await evaluate(`(() => {
    const middle = (part) => {
      const box = ${side(busy)}.querySelector(part).getBoundingClientRect();
      return box.top + box.height / 2;
    };
    return Math.abs(middle(".live.jobs .ring") - middle(".name"));
  })()`);
  assert.ok(offCenter <= 1, `the ring is ${offCenter}px from the middle of the name`);
  await evaluate(`document.querySelector('header button[aria-label="New tab"]').click()`);
  await until(`document.querySelectorAll('[role="tablist"] .tab')[0]?.querySelector(".tab-dot.jobs .mark.background")`);
  assert.equal(
    await evaluate(`Math.round(document.querySelectorAll('[role="tablist"] .tab')[0].querySelector(".tab-dot.jobs .ring").getBoundingClientRect().width)`),
    8,
  );
  await evaluate(`document.querySelectorAll('[role="tablist"] .tab .close')[1].click()`);
  await until(`!document.querySelector('[role="tablist"] .tab') && paneText(0).includes("sleep 31")`);

  await evaluate(`location.hash = "new"`);
  await until(`!paneText(0).includes("sleep 31")`);
  await evaluate(`send(0, "unloaded session")`);
  await until(`paneText(0).includes("unloaded session") && location.hash.length > 1`);
  const unloaded = await evaluate(`location.hash.slice(1)`);
  const unload = `${side(unloaded)}?.closest(".session-row").querySelector(".unload-session")`;
  await until(unload);
  await evaluate(`${unload}.click()`);
  await until(`${side(unloaded)}?.closest(".session-row").classList.contains("unloaded")`);

  await onPhone(async () => {
    await load();
    await evaluate(`document.querySelector('header button[aria-label="Back to sessions"]').click()`);
    const row = (id) => `document.querySelector('.home [data-session=${JSON.stringify(id)}]')`;
    await until(`${row(busy)}?.querySelector(".dot .mark.background")`);
    assert.equal(await evaluate(`Math.round(${row(busy)}.querySelector(".dot .ring").getBoundingClientRect().width)`), 10);
    await until(`${row(unloaded)} || (document.querySelectorAll(".home .more").forEach((more) => {
      if (more.textContent !== "Show less") more.click();
    }), false)`);
    assert.equal(await evaluate(`${row(busy)}.querySelector(".detail").textContent`), "1 job running");
    assert.ok(await evaluate(`${row(busy)}.closest("section").querySelector(".project")`), "the session stays in its project");
    assert.equal(await evaluate(`${row(busy)}.classList.contains("unloaded")`), false);
    assert.equal(await evaluate(`${row(unloaded)}.classList.contains("unloaded")`), true);
    assert.ok(await evaluate(`${row(busy)}.compareDocumentPosition(${row(unloaded)}) & Node.DOCUMENT_POSITION_FOLLOWING`));
  });
});

test("on a phone a child agent is a screen after its session", { skip }, async () => {
  await onPhone(async () => {
    await load();
    const root = await evaluate(`location.hash.slice(1)`);
    await evaluate(`tapSend("agent")`);
    const link = `document.querySelector('.pane button[title^="Open child agent"]')`;
    const back = (label) => evaluate(`document.querySelector('header button[aria-label="${label}"]').click()`);
    const onChild = `decodeURIComponent(location.hash.slice(1)) === ${JSON.stringify(`${root}/1`)} && document.querySelector('header button[aria-label="Show the main agent"]')`;
    const onRoot = `location.hash.slice(1) === ${JSON.stringify(root)} && document.querySelector('header button[aria-label="Back to sessions"]')`;
    for (const open of [`${link}.click()`, `location.hash = ${JSON.stringify(`${root}/1`)}`]) {
      await until(link);
      await evaluate(open);
      await until(onChild);
      await evaluate(`history.back()`);
      await until(onRoot);
      await until(link);
      await evaluate(open);
      await until(onChild);
      await back("Show the main agent");
      await until(onRoot);
    }
    await back("Back to sessions");
    await until(`document.querySelector(".home")`);
  });
});

test("a swipe on a session in the phone list shows its actions", { skip }, async () => {
  await onPhone(async () => {
    await load();
    await evaluate(`tapSend("ping")`);
    await until(`paneText(0).includes("pong")`);
    const id = await evaluate(`location.hash.slice(1)`);
    await evaluate(`document.querySelector('header button[aria-label="Back to sessions"]').click()`);
    const row = `document.querySelector('.home [data-session=${JSON.stringify(id)}]')`;
    await until(row);
    const actions = `[...${row}.closest(".row").querySelectorAll(".actions button")]`;
    const reachable = (label) => `(() => {
      const button = ${actions}.find((button) => button.ariaLabel === ${JSON.stringify(label)});
      const r = button?.getBoundingClientRect();
      return Boolean(r) && document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2)?.closest("button") === button;
    })()`;
    const drag = async () => {
      await until(`!document.documentElement.matches(":active-view-transition")`);
      await evaluate(`${row}.scrollIntoView({ block: "center" })`);
      const y = await evaluate(`(({ top, height }) => top + height / 2)(${row}.getBoundingClientRect())`);
      await swipe({ x: 340, y }, { x: 80, y });
    };
    assert.equal(await evaluate(reachable("Pin session")), false);
    await drag();
    await until(reachable("Pin session"));
    assert.equal(await evaluate(`Boolean(document.querySelector(".home"))`), true, "a swipe does not open the session");
    await evaluate(`${actions}.find((button) => button.ariaLabel === "Pin session").click()`);
    await until(`${row}.closest("section").querySelector("h2").textContent === "Pinned"`);
    await drag();
    await until(reachable("Archive session"));
    await evaluate(`${actions}.find((button) => button.ariaLabel === "Archive session").click()`);
    await until(`!${row}`);
  });
});

test("dragging a sheet moves it, and releasing it closes or restores it", { skip }, async () => {
  await onPhone(async () => {
    await load();
    const sheet = `document.querySelector('dialog.sheet[aria-label="More actions"]')`;
    const settled = `${sheet}.open && ${sheet}.getAnimations().length === 0`;
    const top = () => evaluate(`${sheet}.getBoundingClientRect().top`);
    const touch = (type, y) =>
      devtools.send("Input.dispatchTouchEvent", { type, touchPoints: y == null ? [] : [{ x: 195, y }] }, session);
    const open = async () => {
      await evaluate(`document.querySelector('.pane header button[aria-label="More actions"], header button[aria-label="More actions"]').click()`);
      await until(settled);
      return top();
    };
    const drag = async (from, by) => {
      await touch("touchStart", from);
      for (let step = 1; step <= 6; step++) await touch("touchMove", from + (by * step) / 6);
      await new Promise((resolve) => setTimeout(resolve, 200));
    };

    const rest = await open();
    await drag(rest + 12, 40);
    assert.ok((await top()) > rest + 20, "the sheet follows the handle down");
    await touch("touchEnd");
    await until(`${settled} && Math.abs(${sheet}.getBoundingClientRect().top - ${rest}) < 1`);

    await drag(rest + 12, -120);
    const raised = await top();
    assert.ok(raised < rest && raised > rest - 60, `the sheet resists a drag up: ${rest} to ${raised}`);
    await touch("touchEnd");
    await until(`${settled} && Math.abs(${sheet}.getBoundingClientRect().top - ${rest}) < 1`);

    for (const from of [12, 90]) {
      if (!(await evaluate(`${sheet}.open`))) await open();
      await drag(rest + from, 130);
      await touch("touchEnd");
      await until(`!${sheet}.open`);
      assert.equal(await evaluate(`Boolean(document.querySelector("dialog[open]"))`), false, "a drag does not press a menu item");
    }
  });
});

test("the commands stay in the part of the page that the keyboard leaves visible", { skip }, async () => {
  await onPhone(async () => {
    await load();
    const button = `document.querySelector('footer button[aria-label="Commands"]')`;
    await until(button);
    const sheet = `document.querySelector('dialog.sheet[aria-label="Commands"]')`;
    const show = (offsetTop, height) => evaluate(`(() => {
      window.shown ??= new EventTarget();
      Object.assign(shown, { offsetTop: ${offsetTop}, height: ${height}, scale: 1 });
      Object.defineProperty(window, "visualViewport", { value: shown, configurable: true });
      shown.dispatchEvent(new Event("resize"));
      shown.dispatchEvent(new Event("scroll"));
    })()`);
    const page = await evaluate(`innerHeight`);
    await show(0, page);
    await evaluate(`${button}.click()`);
    await until(`${sheet}?.open && ${sheet}.querySelector(".list button") && ${sheet}.getAnimations().length === 0`);
    const rect = (of) => evaluate(`${of}.getBoundingClientRect().toJSON()`);
    const height = page - 340;
    for (const offsetTop of [0, 150, 340]) {
      await show(offsetTop, height);
      await until(`Math.abs(${sheet}.getBoundingClientRect().bottom - ${offsetTop + height}) < 1`);
      const box = await rect(sheet);
      assert.ok(box.top >= offsetTop, `top ${box.top} with the page moved by ${offsetTop}`);
      await evaluate(`${sheet}.scrollTo(0, 0)`);
      assert.ok((await rect(`${sheet}.querySelector(".handle")`)).top >= offsetTop);
      await evaluate(`${sheet}.scrollTo(0, 1e6)`);
      const input = await rect(`${sheet}.querySelector("input")`);
      assert.ok(input.top >= offsetTop && input.bottom <= offsetTop + height, "the input stays visible");
      const last = await rect(`${sheet}.querySelector(".list button:last-child")`);
      assert.ok(last.bottom <= offsetTop + height && last.top >= input.bottom, "the last command is reachable");
    }
    await show(0, page);
    await until(`Math.abs(${sheet}.getBoundingClientRect().bottom - ${page}) < 1`);
  });
});

test("on a phone a turn shows its activity, a stop button and a dictation button", { skip }, async () => {
  await onPhone(async () => {
    await load();
    const button = (label) => `document.querySelector('footer button[aria-label="${label}"]')`;
    await until(`${button("Dictate")} && ${button("Send")}`);
    assert.ok(await evaluate(`${button("Send")}.disabled`));

    await evaluate(`tapSend("$ sleep 30")`);
    await until(`document.querySelector("footer .status.working") && ${button("Stop")}`);
    const status = await evaluate(`(({ textContent, clientHeight }) => ({ text: textContent.trim(), clientHeight }))(document.querySelector("footer .status"))`);
    assert.match(status.text, / · \d+s$/);
    assert.ok(status.clientHeight > 0);
    const boxes = await evaluate(`[${button("Dictate")}, ${button("Stop")}].map((el) => el.getBoundingClientRect().toJSON())`);
    for (const { width, height } of boxes) assert.ok(width >= 44 && height >= 44, `${width} by ${height}`);
    assert.ok(boxes[0].right <= boxes[1].left && boxes[1].right <= 390, JSON.stringify(boxes));

    await devtools.send("Emulation.setDeviceMetricsOverride", { width: 320, height: 568, deviceScaleFactor: 2, mobile: true }, session);
    const overlap = await evaluate(`(() => {
      const meta = document.querySelector("footer .meta");
      const model = meta.querySelector(".label").getBoundingClientRect();
      const right = Math.max(...[...meta.querySelectorAll("*")].map((el) => el.getBoundingClientRect().right));
      return { model: model.width, past: right - ${button("Dictate")}.getBoundingClientRect().left };
    })()`);
    assert.ok(overlap.model > 20 && overlap.past <= 0, JSON.stringify(overlap));

    await evaluate(`${button("Stop")}.click()`);
    await until(`${button("Send")}`);
  });
});

test("on a phone the running jobs show under the title and open in a sheet", { skip }, async () => {
  await onPhone(async () => {
    await load();
    const jobs = `document.querySelector("header button.jobs-line")`;
    assert.equal(await evaluate(jobs), null);
    for (let count = 1; count <= 2; count++) {
      await evaluate(`tapSend("$ sleep 3${count}")`);
      const background = `document.querySelector('.tool .actions button[aria-label="Run in background"]')`;
      await until(background);
      await evaluate(`${background}.click()`);
      await until(`${jobs}?.textContent.trim() === "${count === 1 ? "1 job" : "2 jobs"} running"`);
      await until(`document.querySelector("footer .status").textContent.trim() === "Ready"`);
    }
    assert.equal(await evaluate(`Math.round(${jobs}.querySelector(".mark.background .ring").getBoundingClientRect().width)`), 10);
    assert.equal(await evaluate(`document.querySelector("footer .jobs")`), null);
    const tapped = (selector, offset) => evaluate(`(() => {
      const box = document.querySelector("${selector}").getBoundingClientRect();
      const y = ${offset} < 0 ? box.top + ${offset} : box.bottom + ${offset};
      return document.elementFromPoint(box.left + box.width / 2, y)?.closest("button")?.className ?? "";
    })()`);
    assert.match(await tapped("header .jobs-line", 15), /jobs-line/);
    assert.match(await tapped("header .title .name", -4), /name/);

    await evaluate(`${jobs}.click()`);
    const sheet = `document.querySelector('dialog.sheet[aria-label="Jobs"]')`;
    await until(`${sheet}?.open && ${sheet}.querySelectorAll(".job").length === 2`);
    const stops = `[...${sheet}.querySelectorAll('button[aria-label="Stop"]')]`;
    assert.ok(await evaluate(`${stops}.every((el) => el.clientWidth >= 44 && el.clientHeight >= 44)`));
    await evaluate(`${stops}[0].click()`);
    await until(`${sheet}.querySelectorAll(".job").length === 1`);
    await evaluate(`${stops}[0].click()`);
    await until(`!${jobs} && !${sheet}?.open`);
    await until(`document.activeElement?.matches("header .title .name")`);
  });
});

test("on a phone the prompt box has a button for the commands", { skip }, async () => {
  await onPhone(async () => {
    await load();
    const button = `document.querySelector('footer button[aria-label="Commands"]')`;
    await until(button);
    const { width, height } = await evaluate(`(({ width, height }) => ({ width, height }))(${button}.getBoundingClientRect())`);
    assert.ok(width >= 44 && height >= 44, `${width} by ${height}`);
    await evaluate(`${button}.click()`);
    const sheet = `document.querySelector('dialog.sheet[aria-label="Commands"]')`;
    const row = (label) => `[...${sheet}.querySelectorAll(".list button")].find((row) => row.firstElementChild.textContent === "${label}")`;
    await until(`${sheet}?.open && ${row("Compact…")}`);
    await until(`document.activeElement === ${sheet}.querySelector("input")`);
    const rows = await evaluate(`[...${sheet}.querySelectorAll(".list button")].map((row) => row.getBoundingClientRect().height)`);
    assert.ok(rows.every((height) => height >= 44), JSON.stringify(rows));
    const [label, hint] = await evaluate(`[...${row("Compact…")}.children].map((part) => part.getBoundingClientRect().toJSON())`);
    assert.ok(hint.top >= label.bottom, "the description is below the label");

    await evaluate(`${row("Sort sessions…")}.click()`);
    await until(`${row("Sort sessions…")} == null`);
    await evaluate(`${sheet}.querySelector('button[aria-label="Back to commands"]').click()`);
    await until(row("Sort sessions…"));
    await evaluate(`(() => {
      const input = ${sheet}.querySelector("input");
      input.value = "session info";
      input.dispatchEvent(new Event("input", { bubbles: true }));
    })()`);
    await until(`${sheet}.querySelectorAll(".list button").length === 1`);
    await evaluate(`${row("Session info")}.click()`);
    await until(`!${sheet}.open && document.querySelector("dialog.session-info").open`);
  });
});

test("on a phone a question opens as a sheet that can be put away and opened again", { skip }, async () => {
  await onPhone(async () => {
    await load();
    await evaluate(`tapSend("question")`);
    await until(`document.querySelector("dialog.sheet[open] .dialog")`);
    await until(`document.querySelector("dialog.sheet[open]").getAnimations().length === 0`);
    const sheet = await evaluate(`(() => {
      const r = document.querySelector("dialog.sheet[open]").getBoundingClientRect();
      const options = [...document.querySelectorAll("dialog.sheet[open] .items button")].map((button) => button.getBoundingClientRect().height);
      return { left: r.left, width: r.width, bottom: r.bottom, options };
    })()`);
    assert.deepEqual([sheet.left, sheet.width, sheet.bottom], [0, 390, 844]);
    assert.ok(sheet.options.length === 2 && sheet.options.every((height) => height >= 44), JSON.stringify(sheet.options));

    await evaluate(`document.querySelector('dialog.sheet[open] button[aria-label="Close"]').click()`);
    await until(`!document.querySelector("dialog.sheet[open]")`);
    await evaluate(`[...document.querySelectorAll(".pane button")].find((button) => button.textContent.trim() === "Answer").click()`);
    await until(`document.querySelector("dialog.sheet[open] .dialog")`);

    await evaluate(`history.back()`);
    await until(`document.querySelector(".home")`);
    await until(`!document.querySelector("dialog.sheet[open]")`);
    await until(`[...document.querySelectorAll(".home section")].some((section) => section.querySelector("h2").textContent === "Needs you" && section.querySelector("[data-session]"))`);
    await evaluate(`history.forward()`);
    await until(`document.querySelector("dialog.sheet[open] .dialog")`);
    await evaluate(`[...document.querySelectorAll("dialog.sheet[open] .items button")].find((button) => button.textContent.trim() === "Left").click()`);
    await until(`!document.querySelector("dialog.sheet[open]")`);
  });
});

/** Replaces the microphone and MediaRecorder with fakes that record `webm` bytes. */
const fakeRecorder = `(() => {
  navigator.mediaDevices.getUserMedia = async () => ({ getTracks: () => [{ stop() {} }] });
  window.MediaRecorder = class {
    static isTypeSupported = (mime) => mime.startsWith("audio/webm");
    state = "inactive";
    mimeType = "audio/webm;codecs=opus";
    start() { this.state = "recording"; }
    stop() {
      this.state = "inactive";
      setTimeout(() => {
        this.ondataavailable?.({ data: new Blob(["fake audio"]) });
        this.onstop?.();
      });
    }
  };
})()`;

test("a voice recording is sent at once, or attached and sent with typed text", { skip }, async () => {
  await load();
  await evaluate(fakeRecorder);
  const button = (label) => `document.querySelector('footer button[aria-label="${label}"]')`;
  const chip = `document.querySelector("footer .recording-chip")`;
  const box = `document.querySelector("footer textarea")`;
  const spoken = "transcribed audio/webm (10 bytes)";
  await until(button("Dictate"));
  assert.ok(await evaluate(`${button("Send")}.disabled`));

  await evaluate(`${button("Dictate")}.click()`);
  await until(button("Stop and attach"));
  await evaluate(`${button("Send")}.click()`);
  await until(`${button("Dictate")} && paneText(0).includes(${JSON.stringify(spoken)})`);
  assert.equal(await evaluate(chip), null);

  await evaluate(`${button("Dictate")}.click()`);
  await until(button("Cancel recording"));
  await evaluate(`${button("Cancel recording")}.click()`);
  await until(button("Dictate"));
  assert.equal(await evaluate(chip), null);

  await evaluate(`${button("Dictate")}.click()`);
  await until(button("Stop and attach"));
  await evaluate(`${button("Stop and attach")}.click()`);
  await until(chip);
  assert.match(await evaluate(`${chip}.textContent`), /Recording 0:0\d/);
  assert.equal(await evaluate(button("Dictate")), null);
  await evaluate(`document.querySelector('button[aria-label="Commands"]').click()`);
  await until(`document.querySelector('dialog[open] [role="option"]')`);
  const commands = await evaluate(`[...document.querySelectorAll('dialog[open] [role="option"] > span:first-child')].map((el) => el.textContent)`);
  assert.ok(!commands.includes("Dictate"));
  await evaluate(`document.querySelector("dialog[open]").close()`);
  await until(`!document.querySelector("dialog[open]")`);
  await evaluate(`(() => { ${box}.value = "Typed part"; ${box}.dispatchEvent(new Event("input", { bubbles: true })); })()`);
  await evaluate(`${button("Send")}.click()`);
  await until(`!${chip} && ${box}.value === "" && ${button("Dictate")}`);
  await until(`[...document.querySelectorAll("main .user")].some((el) => el.textContent.includes("Typed part") && el.textContent.includes(${JSON.stringify(spoken)}))`);
});

test("a live waveform replaces the text box while a recording runs", { skip }, async () => {
  await load();
  await evaluate(`navigator.mediaDevices.getUserMedia = async () => {
    const context = new AudioContext();
    const tone = context.createOscillator();
    window.volume = context.createGain();
    volume.gain.value = 0;
    const output = context.createMediaStreamDestination();
    tone.connect(volume).connect(output);
    tone.start();
    return output.stream;
  }`);
  const button = (label) => `document.querySelector('footer button[aria-label="${label}"]')`;
  const box = `document.querySelector("footer textarea")`;
  const listening = `document.querySelector("footer .listening")`;
  const shown = (element) => `(${element}?.checkVisibility() ?? false)`;
  const tallest = `(() => {
    const canvas = ${listening}.querySelector("canvas");
    const { data, width, height } = canvas.getContext("2d").getImageData(0, 0, canvas.width, canvas.height);
    const rows = new Set();
    for (let i = 3; i < data.length; i += 4) if (data[i] > 0) rows.add(Math.floor(i / 4 / width));
    return rows.size / height;
  })()`;
  const key = async (name) => {
    for (const type of ["keyDown", "keyUp"]) await devtools.send("Input.dispatchKeyEvent", { type, key: name, code: name }, session);
  };
  const startRecording = async () => {
    const at = await evaluate(`(() => { const r = ${button("Dictate")}.getBoundingClientRect(); return { x: r.x + r.width / 2, y: r.y + r.height / 2 }; })()`);
    for (const type of ["mousePressed", "mouseReleased"]) {
      await devtools.send("Input.dispatchMouseEvent", { type, ...at, button: "left", clickCount: 1 }, session);
    }
    await until(shown(listening));
  };

  await until(button("Dictate"));
  await evaluate(`draft(0, "Typed part")`);
  await startRecording();
  assert.equal(await evaluate(shown(box)), false);
  assert.match(await evaluate(`${listening}.textContent`), /Listening.*Typed part|Typed part.*Listening/s);
  await until(`${tallest} > 0`);
  assert.ok(await evaluate(`${tallest} < 0.3`));
  await evaluate(`volume.gain.value = 1`);
  await until(`${tallest} > 0.7`);

  await key("Escape");
  await until(shown(box));
  assert.equal(await evaluate(listening), null);
  assert.equal(await evaluate(`${box}.value`), "Typed part");
  assert.ok(await evaluate(`document.activeElement === ${box}`));

  await startRecording();
  await evaluate(`document.activeElement.blur()`);
  await key("Escape");
  await until(shown(box));

  await startRecording();
  const newest = `(() => {
    const canvas = ${listening}.querySelector("canvas");
    const scale = canvas.width / canvas.clientWidth;
    const count = Math.floor((canvas.clientWidth + 2) / 5);
    return Array.from({ length: 12 }, (_, i) => {
      const { data, height } = canvas.getContext("2d").getImageData(((count - 1 - i) * 5 + 1.5) * scale, 0, 1, canvas.height);
      return data.filter((value, at) => at % 4 === 3 && value > 0).length / height;
    });
  })()`;
  await evaluate(`volume.gain.value = 1`);
  await until(`${newest}.every((height) => height > 0.7)`);
  await evaluate(`volume.gain.value = 0`);
  await until(`${newest}.every((height) => height < 0.3)`);
  await evaluate(`(() => {
    window.onSend = ({ method }, deliver) => {
      if (method !== "prompt_send") return false;
      window.onSend = null;
      window.sendPrompt = deliver;
      return true;
    };
  })()`);
  await evaluate(`document.activeElement.blur()`);
  await key("Enter");
  await until(`${shown(box)} && ${box}.value === ""`);
  await until(`document.querySelector("main .transcribing .scan path")`);
  const bars = await evaluate(`[...document.querySelector("main .transcribing .scan path").getAttribute("d").matchAll(/v([\\d.]+)/g)].map((match) => Number(match[1]))`);
  assert.ok(bars.length >= 30);
  assert.ok(Math.max(...bars.slice(-6)) < 0.3 * Math.max(...bars), bars.join(" "));
  assert.ok(await evaluate(`document.querySelector("main .transcribing .scan .light").getAnimations().length === 1`));
  await evaluate(`document.addEventListener("animationend", ({ target }) => (window.arrived ||= target.matches(".user:not(.queued)") && target.textContent.includes("transcribed audio/")))`);
  await evaluate(`sendPrompt()`);
  await until(`paneText(0).includes("Typed part") && paneText(0).includes("transcribed audio/")`);
  await until(`window.arrived`);
});

test("key bindings record a voice prompt, open the palette, and run actions", { skip }, async () => {
  await load();
  await evaluate(fakeRecorder);
  const press = async (key, modifiers = 0) => {
    const params = { key, code: key.length === 1 ? `Key${key.toUpperCase()}` : key, modifiers, windowsVirtualKeyCode: key.length === 1 ? key.toUpperCase().charCodeAt(0) : 0 };
    await devtools.send("Input.dispatchKeyEvent", { type: "rawKeyDown", ...params }, session);
    await devtools.send("Input.dispatchKeyEvent", { type: "keyUp", ...params }, session);
  };
  const [alt, ctrl] = [1, 2];
  const listening = `document.querySelector("footer .listening")`;
  const palette = `document.querySelector("dialog[open] input")`;
  await until(`document.querySelector('footer button[aria-label="Dictate"]')`);
  assert.equal(await evaluate(`document.querySelector('footer button[aria-label="Dictate"]').title`), "Dictate (Ctrl+M)");

  await evaluate(`composer(0).focus()`);
  await press("m", ctrl);
  await until(listening);
  await press("m", ctrl);
  await until(`document.querySelector(".recording-chip") && !${listening}`);
  await evaluate(`document.querySelector('[aria-label="Remove recording"]').click()`);

  await press("k", ctrl);
  await until(palette);
  await press("m", ctrl);
  await press("k", ctrl);
  await until(`!${palette}`);
  assert.equal(await evaluate(listening), null);

  await press("g", ctrl | alt);
  await until(`document.body.innerText.includes("Hello Ada")`);
  await press("h", ctrl | alt);
  await until(`${palette}?.placeholder === "Enter Who"`);
  await devtools.send("Input.insertText", { text: "Grace" }, session);
  await press("Enter");
  await until(`document.body.innerText.includes("Hello Grace!")`);
});

test("a recording that cannot be sent returns to the prompt box and can be sent again", { skip }, async () => {
  await load();
  await evaluate(fakeRecorder);
  const button = (label) => `document.querySelector('footer button[aria-label="${label}"]')`;
  const chip = `document.querySelector("footer .recording-chip")`;
  await evaluate(`(() => {
    window.onSend = ({ id, method }) => {
      if (method !== "prompt_send") return false;
      window.onSend = null;
      const [stream] = streams;
      window.failPrompt = () => stream.onmessage({ data: JSON.stringify({ id, error: { code: "unsent", message: "" } }) });
      return true;
    };
  })()`);
  await until(button("Dictate"));
  await evaluate(`${button("Dictate")}.click()`);
  await until(button("Stop and attach"));
  await evaluate(`${button("Send")}.click()`);
  await until(`document.querySelector("main .transcribing")?.textContent.includes("Transcribing")`);
  await evaluate(`window.failPrompt()`);
  await until(`${chip}?.textContent.includes("Not transcribed")`);
  assert.equal(await evaluate(`document.querySelector("main .transcribing")`), null);

  await evaluate(`${button("Send")}.click()`);
  await until(`!${chip} && paneText(0).includes("transcribed audio/webm (10 bytes)")`);
});

/** Starts a proxy to `jig web` on `port`, or on a free port. It answers with `state.status` when that is set. */
async function startProxy(state, port = 0) {
  const target = new URL(page);
  const server = createServer((incoming, outgoing) => {
    if (state.status) return outgoing.writeHead(state.status).end("proxy error");
    const headers = { ...incoming.headers, host: target.host };
    if (headers.origin) headers.origin = target.origin;
    const forward = request({ host: target.hostname, port: target.port, path: incoming.url, method: incoming.method, headers }, (response) => {
      outgoing.writeHead(response.statusCode, response.headers);
      response.pipe(outgoing);
    });
    forward.on("error", () => outgoing.destroy());
    outgoing.on("close", () => forward.destroy());
    incoming.pipe(forward);
  });
  const upgraded = new Set();
  server.on("upgrade", (incoming, socket, head) => {
    if (state.status) return socket.end(`HTTP/1.1 ${state.status} proxy error\r\nConnection: close\r\n\r\n`);
    const headers = { ...incoming.headers, host: target.host, origin: target.origin };
    const forward = connect(target.port, target.hostname, () => {
      const lines = Object.entries(headers).map(([name, value]) => `${name}: ${value}\r\n`);
      forward.write(`GET ${incoming.url} HTTP/1.1\r\n${lines.join("")}\r\n`);
      forward.write(head);
      socket.pipe(forward).pipe(socket);
    });
    for (const [from, to] of [[socket, forward], [forward, socket]]) {
      from.on("error", () => to.destroy());
      from.on("close", () => to.destroy());
    }
    upgraded.add(socket);
  });
  await new Promise((resolve) => server.listen(port, "127.0.0.1", resolve));
  return {
    port: server.address().port,
    stop: () => new Promise((resolve) => {
      server.close(resolve);
      server.closeAllConnections();
      for (const socket of upgraded) socket.destroy();
    }),
  };
}

test("the page shows a retry screen when jig is unreachable and opens the app when it returns", { skip }, async () => {
  const state = { status: 0 };
  let proxy = await startProxy(state);
  const url = new URL(page);
  url.port = proxy.port;
  const open = async () => {
    await devtools.send("Page.navigate", { url: "about:blank" }, session);
    await until(`location.href === "about:blank"`);
    await devtools.send("Page.navigate", { url: `${url.href}#new` }, session);
  };
  const app = `document.querySelector(".pane textarea")`;
  const screen = `document.querySelector("h1")?.textContent === "Can’t reach jig"`;
  try {
    await open();
    await until(app);
    await until(`navigator.serviceWorker.getRegistration().then((registration) => Boolean(registration?.active))`);

    await proxy.stop();
    await open();
    await until(screen);
    assert.equal(await evaluate(`location.href`), `${url.href}#new`);
    await evaluate(`document.querySelector("button").click()`);
    await until(`${screen} && !document.querySelector("button").disabled`);

    proxy = await startProxy(state, proxy.port);
    await until(app);

    state.status = 502;
    await open();
    await until(screen);
    state.status = 0;
    await evaluate(`document.querySelector("button").click()`);
    await until(app);
  } finally {
    await evaluate(`navigator.serviceWorker?.getRegistrations().then((all) => Promise.all(all.map((one) => one.unregister()))).then(() => true)`).catch(() => {});
    await devtools.send("Page.navigate", { url: "about:blank" }, session);
    await proxy.stop();
  }
});

test("streamed words fade in and end as plain text", { skip }, async () => {
  await load();
  await evaluate(`tapSend("ping")`);
  await until(`paneText(0).includes("pong")`);
  await evaluate(`(() => {
    const [stream] = window.streams;
    const agent = decodeURIComponent(location.hash.slice(1));
    const say = (method, params) => stream.onmessage({ data: JSON.stringify({ method, agent, params }) });
    window.faded = 0;
    new MutationObserver(() => (window.faded = Math.max(window.faded, document.querySelectorAll(".reply .fade").length)))
      .observe(document.body, { childList: true, subtree: true });
    say("reply_started", { time: Date.now() });
    say("text_delta", "one two **three four** five six seven");
  })()`);
  await until(`paneText(0).includes("one two three four five six seven")`);
  await until(`window.faded > 1 && !document.querySelector(".reply span")`);
});

test("a mermaid block in a streamed reply draws as a diagram that fits its pane", { skip }, async () => {
  await load();
  await evaluate(`tapSend("ping")`);
  await until(`paneText(0).includes("pong")`);
  await evaluate(`(() => {
    const [stream] = window.streams;
    const agent = decodeURIComponent(location.hash.slice(1));
    window.say = (method, params) => stream.onmessage({ data: JSON.stringify({ method, agent, params }) });
    say("reply_started", { time: Date.now() });
    say("text_delta", "\`\`\`mermaid\\nsequenceDiagram\\n  Alice->>Bob: hello\\n");
    window.diagram = () => document.querySelector(".reply jig-diagram");
    window.shown = () => [...diagram().shadowRoot.querySelectorAll("text")].map((text) => text.textContent);
  })()`);
  await until(`diagram() && shown().join() === "Alice,Bob,hello"`);
  await evaluate(`say("text_delta", "  Bob-->>Alice: a longer reply\\n\`\`\`\\n\\ndone")`);
  await until(`shown().join() === "Alice,Bob,hello,a longer reply"`);
  const size = `(({ clientWidth, scrollWidth }) => ({ clientWidth, scrollWidth }))(diagram().shadowRoot.querySelector(".diagram"))`;
  const { clientWidth, scrollWidth } = await evaluate(size);
  assert.ok(scrollWidth <= clientWidth);
  await evaluate(`say("text_delta", "\\n\\n\`\`\`mermaid\\npie\\n  \\"Dogs\\" : 10\\n\`\`\`\\n")`);
  await until(`paneText(0).includes('"Dogs" : 10')`);
});

test("a code block shows the form that its converter returns", { skip }, async () => {
  await load();
  await evaluate(`tapSend("ping")`);
  await until(`paneText(0).includes("pong")`);
  await evaluate(`(() => {
    const [stream] = window.streams;
    const agent = decodeURIComponent(location.hash.slice(1));
    window.say = (method, params) => stream.onmessage({ data: JSON.stringify({ method, agent, params }) });
    window.block = (lang) => document.querySelector('.reply jig-diagram[lang="' + lang + '"]');
    window.shown = (lang) => block(lang)?.shadowRoot.querySelector(".converted").firstChild;
    window.converts = [];
    window.onSend = ({ params }) => {
      if (params?.name === "convert") converts.push(params.args);
    };
    say("reply_started", { time: Date.now() });
    say("text_delta", "\`\`\`boxes\\na\\n");
  })()`);
  await until(`block("boxes")?.textContent.includes("a")`);
  assert.equal(await evaluate(`converts.length`), 0);
  await evaluate(`say("text_delta", "\\n\`\`\`\\n\\n- item\\n\\n  \`\`\`page\\n  b\\n  \`\`\`\\n")`);
  await until(`shown("boxes")?.naturalWidth === 120`);
  assert.equal(await evaluate(`converts[0].data`), "a");
  assert.equal(await evaluate(`(() => {
    const range = document.createRange();
    range.selectNode(block("boxes"));
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    const text = getSelection().toString().trim();
    getSelection().removeAllRanges();
    return text;
  })()`), "a");
  assert.ok(await evaluate(`block("boxes").querySelector("pre").getBoundingClientRect().height > 0 && block("boxes").shadowRoot.querySelector("slot").clientHeight <= 1`));
  await until(`shown("page")?.style.height === "234px"`);
  assert.equal(await evaluate(`shown("page").getAttribute("sandbox")`), "allow-scripts");
  assert.equal(await evaluate(`window.hacked`), undefined);

  const sources = `converts.filter(({ lang }) => lang === "boxes")`;
  const { options } = await evaluate(`converts[0]`);
  const names = ["normal", "muted", "accent", "added", "removed", "warning", "error", "hint"];
  assert.deepEqual(Object.keys(options.roles), names);
  for (const color of Object.values(options.roles)) assert.match(color, /^#[0-9a-f]{6}$/);
  const mode = options.theme_mode === "dark" ? "light" : "dark";
  await devtools.send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: mode }] }, session);
  try {
    await until(`${sources}.length === 2`);
    const changed = (await evaluate(`${sources}[1]`)).options;
    assert.equal(changed.theme_mode, mode);
    assert.notEqual(changed.roles.normal, options.roles.normal);
    await until(`decodeURIComponent(shown("boxes").src).includes("${changed.roles.normal}")`);
  } finally {
    await devtools.send("Emulation.setEmulatedMedia", { features: [] }, session);
  }
  await until(`decodeURIComponent(shown("boxes").src).includes("${options.roles.normal}")`);
  assert.equal(await evaluate(`${sources}.length`), 2);

  await openSettings("Look");
  await evaluate(`${settingsButton("Warm")}.click()`);
  await until(`${sources}.length === 3`);
  const warm = (await evaluate(`${sources}[2]`)).options;
  assert.equal(warm.theme_mode, options.theme_mode);
  await until(`decodeURIComponent(shown("boxes").src).includes("${warm.roles.normal}")`);
  await evaluate(`${settingsButton("Neutral")}.click()`);
  await until(`decodeURIComponent(shown("boxes").src).includes("${options.roles.normal}")`);
  await evaluate(`${settingsButton("Close settings")}.click()`);

  await evaluate(`say("text_delta", "\\n\\n\`\`\`boxes\\nnone\\n\`\`\`\\n\\nend")`);
  await until(`converts.some(({ data }) => data.includes("none")) && paneText(0).includes("end")`);
  assert.ok(await evaluate(`[...document.querySelectorAll(".reply jig-diagram pre")].at(-1).checkVisibility()`));
});

test("an artifact cannot read the page's token or call the API", { skip }, async () => {
  await load();
  const { origin, search } = new URL(page);
  assert.match(search, /^\?token=./);
  const report = (value) => `<script>${value}.then((seen) => parent.postMessage({ seen }, "*"))</script>`;
  const addresses = report("Promise.resolve([document.baseURI, document.referrer, location.href])");
  const large = `<!--${"x".repeat(4 << 20)}-->${addresses}`;
  const reload = report(`fetch(${JSON.stringify(`${origin}/reload${search}`)}, { method: "POST", mode: "no-cors" }).then(() => [], () => [])`);
  await evaluate(`(() => {
    window.sameLoad = true;
    window.seen = [];
    addEventListener("message", ({ data }) => data?.seen && seen.push(data.seen));
    const [stream] = window.streams;
    const agent = decodeURIComponent(location.hash.slice(1));
    const parts = ${JSON.stringify([addresses, large, reload])}.map((html, id) => ({ id: String(id), bundle: { "text/html": html } }));
    stream.onmessage({ data: JSON.stringify({ method: "display", agent, params: { parts, time: Date.now() } }) });
  })()`);
  await until(`seen.length === 3`);
  for (const address of (await evaluate(`seen`)).flat()) assert.ok(!address.includes(search.slice("?token=".length)), address);
  await new Promise((resolve) => setTimeout(resolve, 1000));
  assert.equal(await evaluate(`window.sameLoad`), true);
});

test("visible parts request their deferred content and show it", { skip }, async () => {
  await load();
  await evaluate(`tapSend("ping")`);
  await until(`paneText(0).includes("pong")`);
  await evaluate(`(() => {
    const [stream] = window.streams;
    const agent = decodeURIComponent(location.hash.slice(1));
    window.reads = [];
    window.answer = (index, result) => stream.onmessage({ data: JSON.stringify({ id: reads[index].id, result }) });
    window.onSend = (message) => {
      if (message.method !== "content_read") return false;
      reads.push(message);
      return true;
    };
    const part = (id, rest) => ({ id, bundle: { "text/plain": "[text/csv]" }, deferred: { id, mime: "text/csv", bytes: 3 }, ...rest });
    window.display = (...parts) => stream.onmessage({ data: JSON.stringify({ method: "display", agent, params: { parts, time: Date.now() } }) });
    display(part("open"), part("closed", { title: { text: "Table", runs: [{ start: 0, len: 5 }] }, fold: "collapsed" }));
  })()`);
  await until(`reads.length === 1 && paneText(0).includes("[text/csv]")`);
  const [{ params }] = await evaluate(`reads`);
  assert.equal(params.id, "open");
  assert.match(params.options.roles.normal, /^#[0-9a-f]{6}$/);
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="40"><script>parent.hacked = true</script></svg>`;
  await evaluate(`answer(0, ${JSON.stringify({ mime: "image/svg+xml", value: svg, bytes: svg.length })})`);
  await until(`document.querySelector(".pane iframe[src^='blob:']")?.getAttribute("sandbox") === "allow-scripts"`);
  assert.equal(await evaluate(`paneText(0).includes("[text/csv]")`), false);
  assert.equal(await evaluate(`window.hacked`), undefined);

  await evaluate(`[...document.querySelectorAll(".part summary")].at(-1).click()`);
  await until(`reads.length === 2 && reads[1].params.id === "closed"`);
  await evaluate(`answer(1, { mime: "text/csv", value: "name,count", bytes: 10 })`);
  await until(`paneText(0).includes("name,count")`);
});

test("an image has the same box before and after it loads", { skip }, async () => {
  await load();
  await evaluate(`tapSend("ping")`);
  await until(`paneText(0).includes("pong")`);
  await evaluate(`(() => {
    const [stream] = window.streams;
    const agent = decodeURIComponent(location.hash.slice(1));
    window.reads = [];
    window.onSend = (message) => {
      if (message.method !== "content_read") return false;
      reads.push(message);
      return true;
    };
    window.answer = (id, result) => stream.onmessage({ data: JSON.stringify({ id: reads.find(({ params }) => params.id === id).id, result }) });
    window.partOf = (id) => document.querySelectorAll(".pane .deferred")[["small", "tall", "gone"].indexOf(id)];
    window.box = (id) => {
      const { width, height } = partOf(id).getBoundingClientRect();
      return [Math.round(width), Math.round(height)];
    };
    const part = (id, width, height) => ({ id, bundle: { "text/plain": "[image/png]" }, deferred: { id, mime: "image/png", bytes: 3, image_size: { width, height } } });
    const parts = [part("small", 60, 30), part("tall", 300, 6000), part("gone", 60, 30)];
    stream.onmessage({ data: JSON.stringify({ method: "display", agent, params: { parts, time: Date.now() } }) });
  })()`);
  await until(`reads.length === 3`);
  assert.deepEqual(await evaluate(`box("small")`), [60, 30]);
  for (const [id, width, height] of [["small", 60, 30], ["tall", 300, 6000]]) {
    const reserved = await evaluate(`box(${JSON.stringify(id)})`);
    await evaluate(`(() => {
      const canvas = Object.assign(document.createElement("canvas"), { width: ${width}, height: ${height} });
      answer(${JSON.stringify(id)}, { mime: "image/png", value: canvas.toDataURL().split(",")[1], bytes: 3 });
    })()`);
    const image = `partOf(${JSON.stringify(id)}).querySelector("img")`;
    await until(`${image}?.complete && ${image}.naturalHeight === ${height}`);
    const [shownWidth, shownHeight] = await evaluate(`(({ width, height }) => [Math.round(width), Math.round(height)])(${image}.getBoundingClientRect())`);
    assert.deepEqual([shownWidth, shownHeight], reserved);
    assert.equal((await evaluate(`box(${JSON.stringify(id)})`))[1], reserved[1]);
  }
  await evaluate(`answer("gone", null)`);
  await until(`box("gone")[1] < 30`);
});

test("a selection in a streamed reply outlasts the fade", { skip }, async () => {
  await load();
  await evaluate(`tapSend("ping")`);
  await until(`paneText(0).includes("pong") && !document.querySelector(".fade")`);
  await evaluate(`(() => {
    const [stream] = window.streams;
    const agent = decodeURIComponent(location.hash.slice(1));
    const say = (method, params) => stream.onmessage({ data: JSON.stringify({ method, agent, params }) });
    window.selected = new Promise((resolve) => {
      new MutationObserver((_, observer) => {
        const words = [...document.querySelectorAll(".reply .fade")];
        if (words.length < 3) return;
        observer.disconnect();
        getSelection().setBaseAndExtent(words[0].firstChild, 0, words[2].firstChild, words[2].textContent.length);
        resolve(getSelection().toString());
      }).observe(document.body, { childList: true, subtree: true });
    });
    say("reply_started", { time: Date.now() });
    say("text_delta", "one two three");
  })()`);
  assert.equal(await evaluate(`window.selected`), "one two three");
  await until(`!document.querySelector(".fade")`);
  assert.equal(await evaluate(`getSelection().toString()`), "one two three");
});

const settings = `document.querySelector("dialog.settings[open]")`;
const settingsButton = (text) => `[...${settings}.querySelectorAll("button")].find((el) => el.checkVisibility() && (el.ariaLabel ?? el.textContent.trim()) === ${JSON.stringify(text)})`;

async function openSettings(page) {
  await evaluate(`document.querySelector('header button[aria-label="Settings"]').click()`);
  await until(settings);
  await evaluate(`${settingsButton(page)}.click()`);
  await until(`${settings}.querySelector("nav .on").textContent === ${JSON.stringify(page)}`);
}

test("the settings choose the notifications, and the page keeps the choice", { skip }, async () => {
  await load();
  const toggle = (name) => `${settings}?.querySelector('[role="switch"][aria-label=${JSON.stringify(name)}]')`;
  await evaluate(`(() => {
    window.Notification = class { static permission = "granted"; };
  })()`);
  await openSettings("Notifications");
  if (await evaluate(`${toggle("Notifications on this device")}.ariaChecked === "false"`)) {
    await evaluate(`${toggle("Notifications on this device")}.click()`);
  }
  await until(toggle("Finished turns"));
  assert.deepEqual(
    await evaluate(`[...${settings}.querySelectorAll('[role="switch"]')].slice(1, 5).map((item) => [item.ariaLabel, item.ariaChecked])`),
    [["Questions", "true"], ["Failed turns", "true"], ["Finished turns", "false"], ["Alerts from scripts", "true"]],
  );
  await evaluate(`${toggle("Finished turns")}.click()`);
  await until(`${toggle("Finished turns")}.ariaChecked === "true"`);
  await evaluate(`${toggle("Notifications on this device")}.click()`);
  await until(`!${toggle("Finished turns")}`);
  await evaluate(`${toggle("Notifications on this device")}.click()`);
  await evaluate(`${settingsButton("Close settings")}.click()`);
  await until(`!${settings}`);
  assert.equal(await evaluate(`JSON.parse(localStorage.getItem("jig.web.look")).notify.finished`), true);
});

test("a setting changed on the device outlasts a reload, copies as Lua, and resets", { skip }, async () => {
  await load();
  await openSettings("Look");
  await evaluate(`${settingsButton("Dark")}.click()`);
  await until(`document.body.classList.contains("dark") && ${settings}.textContent.includes("Changed on this device")`);

  await load();
  await until(`document.body.classList.contains("dark")`);
  await openSettings("Look");
  await evaluate(`navigator.clipboard.writeText = async (text) => { window.copied = text; }`);
  await evaluate(`${settingsButton("Copy as Lua")}.click()`);
  await until(`window.copied`);
  assert.match(await evaluate(`window.copied`), /^  event\.options\.scheme = "dark"$/m);

  await evaluate(`${settingsButton("Reset Mode")}.click()`);
  await until(`!${settings}.textContent.includes("Changed on this device")`);
  assert.equal(await evaluate(`localStorage.getItem("jig.web.options")`), "{}");
});

test("the font picker offers only the device's fonts and reports a missing one", { skip }, async () => {
  await load();
  await openSettings("Text");
  const names = await evaluate(`[...${settings}.querySelector(".fonts").querySelectorAll(".name")].map((el) => el.textContent)`);
  assert.equal(names[0], "System");
  await evaluate(`(() => {
    const input = ${settings}.querySelector('input[placeholder="Type a name"]');
    input.value = "No Such Font";
    input.dispatchEvent(new Event("change", { bubbles: true }));
  })()`);
  await until(`${settings}.textContent.includes("This device does not have No Such Font.")`);
  assert.match(await evaluate(`${settings}.querySelector(".foot").textContent`), /1 change on this device/);
  await evaluate(`${settingsButton("Reset")}.click()`);
  await until(`!${settings}.textContent.includes("No Such Font")`);
});

test("the settings preview shows tool calls with the chosen labels", { skip }, async () => {
  await load();
  await openSettings("Transcript");
  await evaluate(`${settingsButton("Collapsed")}.click()`);
  const calls = `[...${settings}.querySelectorAll(".preview .call")].map((el) => [el.querySelectorAll("svg path").length > 0, el.querySelector("b")?.textContent ?? ""])`;
  await until(`${calls}.length === 2`);
  assert.deepEqual(await evaluate(calls), [[true, ""], [true, ""]]);
  await evaluate(`${settingsButton("Both")}.click()`);
  await until(`${calls}[0][1] === "edit"`);
  assert.deepEqual(await evaluate(calls), [[true, "edit"], [true, "bash"]]);
  await evaluate(`${settingsButton("Neither")}.click()`);
  await until(`!${calls}[0][0]`);
  assert.deepEqual(await evaluate(calls), [[false, ""], [false, ""]]);
  await evaluate(`${settingsButton("Reset")}.click()`);
});

test("a long directory in the footer shortens and leaves room for the other parts", { skip }, async () => {
  await load();
  const shown = `document.querySelector("footer .cwd .shown").textContent`;
  const full = await evaluate(shown);
  await evaluate(`document.querySelector("footer .meta").style.width = "120px"`);
  await until(`${shown} !== ${JSON.stringify(full)}`);
  await evaluate(`document.querySelector("footer .meta").style.width = ""`);
  await until(`${shown} === ${JSON.stringify(full)}`);
});

test("a setting changed in another tab applies here and is kept", { skip }, async () => {
  await load();
  await openSettings("Transcript");
  await evaluate(`(() => {
    const frame = document.createElement("iframe");
    document.body.append(frame);
    frame.contentWindow.localStorage.setItem("jig.web.options", JSON.stringify({ scheme: "dark", width: "full" }));
    frame.remove();
  })()`);
  await until(`document.body.classList.contains("dark") && document.body.dataset.width === "full"`);
  await evaluate(`${settingsButton("Expanded")}.click()`);
  await until(`${settings}.textContent.includes("3 changes")`);
  const saved = await evaluate(`JSON.parse(localStorage.getItem("jig.web.options"))`);
  assert.deepEqual(saved, { scheme: "dark", width: "full", tools: "expanded" });
  await evaluate(`(() => {
    const frame = document.createElement("iframe");
    document.body.append(frame);
    frame.contentWindow.localStorage.clear();
    frame.remove();
  })()`);
  await until(`!${settings}.textContent.includes("3 changes") && document.body.dataset.width !== "full"`);
});

test("Done closes the settings and keeps the changes", { skip }, async () => {
  await load();
  await openSettings("Transcript");
  await evaluate(`${settingsButton("Expanded")}.click()`);
  await until(settingsButton("Copy as Lua"));
  assert.equal(await evaluate(`${settings}.querySelector(".foot button:last-child").textContent`), "Done");
  await evaluate(`${settingsButton("Done")}.click()`);
  await until(`!document.querySelector("dialog.settings[open]")`);
  assert.deepEqual(await evaluate(`JSON.parse(localStorage.getItem("jig.web.options"))`), { tools: "expanded" });
  await evaluate(`localStorage.removeItem("jig.web.options")`);
});

test("a settings search shows the matching settings of every page", { skip }, async () => {
  await load();
  await openSettings("Look");
  await evaluate(`(() => {
    const input = ${settings}.querySelector('input[type="search"]');
    input.value = "font";
    input.dispatchEvent(new Event("input", { bubbles: true }));
  })()`);
  await until(`${settings}.querySelector(".content").textContent.includes("Code font")`);
  assert.ok(!(await evaluate(`${settings}.querySelector(".content").textContent`)).includes("Column width"));
});

test("a footer part dragged in the settings moves in the message box's footer", { skip }, async () => {
  await load();
  await openSettings("Footer");
  const chip = (name) => settingsButton(name);
  const center = (el) => evaluate(`(({ x, y, width, height }) => ({ x: x + width / 2, y: y + height / 2 }))(${el}.getBoundingClientRect())`);
  const drag = async (from, to) => {
    const mouse = (type, { x, y }) => devtools.send("Input.dispatchMouseEvent", { type, x, y, button: "left", buttons: 1, clickCount: 1 }, session);
    await mouse("mousePressed", from);
    await mouse("mouseMoved", { x: (from.x + to.x) / 2, y: (from.y + to.y) / 2 });
    await mouse("mouseMoved", to);
    await mouse("mouseReleased", to);
  };
  const gap = `(() => {
    const [cwd, , next] = document.querySelector("footer .meta").children;
    return next.getBoundingClientRect().left - cwd.getBoundingClientRect().right;
  })()`;
  assert.ok(await evaluate(gap) > 100, "the spacer pushes the parts apart");

  const directory = await center(chip("Directory, 1 of 6"));
  await drag(await center(chip("Add Session title")), { x: directory.x - 10, y: directory.y });
  await until(chip("Session title, 1 of 7"));
  await drag(await center(chip("Directory, 2 of 7")), await center(`${settings}.querySelector(".unused")`));
  await until(chip("Add Directory"));
  const footer = await evaluate(`JSON.parse(localStorage.getItem("jig.web.options")).footer`);
  assert.deepEqual(footer.slice(0, 3), ["title", "spacer", "model"]);
  assert.equal(await evaluate(`document.querySelector("footer .cwd")`), null);

  await evaluate(`${chip("Session title, 1 of 6")}.click()`);
  await until(`${settings}.querySelector('[aria-label="Session title options"]')`);
  await evaluate(`${settingsButton("Move right")}.click()`);
  await until(chip("Session title, 2 of 6"));
  await evaluate(`${settingsButton("Add Spacer")}.click()`);
  await until(chip("Spacer, 7 of 7"));
  await evaluate(`${settingsButton("Reset")}.click()`);
  await until(`document.querySelector("footer .cwd")`);
});

test("the document has no touch or pointer listeners", { skip }, async () => {
  await onPhone(async () => {
    await load();
    const types = [];
    for (const target of ["window", "document", "document.body"]) {
      const { result } = await devtools.send("Runtime.evaluate", { expression: target }, session);
      const { listeners } = await devtools.send("DOMDebugger.getEventListeners", { objectId: result.objectId }, session);
      types.push(...listeners.map((listener) => listener.type));
    }
    assert.deepEqual([...new Set(types)].filter((type) => /^(touch|pointer)/.test(type)), []);
  });
});

test("the page explains that its token is missing or invalid", { skip }, async () => {
  for (const token of ["", "?token=wrong"]) {
    const { origin } = new URL(page);
    await devtools.send("Page.navigate", { url: `${origin}/${token}` }, session);
    await until(`location.search === "${token}" && document.querySelector("h1")?.textContent === "Missing or invalid token"`);
    assert.equal(await evaluate(`document.querySelector("textarea")`), null);
  }
  await load();
  assert.equal(await evaluate(`document.querySelector("h1")`), null);
});

test("an open page explains that its token is no longer valid and reloads when it is valid again", { skip }, async () => {
  const state = { status: 0 };
  let proxy = await startProxy(state);
  const url = new URL(page);
  url.port = proxy.port;
  try {
    await devtools.send("Page.navigate", { url: `${url.href}#new` }, session);
    await until(`document.querySelector("footer .status")?.textContent.includes("Ready")`);
    await proxy.stop();
    state.status = 403;
    proxy = await startProxy(state, proxy.port);
    await until(`document.querySelector("h1")?.textContent === "Missing or invalid token"`);
    state.status = 0;
    await until(`document.querySelector("footer .status")?.textContent.includes("Ready")`);
  } finally {
    await devtools.send("Page.navigate", { url: "about:blank" }, session);
    await proxy.stop();
  }
});

test("attachment regions preserve tabs and expansion across Raw and collapse", { skip }, async () => {
  await load();
  await evaluate(`draft(0, "#jig-ui/log")`);
  await until(`document.querySelector(".completion-menu")?.textContent.includes("log")`);
  const enter = `composer(0).dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }))`;
  await evaluate(enter);
  await until(`document.querySelector(".ref-highlight") && !document.querySelector(".completion-menu")`);
  await evaluate(enter);
  const row = `document.querySelector(".user-attachment")`;
  const view = `${row}.querySelector(".view")`;
  const footer = `${row}.querySelector(".footer")`;
  const toggle = `${row}.querySelector("summary").click()`;
  const raw = `${row}.querySelector(".att-raw-toggle").click()`;
  await until(`${row}?.querySelector("summary")`);
  await evaluate(toggle);
  await until(`${view}?.innerText.includes("short")`);
  assert.equal(await evaluate(footer), null);
  await evaluate(`${row}.querySelectorAll('[role="tab"]')[1].click()`);
  await until(`${footer}?.textContent.includes("Show all")`);
  assert.equal(await evaluate(`${footer}.textContent.trim()`), "Show all");
  await evaluate(`${view}.scrollTop = 80`);
  await until(`${view}.scrollTop === 80`);
  await evaluate(`${footer}.querySelector("button").click()`);
  await until(`${view}.scrollHeight === ${view}.clientHeight`);
  await evaluate(raw);
  await until(`${footer}.textContent.includes("32 lines")`);
  await checkRegionCopy(".user-attachment .output", "source\n".repeat(32));
  await evaluate(toggle);
  await until(`!${row}.open`);
  await evaluate(toggle);
  await until(`${footer}.textContent.includes("Show less")`);
  await evaluate(raw);
  await until(`${view}.querySelectorAll('[role="tab"]')[1]?.ariaSelected === "true"`);
  await evaluate(`${footer}.querySelector("button").click()`);
  await until(`${view}.scrollHeight > ${view}.clientHeight`);
});

test("reference completion and expandable attachment rows work on desktop and phone widths", { skip }, async () => {
  await load();
  await evaluate(`(() => {
    const box = composer(0);
    box.focus();
    box.value = "@";
    box.dispatchEvent(new Event("input", { bubbles: true }));
  })()`);
  await until(`document.querySelector(".completion-menu")?.textContent.includes("sub/")`);
  assert.equal(await evaluate(`composer(0).getAttribute("aria-expanded")`), "true");
  assert.equal(await evaluate(`document.querySelectorAll(".user").length`), 0);

  await evaluate(`(() => {
    const opts = [...document.querySelectorAll(".completion-menu .menu-item")];
    opts.find((el) => el.textContent.includes("sub/")).click();
  })()`);
  await until(`composer(0).value === "@sub/" && document.querySelector(".completion-menu")?.textContent.includes("nested.txt")`);
  await evaluate(`composer(0).dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }))`);
  await until(`composer(0).value === "@sub/nested.txt" && !document.querySelector(".completion-menu")`);
  assert.equal(await evaluate(`document.querySelectorAll(".user").length`), 0);
  assert.equal(await evaluate(`document.querySelectorAll(".ref-highlight").length`), 1);

  await evaluate(`draft(0, "@sub/nested.txt @my")`);
  await until(`document.querySelector(".completion-menu")?.textContent.includes("my café file.txt")`);
  await evaluate(`draft(0, "@sub/nested.txt @my caf")`);
  await until(`document.querySelector(".completion-menu")?.textContent.includes("my café file.txt")`);
  await evaluate(`composer(0).dispatchEvent(new KeyboardEvent("keydown", { key: "Tab", bubbles: true }))`);
  await until(`composer(0).value === "@sub/nested.txt @my café file.txt"`);
  assert.equal(await evaluate(`document.querySelectorAll(".ref-highlight").length`), 2);

  await evaluate(`draft(0, "@sub/nested.txt @my café file.txt @big")`);
  await until(`document.querySelector(".completion-menu")?.textContent.includes("big.txt")`);
  await evaluate(`composer(0).dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }))`);
  await until(`composer(0).value === "@sub/nested.txt @my café file.txt @big.txt"`);

  await evaluate(`draft(0, "@sub/nested.txt @my café file.txt @big.txt #")`);
  await until(`document.querySelector(".completion-menu")?.textContent.includes("jig-ui/")`);
  await evaluate(`composer(0).dispatchEvent(new KeyboardEvent("keydown", { key: "Tab", bubbles: true }))`);
  await until(`composer(0).value.endsWith("#jig-ui/") && document.querySelector(".completion-menu")?.textContent.includes("T-210")`);
  await evaluate(`composer(0).dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }))`);
  await until(`composer(0).value.endsWith("#jig-ui/T-210")`);

  await evaluate(`draft(0, "@sub/nested.txt @my café file.txt @big.txt #jig-ui/T-210 @hel")`);
  await until(`document.querySelector(".completion-menu") !== null`);
  await evaluate(`composer(0).dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }))`);
  await until(`!document.querySelector(".completion-menu")`);
  assert.equal(await evaluate(`composer(0).value.endsWith("@hel")`), true);
  assert.equal(await evaluate(`document.querySelectorAll(".ref-highlight").length`), 4);

  await devtools.send("Page.reload", {}, session);
  await until(`typeof paneAt === "function" && paneAt(0)?.querySelector("textarea")?.value.endsWith("#jig-ui/T-210 @hel") && document.querySelectorAll(".ref-highlight").length === 4`);

  await evaluate(`(() => {
    const data = new DataTransfer();
    data.setData("text/plain", "log output".repeat(101));
    const box = composer(0);
    box.setSelectionRange(box.value.length, box.value.length);
    box.dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }));
  })()`);
  await evaluate(`composer(0).dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }))`);
  await until(`document.querySelectorAll(".user-attachment").length === 5`);
  const summaryText = await evaluate(`[...document.querySelectorAll(".user-attachment summary")].map((el) => el.innerText).join(" | ")`);
  assert.match(summaryText, /@sub\/nested\.txt/);
  assert.match(summaryText, /@my café file\.txt/);
  assert.match(summaryText, /@big\.txt/);
  assert.equal(summaryText.match(/Path only/g)?.length, 1);
  assert.match(summaryText, /Paste/);
  await evaluate(`document.querySelector(".user-attachment:last-child summary").click()`);
  await until(`document.body.innerText.includes("log output".repeat(101))`);
  assert.match(summaryText, /#jig-ui\/T-210/);
  assert.match(summaryText, /Summary jig-ui\/T-210/);

  const task = `[...document.querySelectorAll(".user-attachment")].find((el) => el.textContent.includes("#jig-ui/T-210"))`;
  await evaluate(`${task}.querySelector("summary").click()`);
  await until(`${task}.querySelector(".footer")?.textContent.includes("41 lines")`);
  assert.ok(await evaluate(`${task}.innerText.includes("Body jig-ui/T-210")`));
  await evaluate(`${task}.querySelector(".att-raw-toggle").click()`);
  await until(`document.body.innerText.includes("Task jig-ui/T-210")`);
  assert.equal(await evaluate(`document.querySelectorAll(".user-attachment .copy").length >= 1`), true);

  await onPhone(async () => {
    await evaluate(`draft(0, "@my")`);
    await until(`document.querySelector(".completion-menu")?.textContent.includes("my café file.txt")`);
    await evaluate(`draft(0, "@my caf")`);
    await until(`document.querySelector(".completion-menu")?.textContent.includes("my café file.txt")`);
    const fits = await evaluate(`(() => {
      const rect = document.querySelector(".completion-menu").getBoundingClientRect();
      return rect.left >= 0 && rect.right <= window.innerWidth + 1;
    })()`);
    assert.equal(fits, true);
    await evaluate(`(() => {
      composer(0).focus();
      const close = document.querySelector(".completion-menu .menu-close");
      close.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
      close.click();
    })()`);
    await until(`!document.querySelector(".completion-menu")`);
    assert.equal(await evaluate(`document.activeElement === composer(0)`), true);

    await evaluate(`draft(0, "@my")`);
    await until(`document.querySelector(".completion-menu")?.textContent.includes("my café file.txt")`);
    const head = await evaluate(`(() => {
      const r = document.querySelector(".completion-menu .menu-head").getBoundingClientRect();
      return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
    })()`);
    await swipe(head, { x: head.x, y: head.y + 96 });
    await until(`!document.querySelector(".completion-menu")`);

    await evaluate(`draft(0, "")`);
    await evaluate(`draft(0, "@my")`);
    await until(`document.querySelector(".completion-menu")?.textContent.includes("my café file.txt")`);
    await evaluate(`draft(0, "@my caf")`);
    await until(`document.querySelector(".completion-menu")?.textContent.includes("my café file.txt")`);
    await evaluate(`document.querySelector(".completion-menu .menu-item").click()`);
    await until(`composer(0).value === "@my café file.txt" && !document.querySelector(".completion-menu")`);
    assert.equal(await evaluate(`document.querySelectorAll(".user").length`), 1);
  });
});

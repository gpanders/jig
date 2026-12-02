// Times the web UI's replay of a session in headless Chromium.
//
//   node bench/web.mjs JIG STATE CWD SESSION [RUNS]
//
// Starts `jig web --attach SESSION` in CWD with XDG_STATE_HOME=STATE, loads
// the page RUNS times (default 5), and prints the time from the start of
// each load to the first frame after the replay ends. It also prints when
// the replay started and ended. Set CHROMIUM to the
// browser's executable when it is not at the macOS default path.

import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const [jig, state, cwd, session, runsArg] = process.argv.slice(2);
if (!session) {
  console.error("usage: node bench/web.mjs JIG STATE CWD SESSION [RUNS]");
  process.exit(2);
}
const runs = Number(runsArg ?? 5);
const chromium = process.env.CHROMIUM ?? "/Applications/Chromium.app/Contents/MacOS/Chromium";

// Runs in the page before its own scripts. Records when the transcript
// stops hiding the replay, then waits for the frame that shows it.
const probe = `
  window.__replay = new Promise((resolve) => {
    let hidden = false;
    let started = 0;
    new MutationObserver(() => {
      const transcript = document.getElementById("transcript");
      if (!transcript) return;
      if (transcript.classList.contains("replaying")) {
        if (!hidden) started = performance.now();
        hidden = true;
      }
      else if (hidden) {
        hidden = false;
        const ended = performance.now();
        requestAnimationFrame(() => setTimeout(() => resolve({
          started,
          ended,
          shown: performance.now(),
          nodes: document.getElementsByTagName("*").length,
        })));
      }
    }).observe(document, { subtree: true, attributes: true, attributeFilter: ["class"] });
  });
`;

function lineFrom(stream, pattern) {
  return new Promise((resolve, reject) => {
    let text = "";
    stream.on("data", (chunk) => {
      text += chunk;
      const match = text.match(pattern);
      if (match) resolve(match[1]);
    });
    stream.on("end", () => reject(new Error(`no line matched ${pattern}: ${text}`)));
  });
}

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

const web = spawn(jig, ["web", "--attach", session], {
  cwd,
  env: { ...process.env, XDG_STATE_HOME: state },
  stdio: ["ignore", "pipe", "inherit"],
});
const profile = mkdtempSync(join(tmpdir(), "jig-bench-web-"));
const browser = spawn(chromium, [
  "--headless=new",
  "--remote-debugging-port=0",
  `--user-data-dir=${profile}`,
  "--window-size=1400,1000",
  "--no-first-run",
  "about:blank",
], { stdio: ["ignore", "ignore", "pipe"] });

try {
  const page = await lineFrom(web.stdout, /(http:\/\/127\.0\.0\.1:\d+\/\?token=\S+)/);
  const devtools = new Devtools(await lineFrom(browser.stderr, /DevTools listening on (ws:\S+)/));
  await devtools.open();
  const { targetId } = await devtools.send("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await devtools.send("Target.attachToTarget", { targetId, flatten: true });
  await devtools.send("Page.enable", {}, sessionId);
  await devtools.send("Page.addScriptToEvaluateOnNewDocument", { source: probe }, sessionId);

  const times = [];
  for (let run = 0; run < runs; run += 1) {
    await devtools.send("Page.navigate", { url: page }, sessionId);
    const { result } = await devtools.send("Runtime.evaluate", {
      expression: "window.__replay",
      awaitPromise: true,
      returnByValue: true,
    }, sessionId);
    const { started, ended, shown, nodes } = result.value;
    times.push(shown);
    const at = (ms) => `${ms.toFixed(0)} ms`;
    console.log(`run ${run + 1}: started ${at(started)}, ended ${at(ended)}, shown ${at(shown)}, ${nodes} elements`);
  }
  times.sort((a, b) => a - b);
  console.log(`min ${times[0].toFixed(0)} ms, median ${times[Math.floor(times.length / 2)].toFixed(0)} ms`);
} finally {
  const closed = new Promise((resolve) => browser.on("exit", resolve));
  browser.kill();
  web.kill();
  await closed;
  rmSync(profile, { recursive: true, force: true, maxRetries: 5 });
}

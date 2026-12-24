// Measures the work that the web UI does over time in headless Chromium.
//
//   node bench/web-power.mjs JIG [SECONDS]
//
// JIG must include the fake model. Starts `jig web` with an empty state
// directory and opens a phone-sized page. Prints one line for each state of
// the page, measured for SECONDS (default 8):
//
//   main      CPU time of the page's main thread, in ms per second
//   script    the part of `main` that ran scripts
//   browser   CPU time of the page's process and the graphics process
//   requests  requests per minute
//
// Compare the lines of two builds on the same machine. They do not predict
// the power use of a phone. Set CHROMIUM to the browser's executable when it
// is not at the macOS default path.

import { execFileSync, spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { Devtools, lineFrom } from "./devtools.mjs";

const [jig, secondsArg] = process.argv.slice(2);
if (!jig) {
  console.error("usage: node bench/web-power.mjs JIG [SECONDS]");
  process.exit(2);
}
const seconds = Number(secondsArg ?? 8);
const chromium = process.env.CHROMIUM ?? "/Applications/Chromium.app/Contents/MacOS/Chromium";
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// Keeps the page's event streams, so that a test can add messages to them.
const probe = `
  window.EventSource = class extends EventSource {
    constructor(...args) {
      super(...args);
      window.benchSource = this;
    }
  };
  window.benchSend = (method, params) => window.benchSource.onmessage({
    data: JSON.stringify({ method, agent: decodeURIComponent(location.hash.slice(1)), params }),
  });
  window.benchStream = (words) => {
    const text = "The quick **brown** fox runs \`code\` over a [link](https://example.com) and more text ".split(" ");
    for (let i = 0; i < words; i += 1) {
      window.benchWords = (window.benchWords ?? 0) + 1;
      const count = window.benchWords;
      const block = count % 700 === 0 ? "\\n\\n\`\`\`js\\nconst a = 1;\\n\`\`\`\\n\\n" : count % 120 === 0 ? "\\n\\n" : "";
      window.benchSend("text_delta", block + text[count % text.length] + " ");
    }
  };
`;

// A Unix socket's path has a limit of 104 bytes on macOS, so the path is short.
const root = mkdtempSync("/tmp/jb-");
const env = {
  ...process.env,
  HOME: root,
  TMPDIR: root,
  XDG_RUNTIME_DIR: root,
  XDG_STATE_HOME: join(root, "state"),
  XDG_CONFIG_HOME: join(root, "config"),
};
const web = spawn(resolve(jig), ["web", "--", "--no-init", "--model", "fake"], { cwd: root, env, stdio: ["ignore", "pipe", "inherit"] });
const browser = spawn(chromium, [
  "--headless=new",
  "--remote-debugging-port=0",
  `--user-data-dir=${join(root, "chromium")}`,
  "--no-first-run",
  "about:blank",
], { stdio: ["ignore", "ignore", "pipe"] });

function browserCpuMs() {
  const rows = execFileSync("ps", ["-axo", "ppid=,time=,command="], { encoding: "utf8", maxBuffer: 1 << 26 }).split("\n");
  let total = 0;
  for (const row of rows) {
    const [, parent, time, command] = row.match(/^\s*(\d+)\s+(\S+)\s+(.*)$/) ?? [];
    if (Number(parent) !== browser.pid || !/--type=(renderer|gpu-process)/.test(command)) continue;
    total += time.split(/[:-]/).reduce((sum, part) => sum * 60 + Number(part), 0) * 1000;
  }
  return total;
}

try {
  const url = await lineFrom(web.stdout, /(http:\/\/127\.0\.0\.1:\d+\/\?token=\S+)/);
  const devtools = new Devtools(await lineFrom(browser.stderr, /DevTools listening on (ws:\S+)/));
  await devtools.open();
  const { targetId } = await devtools.send("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await devtools.send("Target.attachToTarget", { targetId, flatten: true });
  const send = (method, params) => devtools.send(method, params, sessionId);
  const evaluate = async (expression) => {
    const { result, exceptionDetails } = await send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true });
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
    return result.value;
  };
  const until = async (expression) => {
    const deadline = Date.now() + 10_000;
    while (!(await evaluate(`Boolean(${expression})`))) {
      if (Date.now() > deadline) throw new Error(`timed out waiting for ${expression}`);
      await sleep(50);
    }
  };
  const prompt = (text) => evaluate(`(() => {
    const box = document.querySelector("footer textarea");
    box.value = ${JSON.stringify(text)};
    box.dispatchEvent(new Event("input", { bubbles: true }));
    setTimeout(() => document.querySelector("footer .send").click());
  })()`);

  let requests = 0;
  devtools.socket.addEventListener("message", (event) => {
    if (JSON.parse(event.data).method === "Network.requestWillBeSent") requests += 1;
  });
  const metrics = async () => {
    const { metrics: list } = await send("Performance.getMetrics");
    return Object.fromEntries(list.map(({ name, value }) => [name, value * 1000]));
  };
  const measure = async (name) => {
    await sleep(700);
    requests = 0;
    const start = performance.now();
    const cpu = browserCpuMs();
    const before = await metrics();
    await sleep(seconds * 1000);
    const after = await metrics();
    const browserMs = browserCpuMs() - cpu;
    const elapsed = (performance.now() - start) / 1000;
    const rate = (ms) => (ms / elapsed).toFixed(1).padStart(6);
    console.log(
      `${name.padEnd(24)} main ${rate(after.TaskDuration - before.TaskDuration)}  script ${rate(after.ScriptDuration - before.ScriptDuration)}` +
      `  browser ${rate(browserMs)}  requests ${((requests * 60) / elapsed).toFixed(0).padStart(3)}`,
    );
  };

  await send("Page.enable");
  await send("Network.enable");
  await send("Performance.enable", { timeDomain: "threadTicks" });
  await send("Emulation.setDeviceMetricsOverride", { width: 390, height: 844, deviceScaleFactor: 3, mobile: true });
  await send("Page.addScriptToEvaluateOnNewDocument", { source: probe });
  await send("Page.navigate", { url: `${url}#new` });
  await until(`document.querySelector("footer textarea") && window.benchSource?.readyState === 1`);
  await prompt("ping");
  await until(`document.body.textContent.includes("pong")`);
  await measure("idle");

  await prompt("sleep");
  await until(`document.querySelector(".mark.running, .mark.background")`);
  await measure("agent works");

  await evaluate(`benchSend("reply_started", { time: Date.now() }); window.benchTimer = setInterval(() => benchStream(2), 25)`);
  await measure("reply streams");
  await evaluate(`benchStream(8000)`);
  await measure("long reply streams");
  await evaluate(`clearInterval(window.benchTimer)`);
} finally {
  const closed = new Promise((resolve) => browser.on("exit", resolve));
  browser.kill();
  web.kill();
  await closed;
  rmSync(root, { recursive: true, force: true, maxRetries: 5 });
}

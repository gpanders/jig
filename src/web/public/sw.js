const TIMEOUT_MS = 10_000;

const screen = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>jig</title>
<style>
:root { color-scheme: light dark; --bg: #ffffff; --fg: #1f1f1f; --muted: #6b6b6b; --line: #e6e6e6; --soft: #f3f3f2; }
@media (prefers-color-scheme: dark) {
  :root { --bg: #1a1a1a; --fg: #ececec; --muted: #9a9a9a; --line: #2e2e2e; --soft: #262626; }
}
body {
  box-sizing: border-box; min-height: 100dvh; margin: 0; padding: 24px;
  display: flex; flex-direction: column; align-items: center; justify-content: center; text-align: center;
  background: var(--bg); color: var(--fg); font: 1rem/1.5 system-ui, -apple-system, "Segoe UI", sans-serif;
}
svg { width: 72px; height: 72px; margin-bottom: 16px; }
h1 { margin: 0; font-size: 1.375rem; font-weight: 600; }
p { max-width: 20em; margin: 8px 0 24px; color: var(--muted); }
button {
  min-width: 10em; min-height: 44px; padding: 0 20px; border: 1px solid var(--line); border-radius: 12px;
  background: var(--soft); color: inherit; font: inherit; font-weight: 500;
}
button:disabled { color: var(--muted); }
</style>
</head>
<body>
<svg viewBox="0 0 100 100" aria-hidden="true"><path d="M22 22H42A8.5 8.5 0 1 1 54 22H74V42A8.5 8.5 0 1 1 74 54V74H54A8.5 8.5 0 1 0 42 74H22V54A8.5 8.5 0 1 0 22 42Z" fill="#f7a21b" transform="translate(50 50) scale(1.2241) translate(-61.42 -32.48) rotate(-12)"/></svg>
<h1>Can’t reach jig</h1>
<p>Check your connection. Make sure that your computer is awake and that jig web is running.</p>
<button type="button">Try again</button>
<script>
const button = document.querySelector("button");
let checking = false;
async function check() {
  if (checking || document.hidden) return;
  checking = true;
  try {
    const response = await fetch("/app.webmanifest", { cache: "no-store", signal: AbortSignal.timeout(${TIMEOUT_MS}) });
    if (response.ok) location.reload();
  } catch {}
  checking = false;
}
button.addEventListener("click", () => {
  button.disabled = true;
  button.textContent = "Connecting…";
  location.reload();
});
addEventListener("online", check);
document.addEventListener("visibilitychange", check);
setInterval(check, 5000);
</script>
</body>
</html>
`;

function unreachable() {
  return new Response(screen, {
    status: 503,
    headers: { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" },
  });
}

async function open(request) {
  const timeout = new Promise((resolve) => setTimeout(resolve, TIMEOUT_MS));
  const response = await Promise.race([fetch(request).catch(() => undefined), timeout]);
  return !response || response.status >= 502 ? unreachable() : response;
}

addEventListener("install", () => skipWaiting());
addEventListener("fetch", (event) => {
  if (event.request.mode === "navigate" && event.request.destination === "document") {
    event.respondWith(open(event.request));
  }
});

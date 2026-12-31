import { mount } from "svelte";
import App from "./App.svelte";
import { loadMarkdown } from "./render.ts";
import { startPush } from "./push.svelte.ts";

function disableStandaloneZoom() {
  const standalone =
    matchMedia("(display-mode: standalone)").matches ||
    ("standalone" in navigator && Boolean((navigator as { standalone?: boolean }).standalone));
  if (!standalone) return;
  document.documentElement.dataset.standalone = "";
  const viewport = document.querySelector<HTMLMetaElement>('meta[name="viewport"]');
  if (viewport) {
    const entries = new Map(
      viewport.content
        .split(",")
        .map((part) => part.trim())
        .filter(Boolean)
        .map((part) => {
          const [key, ...rest] = part.split("=");
          return [key.trim().toLowerCase(), rest.join("=").trim()] as const;
        }),
    );
    entries.set("maximum-scale", "1");
    entries.set("user-scalable", "no");
    viewport.content = [...entries].map(([k, v]) => (v ? `${k}=${v}` : k)).join(", ");
  }
  const prevent = (event: Event) => event.preventDefault();
  document.addEventListener("gesturestart", prevent, { passive: false });
  document.addEventListener("gesturechange", prevent, { passive: false });
}

disableStandaloneZoom();
await loadMarkdown();
mount(App, { target: document.body });
startPush();
navigator.serviceWorker?.register("/sw.js").catch(() => {});

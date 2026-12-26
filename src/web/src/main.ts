import { mount } from "svelte";
import App from "./App.svelte";
import { loadMarkdown } from "./render.ts";
import { startPush } from "./push.svelte.ts";

await loadMarkdown();
mount(App, { target: document.body });
startPush();
navigator.serviceWorker?.register("/sw.js").catch(() => {});

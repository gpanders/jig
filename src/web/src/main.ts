import { mount } from "svelte";
import App from "./App.svelte";
import { startPush } from "./push.svelte.ts";

mount(App, { target: document.body });
startPush();
navigator.serviceWorker?.register("/sw.js").catch(() => {});

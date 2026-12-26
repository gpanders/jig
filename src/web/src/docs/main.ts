import { mount } from "svelte";
import { loadMarkdown } from "../render.ts";
import DocsApp from "./DocsApp.svelte";

await loadMarkdown();
mount(DocsApp, { target: document.body });

<script lang="ts">
  import { onMount } from "svelte";
  import { wrapArtifactDocument, wrapStandaloneTabDocument } from "../render.ts";

  let {
    html,
    kind,
    caption = "",
    heading = "",
    fill = false,
    data,
    hasData = false,
    dataVersion = 0,
    allowedActions = [],
    onAction,
  }: {
    html: string;
    kind: "html" | "svg";
    caption?: string;
    heading?: string;
    fill?: boolean;
    data?: unknown;
    hasData?: boolean;
    dataVersion?: number;
    allowedActions?: readonly string[];
    onAction?: (name: string, args: unknown) => Promise<unknown>;
  } = $props();

  const THEME_KEYS = [
    "--bg", "--soft", "--fg", "--muted", "--accent", "--line", "--hover", "--error", "--warning", "--hint", "--sans", "--mono",
  ];
  const nonce = typeof crypto !== "undefined" && "randomUUID" in crypto
    ? crypto.randomUUID()
    : `${Date.now()}-${Math.random().toString(36).slice(2)}`;

  let iframe = $state<HTMLIFrameElement | null>(null);
  let measured = $state(160);
  let expanded = $state(false);
  let frameLoaded = false;
  let loadGen = 0;

  function readThemeVars(): Record<string, string> {
    if (typeof document === "undefined" || !document.body) return {};
    const style = getComputedStyle(document.body);
    const vars: Record<string, string> = {};
    for (const key of THEME_KEYS) {
      const value = style.getPropertyValue(key).trim();
      if (value) vars[key] = value;
    }
    const scheme = style.colorScheme?.trim();
    if (scheme) vars["color-scheme"] = scheme;
    return vars;
  }

  const srcdoc = $derived(wrapArtifactDocument(html, kind, nonce, readThemeVars()));
  const frameHeight = $derived(Math.max(80, Math.min(measured, expanded ? 4000 : 600)));
  const shownCaption = $derived(caption && caption !== heading ? caption : "");

  function postTheme() {
    iframe?.contentWindow?.postMessage({ type: "jig-artifact-theme", nonce, vars: readThemeVars() }, "*");
  }

  function postData() {
    if (!hasData || !iframe?.contentWindow) return;
    iframe.contentWindow.postMessage({ type: "jig-surface-update", nonce, data: $state.snapshot(data) }, "*");
  }

  function onLoad() {
    frameLoaded = true;
    postTheme();
    postData();
  }

  $effect(() => {
    void srcdoc;
    frameLoaded = false;
    loadGen += 1;
  });

  $effect(() => {
    void dataVersion;
    void data;
    if (frameLoaded && hasData) postData();
  });

  function openInTab() {
    const tabDoc = wrapStandaloneTabDocument(html, kind, readThemeVars(), heading || caption || "Artifact");
    const blob = new Blob([tabDoc], { type: "text/html;charset=utf-8" });
    const url = URL.createObjectURL(blob);
    window.open(url, "_blank", "noopener,noreferrer");
    setTimeout(() => URL.revokeObjectURL(url), 60_000);
  }

  onMount(() => {
    const onMessage = (event: MessageEvent) => {
      if (!iframe || event.source !== iframe.contentWindow) return;
      const msg = event.data as Record<string, unknown> | null;
      if (!msg || typeof msg !== "object" || msg.nonce !== nonce) return;
      if (msg.type === "jig-artifact-height") {
        const height = msg.height;
        if (typeof height === "number" && Number.isFinite(height) && height > 0) {
          measured = Math.ceil(height);
        }
        return;
      }
      if (msg.type === "jig-action") {
        const id = msg.id;
        const name = msg.name;
        const args = msg.args;
        const target = iframe.contentWindow;
        const gen = loadGen;
        const postResult = (payload: { ok: true; result: unknown } | { ok: false; error: string }) => {
          if (gen !== loadGen || iframe?.contentWindow !== target) return;
          target?.postMessage({ type: "jig-action-result", nonce, id, ...payload }, "*");
        };
        if (typeof name !== "string" || !name || !allowedActions.includes(name) || !onAction) {
          postResult({ ok: false, error: "action not allowed" });
          return;
        }
        Promise.resolve()
          .then(() => onAction(name, args))
          .then(
            (result) => postResult({ ok: true, result }),
            (err) => postResult({ ok: false, error: err instanceof Error ? err.message : String(err) }),
          );
      }
    };
    window.addEventListener("message", onMessage);

    const observer = new MutationObserver(postTheme);
    if (document.body) {
      observer.observe(document.body, { attributes: true, attributeFilter: ["class", "style", "data-theme", "data-font"] });
    }
    const media = window.matchMedia?.("(prefers-color-scheme: dark)");
    media?.addEventListener?.("change", postTheme);

    return () => {
      window.removeEventListener("message", onMessage);
      observer.disconnect();
      media?.removeEventListener?.("change", postTheme);
    };
  });
</script>

<div class="artifact-wrap" class:fill>
  <div class="artifact-bar">
    {#if shownCaption}<span class="caption">{shownCaption}</span>{/if}
    <span class="spacer"></span>
    {#if !fill && measured > 600}
      <button type="button" class="action" onclick={() => (expanded = !expanded)}>
        {expanded ? "Fit" : "Expand"}
      </button>
    {/if}
    <button type="button" class="action" onclick={openInTab}>Open</button>
  </div>
  <iframe
    bind:this={iframe}
    class="artifact-frame"
    sandbox="allow-scripts"
    {srcdoc}
    onload={onLoad}
    title={heading || caption || "Artifact"}
    style:height={fill ? undefined : `${frameHeight}px`}
  ></iframe>
</div>

<style>
  .artifact-wrap {
    display: flex;
    flex-direction: column;
    gap: 6px;
    width: 100%;
  }
  .artifact-wrap.fill {
    flex: 1;
    min-height: 0;
  }
  .artifact-wrap.fill .artifact-frame {
    flex: 1;
    min-height: 240px;
    height: 100%;
  }
  .artifact-bar {
    display: flex;
    align-items: center;
    gap: 8px;
    font-size: var(--smaller);
    color: var(--muted);
  }
  .caption {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .spacer {
    flex: 1;
  }
  .action {
    border: 1px solid var(--line);
    border-radius: 5px;
    background: transparent;
    color: var(--muted);
    font-size: var(--smaller);
    padding: 1px 7px;
    cursor: pointer;
  }
  .action:hover {
    color: var(--fg);
    background: var(--hover);
  }
  .artifact-frame {
    width: 100%;
    border: 0;
    border-radius: 6px;
    background: var(--bg);
    display: block;
  }
</style>

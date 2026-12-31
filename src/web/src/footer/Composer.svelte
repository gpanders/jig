<script lang="ts">
  import { tick } from "svelte";
  import { usePane } from "../context.ts";
  import { app, small } from "../state.svelte.ts";
  import { workspace } from "../stream.ts";
  import CompletionMenu from "./CompletionMenu.svelte";
  import Listening from "./Listening.svelte";
  import Part from "./Part.svelte";
  import PlayButton from "./PlayButton.svelte";
  import { encode, imageFiles } from "./image.ts";
  import { expandAtomicDeletion, utf8ToUtf16 } from "./paste.ts";
  import { encodeAudio, formatDuration, shape, startRecording, voiceSupported, type VoiceRecorder } from "./voice.ts";
  import { labelFor } from "../keys.ts";
  import { showToast } from "../toast.svelte.ts";

  const pane = usePane();
  const feed = $derived(pane.feed);
  const connection = $derived(pane.connection);
  const request = $derived(connection.request);

  let prompt = $state<HTMLTextAreaElement>();
  let mirror = $state<HTMLElement>();
  let composer = $state<HTMLElement>();
  let listening = $state<HTMLElement>();
  let files = $state<HTMLInputElement>();
  let dropping = $state(false);
  let shiftHeld = $state(false);
  let composing = $state(false);
  let voiceState = $state<"idle" | "recording" | "stopping">("idle");
  let voiceSeconds = $state(0);
  let recorder = $state.raw<VoiceRecorder | null>(null);
  let voiceTick: ReturnType<typeof setInterval> | undefined;
  let voiceGen = 0;
  const uid = $props.id();
  const menuId = `${uid}-completion`;

  const voiceAvailable = voiceSupported();
  const canVoice = $derived(voiceAvailable && connection.canTranscribe);
  const promptEmpty = $derived(!pane.prompt.trim() && pane.attachments.length === 0 && !pane.recording);
  const menuOpen = $derived(Boolean(pane.completion && voiceState === "idle"));
  const activeProvider = $derived(
    pane.completion ? connection.attachmentProviders.find((p) => p.name === pane.completion!.provider) : undefined,
  );
  const activeOptionId = $derived(
    menuOpen && pane.completion && pane.completion.filtered.length > 0
      ? `${menuId}-opt-${pane.completion.selected}`
      : undefined,
  );

  type MirrorSegment = { text: string; annotated: boolean; unavailable: boolean };

  const mirrorSegments = $derived.by((): MirrorSegment[] => {
    const text = pane.prompt;
    if (!text) return [];
    const sorted = [...pane.annotations].sort((a, b) => a.range.start - b.range.start);
    const segs: MirrorSegment[] = [];
    let last = 0;
    for (const ann of sorted) {
      const start = utf8ToUtf16(text, ann.range.start);
      const end = utf8ToUtf16(text, ann.range.end);
      if (start < last || start >= end || end > text.length) continue;
      if (start > last) segs.push({ text: text.slice(last, start), annotated: false, unavailable: false });
      segs.push({ text: text.slice(start, end), annotated: true, unavailable: !ann.available });
      last = end;
    }
    if (last < text.length) segs.push({ text: text.slice(last), annotated: false, unavailable: false });
    if (text.endsWith("\n")) segs.push({ text: "\u200b", annotated: false, unavailable: false });
    return segs;
  });

  // An on-screen keyboard has no Shift+Enter, so Enter adds a line and the button sends.
  const touch = matchMedia("(pointer: coarse)");

  const recordKey = $derived(labelFor(app.options.keys, "web.record"));
  const withRecordKey = (title: string) => (recordKey ? `${title} (${recordKey})` : title);

  const stop = $derived(feed.running && promptEmpty && voiceState === "idle");
  const stopTitle = $derived(shiftHeld ? "Stop and end all jobs" : "Stop");
  const placeholder = "Message jig";

  function syncMirrorScroll() {
    if (!mirror || !prompt) return;
    mirror.scrollTop = prompt.scrollTop;
    mirror.scrollLeft = prompt.scrollLeft;
  }

  $effect(() => {
    void pane.prompt;
    void pane.annotations;
    if (!prompt || voiceState !== "idle") return;
    prompt.style.height = "auto";
    prompt.style.height = `${prompt.scrollHeight}px`;
    syncMirrorScroll();
  });

  $effect(() => {
    if (workspace.focused === pane) listening?.focus();
  });

  function attach(given: File[]) {
    for (const file of given) pane.attach(file, encode);
  }

  function endVoice() {
    clearInterval(voiceTick);
    recorder = null;
    voiceState = "idle";
    pane.capturing = false;
    pane.restoreFailed();
    void focusPrompt();
  }

  /** Focuses the prompt box unless the focus is outside the composer. */
  async function focusPrompt() {
    const active = document.activeElement;
    if (touch.matches || workspace.focused !== pane || (active !== document.body && !composer?.contains(active))) return;
    await tick();
    prompt?.focus();
  }

  function cancelVoice() {
    voiceGen += 1;
    recorder?.cancel();
    endVoice();
  }

  /** Ends the recording and attaches it to the prompt. Returns whether a recording was attached. */
  async function attachRecording(): Promise<boolean> {
    if (!recorder) return false;
    clearInterval(voiceTick);
    const gen = voiceGen;
    const { agent, connection } = pane;
    voiceState = "stopping";
    try {
      const { levels } = recorder;
      const blob = await recorder.stop();
      if (!blob) return false;
      const audio = await encodeAudio(blob);
      if (gen !== voiceGen || pane.agent !== agent || pane.connection !== connection) return false;
      pane.recording = { audio, url: URL.createObjectURL(blob), seconds: voiceSeconds, levels: shape(levels, 40), problem: "" };
      return true;
    } catch (err) {
      if (gen === voiceGen) showToast("err", `Voice failed: ${err instanceof Error ? err.message : String(err)}`);
      return false;
    } finally {
      if (gen === voiceGen) endVoice();
    }
  }

  async function toggleVoice() {
    if (voiceState === "stopping" || pane.recording) return;
    if (voiceState === "recording") {
      await attachRecording();
      return;
    }
    const gen = ++voiceGen;
    pane.dismissCompletion();
    try {
      const active = await startRecording(() => void attachRecording());
      if (gen !== voiceGen || pane.recording) {
        active.cancel();
        return;
      }
      recorder = active;
      voiceSeconds = 0;
      voiceState = "recording";
      pane.capturing = true;
      voiceTick = setInterval(() => (voiceSeconds += 1), 1000);
    } catch (err) {
      if (gen !== voiceGen) return;
      showToast("err", `Microphone unavailable: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  $effect(() => {
    const current = pane;
    current.toggleVoice = canVoice && !pane.recording && voiceState !== "stopping" ? () => void toggleVoice() : null;
    return () => (current.toggleVoice = null);
  });

  $effect(() => {
    void [pane.agent, pane.connection];
    return () => {
      voiceGen += 1;
      clearInterval(voiceTick);
      recorder?.cancel();
      recorder = null;
      voiceState = "idle";
      pane.capturing = false;
    };
  });

  async function submitPrompt(interrupt: boolean) {
    if (voiceState === "stopping") return;
    if (voiceState === "recording") {
      const { agent, connection } = pane;
      if (!(await attachRecording())) return;
      if (pane.agent !== agent || pane.connection !== connection) return;
    }
    await pane.submit(interrupt);
  }

  function selectCompletionOption(index: number) {
    if (!prompt) return;
    pane.setCompletionSelected(index);
    const accepted = pane.acceptCompletion();
    if (accepted) {
      prompt.value = accepted.text;
      prompt.setSelectionRange(accepted.cursor, accepted.cursor);
    }
    prompt.focus();
  }

  function keydown(event: KeyboardEvent) {
    if (event.key === "Escape" && voiceState === "recording") {
      event.preventDefault();
      cancelVoice();
      return;
    }
    if (event.isComposing || composing) return;
    const mod = event.metaKey || event.ctrlKey;
    if (mod && !event.altKey && prompt && voiceState === "idle") {
      const lower = event.key.toLowerCase();
      if (lower === "z") {
        const restored = event.shiftKey ? pane.redo() : pane.undo();
        if (restored !== null) {
          event.preventDefault();
          prompt.value = restored;
          return;
        }
      } else if (lower === "y" && event.ctrlKey && !event.metaKey) {
        const restored = pane.redo();
        if (restored !== null) {
          event.preventDefault();
          prompt.value = restored;
          return;
        }
      }
    }
    if (menuOpen && prompt) {
      if (event.key === "ArrowDown") {
        event.preventDefault();
        pane.moveCompletion(1);
        return;
      }
      if (event.key === "ArrowUp") {
        event.preventDefault();
        pane.moveCompletion(-1);
        return;
      }
      if (event.key === "Escape") {
        event.preventDefault();
        pane.dismissCompletion();
        return;
      }
      if (event.key === "Tab" || (event.key === "Enter" && !event.shiftKey && !event.altKey)) {
        const accepted = pane.acceptCompletion();
        if (accepted) {
          event.preventDefault();
          prompt.value = accepted.text;
          prompt.setSelectionRange(accepted.cursor, accepted.cursor);
          return;
        }
        if (pane.completion || event.key === "Tab") {
          event.preventDefault();
          return;
        }
      }
    }
    if ((event.key === "Backspace" || event.key === "Delete") && prompt && pane.markers.length > 0) {
      const start = prompt.selectionStart ?? 0;
      const end = prompt.selectionEnd ?? start;
      const delStart = start === end && event.key === "Backspace" ? Math.max(0, start - 1) : start;
      const delEnd = start === end && event.key === "Delete" ? Math.min(pane.prompt.length, end + 1) : end;
      if (delEnd > delStart) {
        const expanded = expandAtomicDeletion(pane.prompt, pane.markers, delStart, delEnd);
        if (expanded.removed) {
          event.preventDefault();
          const next = pane.prompt.slice(0, expanded.start) + pane.prompt.slice(expanded.end);
          pane.setPrompt(next);
          prompt.value = next;
          prompt.setSelectionRange(expanded.start, expanded.start);
          pane.syncCompletion(expanded.start);
          return;
        }
      }
    }
    if (event.key !== "Enter" || event.shiftKey) return;
    if (touch.matches && !event.altKey && voiceState === "idle") return;
    event.preventDefault();
    void submitPrompt(event.altKey);
  }

  function handleKeyup(event: KeyboardEvent) {
    if (composing || !prompt || voiceState !== "idle") return;
    if (event.key === "ArrowLeft" || event.key === "ArrowRight" || event.key === "Home" || event.key === "End") {
      pane.syncCompletion(prompt.selectionStart ?? pane.prompt.length);
    }
  }

  function paste(event: ClipboardEvent) {
    const given = imageFiles(event.clipboardData);
    if (given.length > 0) {
      event.preventDefault();
      attach(given);
      return;
    }
    const raw = event.clipboardData?.getData("text/plain");
    if (!raw || !prompt || event.target !== prompt) return;
    event.preventDefault();
    const start = prompt.selectionStart ?? pane.prompt.length;
    const end = prompt.selectionEnd ?? start;
    const result = pane.insertPaste(raw, start, end);
    prompt.value = result.text;
    prompt.setSelectionRange(result.cursor, result.cursor);
  }

  // A paste outside any text field goes to the focused pane.
  function pasteAnywhere(event: ClipboardEvent) {
    if (workspace.focused !== pane) return;
    const target = event.target as HTMLElement | null;
    if (target === prompt || target?.tagName === "INPUT" || target?.tagName === "TEXTAREA") return;
    paste(event);
  }

  function drop(event: DragEvent) {
    dropping = false;
    const given = imageFiles(event.dataTransfer);
    if (given.length === 0) return;
    event.preventDefault();
    event.stopPropagation();
    attach(given);
  }

  function hasFiles(event: DragEvent) {
    return event.dataTransfer?.types?.includes("Files") ?? false;
  }

  function sendOrStop(event: MouseEvent) {
    if (stop) {
      if (event.shiftKey) pane.run("stop");
      else request("interrupt", pane.agent);
    } else {
      void submitPrompt(false);
    }
    if (!touch.matches) prompt?.focus();
  }
</script>

<svelte:window
  onkeydown={(event) => {
    if (event.key === "Shift") shiftHeld = true;
  }}
  onkeyup={(event) => {
    if (event.key === "Shift") shiftHeld = false;
  }}
  onblur={() => (shiftHeld = false)}
/>

<svelte:document
  onkeydown={(event) => voiceState === "recording" && workspace.focused === pane && event.target === document.body && keydown(event)}
  onpaste={pasteAnywhere}
  ondragover={(event) => hasFiles(event) && event.preventDefault()}
  ondrop={(event) => workspace.focused === pane && !composer?.contains(event.target as Node) && drop(event)}
/>

{#if pane.attachments.length > 0 || pane.recording}
  <div class="attachments">
    {#if pane.recording}
      {@const { url, seconds, problem } = pane.recording}
      <div class="attachment recording-chip" class:failed={problem}>
        <PlayButton {url} />
        <span class="label">{problem || "Recording"} {formatDuration(seconds)}</span>
        <button class="remove" type="button" title="Remove recording" aria-label="Remove recording" onclick={() => pane.removeRecording()}>×</button>
      </div>
    {/if}
    {#each pane.attachments as item (item.id)}
      <div class="attachment" class:encoding={item.encoding} class:failed={item.error}>
        {#if item.previewUrl}<img src={item.previewUrl} alt={item.name} />{/if}
        <span class="label">{item.error || (item.encoding ? `Reading ${item.name}…` : item.name)}</span>
        <button class="remove" type="button" title="Remove image" aria-label={`Remove ${item.name}`} onclick={() => pane.removeAttachment(item.id)}>×</button>
      </div>
    {/each}
  </div>
{/if}
<div class="box" class:voice-active={voiceState !== "idle"} class:menu-open={menuOpen}>
{#if menuOpen && pane.completion}
  <CompletionMenu
    id={menuId}
    session={pane.completion}
    provider={activeProvider}
    onSelect={selectCompletionOption}
    onHover={(idx) => pane.setCompletionSelected(idx)}
    onDismiss={() => pane.dismissCompletion()}
  />
{/if}
<div
  class="composer"
  class:drop={dropping}
  class:menu-open={menuOpen}
  role="group"
  bind:this={composer}
  ondragover={(event) => {
    if (!hasFiles(event)) return;
    event.preventDefault();
    dropping = true;
  }}
  ondragleave={() => (dropping = false)}
  ondrop={drop}
>
  <input
    type="file"
    accept="image/*"
    multiple
    hidden
    bind:this={files}
    onchange={() => {
      const given = [...(files!.files ?? [])];
      if (given.length > 0) attach(given);
      files!.value = "";
    }}
  />
  <button class="icon-button attach" type="button" title="Attach image" aria-label="Attach image" onclick={() => files?.click()}>
    <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="14" rx="2" /><circle cx="8.5" cy="10" r="1.5" /><path d="m21 15-5-5L5 19" /></svg>
  </button>
  {#if small.current}
    <button class="icon-button commands" type="button" aria-label="Commands" onclick={() => (app.paletteOpen = true)}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m5 7 5 5-5 5M12 17h7" /></svg>
    </button>
  {/if}
  {#if voiceState !== "idle"}
    <!-- svelte-ignore a11y_no_noninteractive_element_interactions -->
    <div class="listening" role="group" aria-label="Voice recording" tabindex="-1" bind:this={listening} onkeydown={keydown}>
      <Listening levels={recorder?.levels ?? []} draft={pane.prompt.trim()} />
    </div>
  {/if}
  <div class="editor-field" hidden={voiceState !== "idle"}>
    <div class="mirror" aria-hidden="true" bind:this={mirror}>{#each mirrorSegments as seg, i (i)}{#if seg.annotated}<mark class="ref-highlight" class:unavailable={seg.unavailable}>{seg.text}</mark>{:else}{seg.text}{/if}{/each}</div>
    <textarea
      rows="1"
      {placeholder}
      role="combobox"
      aria-autocomplete="list"
      aria-expanded={menuOpen}
      aria-controls={menuOpen ? menuId : undefined}
      aria-activedescendant={activeOptionId}
      bind:this={prompt}
      value={pane.prompt}
      oninput={(event) => {
        const el = event.currentTarget as HTMLTextAreaElement;
        pane.setPrompt(el.value);
        if (!composing) pane.syncCompletion(el.selectionStart ?? el.value.length);
      }}
      oncompositionstart={() => {
        composing = true;
      }}
      oncompositionend={(event) => {
        composing = false;
        const el = event.currentTarget as HTMLTextAreaElement;
        pane.setPrompt(el.value);
        pane.syncCompletion(el.selectionStart ?? el.value.length);
      }}
      onkeyup={handleKeyup}
      onclick={() => {
        if (!composing && prompt && voiceState === "idle") {
          pane.syncCompletion(prompt.selectionStart ?? pane.prompt.length);
        }
      }}
      onscroll={syncMirrorScroll}
      onkeydown={keydown}
      onpaste={paste}
    ></textarea>
  </div>
  {#if voiceState !== "idle"}
    <div class="voice-controls recording">
      <button
        class="icon-button voice-cancel"
        type="button"
        title="Cancel recording (Esc)"
        aria-label="Cancel recording"
        onclick={cancelVoice}
      >
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M18 6 6 18M6 6l12 12" /></svg>
      </button>
      <button
        class="icon-button voice recording"
        type="button"
        disabled={voiceState === "stopping"}
        title={withRecordKey("Stop and attach")}
        aria-label="Stop and attach"
        onclick={() => void toggleVoice()}
      >
        <span class="rec-dot" aria-hidden="true"></span>
        <span class="rec-time">{formatDuration(voiceSeconds)}</span>
      </button>
    </div>
  {:else if canVoice && !pane.recording}
    <button class="icon-button voice" type="button" title={withRecordKey("Dictate")} aria-label="Dictate" onclick={() => void toggleVoice()}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="3" width="6" height="12" rx="3" /><path d="M5 10a7 7 0 0 0 14 0M12 19v3M8 22h8" /></svg>
    </button>
  {/if}
  <button
    class="icon-button send"
    type="button"
    disabled={!stop && (voiceState === "stopping" || (promptEmpty && voiceState !== "recording"))}
    title={stop
      ? stopTitle
      : voiceState === "recording"
        ? feed.running
          ? "Stop recording and queue (Enter)"
          : "Stop recording and send (Enter)"
        : feed.running
          ? "Queue (Enter) or interrupt (Alt+Enter)"
          : "Send (Enter)"}
    aria-label={stop ? stopTitle : "Send"}
    onclick={sendOrStop}
  >
    {#if stop}
      <svg viewBox="0 0 24 24"><rect x="4.5" y="4.5" width="15" height="15" rx="2.5" fill="currentColor" /></svg>
    {:else}
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"
        ><path d="M12 19V5M6 11l6-6 6 6" /></svg
      >
    {/if}
  </button>
</div>
<div class="meta">
  {#each app.options.footer as part}<Part {part} />{/each}
</div>
</div>

<style>
  .attachments { display: flex; flex-wrap: wrap; gap: 8px; }
  .attachment {
    position: relative; display: flex; align-items: center; gap: 8px;
    border: 1px solid var(--line); background: var(--soft); border-radius: 8px;
    padding: 4px 26px 4px 4px; max-width: 220px; font-size: var(--smaller);
  }
  .attachment.encoding { opacity: .65; }
  .attachment.failed { border-color: var(--error); color: var(--error); }
  .attachment img { width: 40px; height: 40px; object-fit: cover; border-radius: 5px; display: block; flex-shrink: 0; }
  .label { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: var(--muted); }
  .failed .label { color: var(--error); }
  .remove {
    position: absolute; top: 2px; right: 2px; width: 20px; height: 20px; padding: 0; border: 0;
    border-radius: 50%; display: flex; align-items: center; justify-content: center;
    color: var(--muted); font-size: var(--font); line-height: 1;
  }
  .remove:hover { background: var(--hover); color: var(--fg); }
  .box { position: relative; }
  .composer {
    display: flex; align-items: flex-end; gap: 8px; border: 1px solid var(--line); border-radius: 14px;
    padding: 8px 8px 8px 10px; background: var(--bg);
  }
  .composer.menu-open { border-top-left-radius: 0; border-top-right-radius: 0; }
  .composer:focus-within { border-color: var(--faint); }
  .box.menu-open:focus-within :global(.completion-menu) { border-color: var(--faint); }
  .composer.drop { border-color: var(--accent); background: var(--soft); }
  :global([data-theme="warm"]) .composer { border-radius: 10px; box-shadow: 0 2px 10px rgb(0 0 0 / 5%); }
  :global([data-theme="warm"]) .composer.menu-open { border-top-left-radius: 0; border-top-right-radius: 0; }
  .attach, .send, .voice, .voice-cancel { width: 32px; height: 32px; display: flex; align-items: center; justify-content: center; flex-shrink: 0; }
  .attach svg, .send svg, .voice svg, .voice-cancel svg { width: 20px; height: 20px; }
  .voice-controls { display: flex; align-items: center; gap: 4px; flex-shrink: 0; }
  .voice { color: var(--muted); padding: 0; }
  .voice:hover { color: var(--fg); }
  .voice-cancel { color: var(--muted); padding: 0; }
  .voice-cancel:hover { color: var(--fg); }
  .voice.recording {
    width: auto; padding: 0 10px; gap: 6px; border-radius: 999px;
    background: color-mix(in srgb, var(--error) 14%, transparent);
    color: var(--error); font-size: var(--smaller); font-variant-numeric: tabular-nums;
  }
  .rec-dot {
    width: 8px; height: 8px; border-radius: 50%; background: var(--error);
  }
  .listening { flex: 1; min-width: 0; padding: 4px 0; outline: 0; }
  .editor-field {
    position: relative;
    flex: 1;
    min-width: 0;
  }
  .mirror, textarea {
    display: block;
    width: 100%;
    border: 0;
    padding: 4px 0;
    min-height: 1.6em;
    max-height: 40vh;
    line-height: 1.5;
    font: inherit;
    white-space: pre-wrap;
    overflow-wrap: break-word;
    word-break: break-word;
  }
  .mirror {
    position: absolute;
    inset: 0;
    pointer-events: none;
    overflow: hidden;
    color: transparent;
  }
  .ref-highlight {
    color: transparent;
    background: color-mix(in srgb, var(--reference) 16%, transparent);
    border-bottom: 1.5px solid var(--reference);
    border-radius: 3px;
  }
  .ref-highlight.unavailable {
    background: color-mix(in srgb, var(--reference-unavailable) 18%, transparent);
    border-bottom-color: var(--reference-unavailable);
    text-decoration: line-through;
    text-decoration-color: var(--reference-unavailable);
  }
  textarea {
    position: relative;
    outline: 0;
    resize: none;
    background: transparent;
    overflow-y: auto;
  }
  .send { color: var(--fg); padding: 0; }
  .send:disabled { opacity: .35; cursor: default; }
  @media (pointer: coarse) {
    .attach, .send, .voice, .voice-cancel { width: 36px; height: 36px; }
    .voice.recording { width: auto; height: 36px; }
  }
  .meta {
    display: flex; align-items: center; gap: 10px;
    padding: 6px 4px 0; font-size: var(--smaller); color: var(--muted);
  }
  .meta :global(.picker svg) { width: 12px; height: 12px; }
  @media (max-width: 760px) {
    .box {
      display: grid; grid-template-columns: auto auto minmax(0, 1fr) auto auto; align-items: center;
      padding: 8px; border: 1px solid var(--line); border-radius: 22px;
    }
    .box.menu-open { border-top-left-radius: 0; border-top-right-radius: 0; }
    .box.menu-open :global(.completion-menu) {
      left: -1px; right: -1px; bottom: 100%; border-radius: 22px 22px 0 0;
    }
    .box:focus-within { border-color: var(--faint); }
    .box { position: relative; }
  .composer { display: contents; }
    .editor-field, .listening { grid-column: 1 / -1; padding: 0 8px 8px; }
    .mirror, textarea { padding: 4px 0 0; }
    .attach, .commands, .meta, .voice, .voice-controls, .send { grid-row: 2; }
    .attach, .commands, .send, .voice, .voice-cancel { display: flex; align-items: center; justify-content: center; width: 44px; height: 44px; }
    .voice.recording { width: auto; height: 36px; padding: 0 12px; }
    .commands svg { width: 20px; height: 20px; }
    .attach { grid-column: 1; }
    .commands { grid-column: 2; }
    .meta { grid-column: 3; padding: 0 4px; min-width: 0; overflow: hidden; }
    .voice, .voice-controls { grid-column: 4; }
    .voice-controls { margin-right: 4px; }
    .send { position: relative; grid-column: 5; color: var(--bg); }
    .send::before {
      content: ""; position: absolute; width: 36px; height: 36px; border-radius: 50%; background: var(--fg);
    }
    .send svg { position: relative; width: 18px; height: 18px; }
    .voice-active .meta { display: none; }
  }
  @media (max-width: 360px) {
    .meta :global(.cost) { display: none; }
  }
</style>

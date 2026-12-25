<script lang="ts">
  import { usePane } from "../context.ts";
  import type { Level, PromptMedium } from "$protocol";
  import { fitPath, shortPath } from "../path.ts";
  import { app, levels, small, token } from "../state.svelte.ts";
  import { workspace } from "../stream.ts";
  import { contextMeter } from "../usage.ts";
  import Picker from "./Picker.svelte";
  import { encode, imageFiles } from "./image.ts";
  import {
    formatDuration,
    insertTranscript,
    joinTranscript,
    openTranscribeStream,
    startRecording,
    startStreamingRecording,
    streamingVoiceSupported,
    TranscribeStreamError,
    voiceSupported,
    type StreamingRecorder,
    type TranscribeStream,
    type VoiceRecorder,
  } from "./voice.ts";
  import { showToast } from "../toast.svelte.ts";

  const pane = usePane();
  const feed = $derived(pane.feed);
  const connection = $derived(pane.connection);
  const request = $derived(connection.request);
  const choices = $derived(levels(connection.models, feed.selection.model));

  let prompt = $state<HTMLTextAreaElement>();
  let composer = $state<HTMLElement>();
  let files = $state<HTMLInputElement>();
  let cwdEl = $state<HTMLElement>();
  let cwdWidth = $state(0);
  let dropping = $state(false);
  let shiftHeld = $state(false);
  let voiceState = $state<"idle" | "recording" | "transcribing">("idle");
  let voiceSeconds = $state(0);
  let recorder: VoiceRecorder | null = null;
  let streamRecorder: StreamingRecorder | null = null;
  let transcribeStream: TranscribeStream | null = null;
  let streamOpenAbort: AbortController | null = null;
  let voiceTick: ReturnType<typeof setInterval> | null = null;
  let voiceGen = 0;
  let voiceBaseBefore = "";
  let voiceBaseAfter = "";
  let voiceBaseMedium: PromptMedium = "text";
  let committedTranscript = "";
  let interimTranscript = "";
  let interimSeq = 0;
  let latestAppliedSeq = 0;
  let interimInFlight = false;

  const voiceAvailable = voiceSupported();
  const canVoice = $derived(voiceAvailable && feed.available.has("transcribe"));
  const canStreamVoice = $derived(connection.transcriptionModels.some((choice) => choice.streaming));
  const promptEmpty = $derived(!pane.prompt.trim() && pane.attachments.length === 0);

  let measureCtx: CanvasRenderingContext2D | null = null;
  function textWidth(text: string, font: string): number {
    measureCtx ??= document.createElement("canvas").getContext("2d");
    if (!measureCtx) return 0;
    measureCtx.font = font;
    return measureCtx.measureText(text).width;
  }

  // An on-screen keyboard has no Shift+Enter, so Enter adds a line and the button sends.
  const touch = matchMedia("(pointer: coarse)");

  const stop = $derived(feed.running && promptEmpty && voiceState !== "recording");
  const stopTitle = $derived(shiftHeld ? "Stop and end all jobs" : "Stop");
  const placeholder = "Message jig";

  const cwd = $derived(connection.agents.get(pane.agent)?.cwd || connection.session?.cwd || "");
  const displayCwd = $derived.by(() => {
    if (!cwd) return "";
    void app.look.font;
    void app.look.theme;
    const el = cwdEl;
    const width = cwdWidth;
    if (!el || width <= 0) return shortPath(cwd);
    const style = getComputedStyle(el);
    const font = style.font || `${style.fontStyle} ${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
    return fitPath(cwd, width, (candidate) => textWidth(candidate, font));
  });

  $effect(() => {
    const el = cwdEl;
    if (!el) {
      cwdWidth = 0;
      return;
    }
    cwdWidth = el.clientWidth;
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver((entries) => {
      cwdWidth = entries[0]?.contentRect.width ?? el.clientWidth;
    });
    observer.observe(el);
    return () => observer.disconnect();
  });

  const cost = $derived.by(() => {
    if (!feed.usage) return "";
    const { usd, unpriced } = feed.usage.cost;
    return usd || unpriced ? `$${usd.toFixed(2)}${unpriced ? "+" : ""}` : "";
  });

  const context = $derived(contextMeter(feed.usage));

  $effect(() => {
    void pane.prompt;
    if (!prompt) return;
    prompt.style.height = "auto";
    prompt.style.height = `${prompt.scrollHeight}px`;
  });

  function attach(given: File[]) {
    for (const file of given) pane.attach(file, encode);
  }

  function clearVoiceTimer() {
    if (voiceTick) {
      clearInterval(voiceTick);
      voiceTick = null;
    }
  }

  $effect(() => {
    if (!pane.prompt.trim()) pane.promptMedium = "text";
  });

  function applyVoicePrompt(text: string, focusCursor = false) {
    const base = voiceBaseBefore + voiceBaseAfter;
    const inserted = insertTranscript(base, text, voiceBaseBefore.length, voiceBaseBefore.length);
    pane.prompt = inserted.value;
    if (text.trim()) pane.promptMedium = "voice";
    if (focusCursor) {
      requestAnimationFrame(() => {
        if (!prompt) return;
        prompt.focus();
        prompt.setSelectionRange(inserted.cursor, inserted.cursor);
      });
    }
  }

  function cancelVoice(restorePrompt = true) {
    voiceGen += 1;
    clearVoiceTimer();
    const active = recorder;
    recorder = null;
    if (active) active.cancel();
    const activeOpen = streamOpenAbort;
    streamOpenAbort = null;
    if (activeOpen) activeOpen.abort();
    const activeStreamRec = streamRecorder;
    streamRecorder = null;
    if (activeStreamRec) activeStreamRec.cancel();
    const activeStream = transcribeStream;
    transcribeStream = null;
    if (activeStream) activeStream.close();
    if (restorePrompt && voiceState === "recording") {
      pane.prompt = voiceBaseBefore + voiceBaseAfter;
      pane.promptMedium = voiceBaseMedium;
    }
    committedTranscript = "";
    interimTranscript = "";
    interimInFlight = false;
    voiceState = "idle";
    voiceSeconds = 0;
  }

  async function stopAndTranscribe(focusCursor = true): Promise<boolean> {
    clearVoiceTimer();
    const gen = voiceGen;
    const activeOpen = streamOpenAbort;
    streamOpenAbort = null;
    const activeStreamRec = streamRecorder;
    const activeStream = transcribeStream;
    streamRecorder = null;
    transcribeStream = null;
    if (activeStreamRec || activeStream || activeOpen) {
      activeStreamRec?.stop();
      if (!activeStream) {
        voiceGen += 1;
        activeOpen?.abort();
        voiceState = "idle";
        voiceSeconds = 0;
        committedTranscript = "";
        interimTranscript = "";
        return true;
      }
      voiceState = "transcribing";
      try {
        await activeStream.finish(5000);
        if (gen !== voiceGen) return false;
        const finalText = joinTranscript(committedTranscript, interimTranscript);
        if (finalText) applyVoicePrompt(finalText, focusCursor);
        return true;
      } catch (err) {
        if (gen !== voiceGen) return false;
        const message = err instanceof Error ? err.message : String(err);
        showToast("err", `Voice failed: ${message}`);
        return false;
      } finally {
        if (gen === voiceGen) {
          voiceState = "idle";
          voiceSeconds = 0;
          committedTranscript = "";
          interimTranscript = "";
        }
      }
    }

    const active = recorder;
    recorder = null;
    if (!active) {
      voiceState = "idle";
      return true;
    }
    voiceState = "transcribing";
    try {
      const audio = await active.stop();
      if (gen !== voiceGen) return false;
      if (audio) {
        const { text } = await pane.transcribe({ ...audio, interim: false });
        if (gen !== voiceGen) return false;
        applyVoicePrompt(text, focusCursor);
      }
      return true;
    } catch (err) {
      if (gen !== voiceGen) return false;
      const message = err instanceof Error ? err.message : String(err);
      showToast("err", `Voice failed: ${message}`);
      return false;
    } finally {
      if (gen === voiceGen) {
        voiceState = "idle";
        voiceSeconds = 0;
        interimInFlight = false;
      }
    }
  }

  async function startBatchVoice(gen: number) {
    const active = await startRecording({
      onLimit: () => void stopAndTranscribe(),
      onInterim: (audio) => {
        if (gen !== voiceGen || voiceState !== "recording" || interimInFlight) return;
        interimInFlight = true;
        const seq = ++interimSeq;
        void pane.transcribe({ ...audio, interim: true }).then(
          ({ text }) => {
            if (gen !== voiceGen || voiceState !== "recording" || seq < latestAppliedSeq) return;
            if (text.trim()) {
              latestAppliedSeq = seq;
              applyVoicePrompt(text, false);
            }
          },
          () => {
            // Ignore transient interim errors; final transcription will surface any persistent failure.
          },
        ).finally(() => {
          if (gen === voiceGen) interimInFlight = false;
        });
      },
    });
    if (gen !== voiceGen) {
      active.cancel();
      return;
    }
    recorder = active;
    voiceState = "recording";
    voiceTick = setInterval(() => {
      voiceSeconds += 1;
    }, 1000);
  }

  async function toggleVoice() {
    if (voiceState === "transcribing") return;
    if (voiceState === "recording") {
      await stopAndTranscribe();
      return;
    }
    if (!canVoice) return;
    const startPos = prompt?.selectionStart ?? pane.prompt.length;
    const endPos = prompt?.selectionEnd ?? pane.prompt.length;
    const gen = ++voiceGen;
    voiceBaseBefore = pane.prompt.slice(0, startPos);
    voiceBaseAfter = pane.prompt.slice(endPos);
    voiceBaseMedium = pane.promptMedium;
    committedTranscript = "";
    interimTranscript = "";
    interimSeq = 0;
    latestAppliedSeq = 0;
    interimInFlight = false;
    try {
      voiceSeconds = 0;
      if (canStreamVoice && streamingVoiceSupported()) {
        const pendingChunks: Int16Array[] = [];
        let readyStream: TranscribeStream | null = null;
        const rec = await startStreamingRecording({
          onLimit: () => void stopAndTranscribe(),
          onChunk: (pcm16) => {
            if (gen !== voiceGen) return;
            if (readyStream) {
              readyStream.sendAudio(pcm16);
            } else if (pendingChunks.length < 64) {
              pendingChunks.push(pcm16);
            }
          },
        });
        if (gen !== voiceGen) {
          rec.cancel();
          return;
        }
        streamRecorder = rec;
        voiceState = "recording";
        voiceTick = setInterval(() => {
          voiceSeconds += 1;
        }, 1000);

        const openAbort = new AbortController();
        streamOpenAbort = openAbort;
        try {
          const stream = await openTranscribeStream({
            session: connection.root,
            token,
            signal: openAbort.signal,
            onInterim: (text) => {
              if (gen !== voiceGen || (voiceState !== "recording" && voiceState !== "transcribing")) return;
              interimTranscript = text;
              applyVoicePrompt(joinTranscript(committedTranscript, interimTranscript), false);
            },
            onFinal: (text) => {
              if (gen !== voiceGen || (voiceState !== "recording" && voiceState !== "transcribing")) return;
              committedTranscript = joinTranscript(committedTranscript, text);
              interimTranscript = "";
              applyVoicePrompt(committedTranscript, false);
            },
            onError: (_code, message) => {
              if (gen !== voiceGen) return;
              voiceGen += 1;
              clearVoiceTimer();
              const activeRec = streamRecorder;
              streamRecorder = null;
              activeRec?.stop();
              transcribeStream = null;
              streamOpenAbort = null;
              voiceState = "idle";
              voiceSeconds = 0;
              committedTranscript = "";
              interimTranscript = "";
              showToast("err", `Voice failed: ${message}`);
            },
          });
          if (streamOpenAbort === openAbort) streamOpenAbort = null;
          if (gen !== voiceGen) {
            stream.close();
            return;
          }
          readyStream = stream;
          transcribeStream = stream;
          for (const chunk of pendingChunks) stream.sendAudio(chunk);
          pendingChunks.length = 0;
          return;
        } catch (err) {
          if (streamOpenAbort === openAbort) streamOpenAbort = null;
          if (gen !== voiceGen) return;
          clearVoiceTimer();
          rec.cancel();
          streamRecorder = null;
          transcribeStream = null;
          voiceState = "idle";
          voiceSeconds = 0;
          if (
            err instanceof TranscribeStreamError
            && (err.code === "unsupported" || err.code === "no_model")
          ) {
            await startBatchVoice(gen);
            return;
          }
          throw err;
        }
      }
      await startBatchVoice(gen);
    } catch (err) {
      if (gen !== voiceGen) return;
      clearVoiceTimer();
      recorder = null;
      streamRecorder = null;
      transcribeStream = null;
      streamOpenAbort = null;
      voiceState = "idle";
      voiceSeconds = 0;
      const message = err instanceof Error ? err.message : String(err);
      const prefix = err instanceof TranscribeStreamError ? "Voice failed" : "Microphone unavailable";
      showToast("err", `${prefix}: ${message}`);
    }
  }

  $effect(() => {
    const current = pane;
    current.toggleVoice = canVoice ? () => void toggleVoice() : null;
    return () => {
      if (current.toggleVoice) current.toggleVoice = null;
      cancelVoice(false);
    };
  });

  async function submitPrompt(interrupt: boolean) {
    if (voiceState === "transcribing") return;
    if (voiceState === "recording") {
      const ok = await stopAndTranscribe(false);
      if (!ok) return;
    }
    await pane.submit(interrupt);
  }

  function keydown(event: KeyboardEvent) {
    if (event.key === "Escape" && voiceState === "recording") {
      event.preventDefault();
      cancelVoice();
      return;
    }
    if (event.key !== "Enter" || event.shiftKey || event.isComposing) return;
    if (touch.matches && !event.altKey) return;
    event.preventDefault();
    void submitPrompt(event.altKey);
  }

  function paste(event: ClipboardEvent) {
    const given = imageFiles(event.clipboardData);
    if (given.length === 0) return;
    event.preventDefault();
    attach(given);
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
    prompt?.focus();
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
  onpaste={pasteAnywhere}
  ondragover={(event) => hasFiles(event) && event.preventDefault()}
  ondrop={(event) => workspace.focused === pane && !composer?.contains(event.target as Node) && drop(event)}
/>

{#if pane.attachments.length > 0}
  <div class="attachments">
    {#each pane.attachments as item (item.id)}
      <div class="attachment" class:encoding={item.encoding} class:failed={item.error}>
        {#if item.previewUrl}<img src={item.previewUrl} alt={item.name} />{/if}
        <span class="label">{item.error || (item.encoding ? `Reading ${item.name}…` : item.name)}</span>
        <button class="remove" type="button" title="Remove image" aria-label={`Remove ${item.name}`} onclick={() => pane.removeAttachment(item.id)}>×</button>
      </div>
    {/each}
  </div>
{/if}
<div class="box" class:voice-active={voiceState !== "idle"}>
<div
  class="composer"
  class:drop={dropping}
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
  <textarea rows="1" {placeholder} bind:this={prompt} bind:value={pane.prompt} onkeydown={keydown} onpaste={paste}></textarea>
  {#if voiceState !== "idle"}
    <div class="voice-controls" class:recording={voiceState === "recording"}>
      {#if voiceState === "recording"}
        <button
          class="icon-button voice-cancel"
          type="button"
          title="Cancel recording (Esc)"
          aria-label="Cancel recording"
          onclick={() => cancelVoice(true)}
        >
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M18 6 6 18M6 6l12 12" /></svg>
        </button>
      {/if}
      <button
        class="icon-button voice"
        class:recording={voiceState === "recording"}
        class:transcribing={voiceState === "transcribing"}
        type="button"
        disabled={voiceState === "transcribing"}
        title={voiceState === "recording" ? "Stop and transcribe" : "Transcribing…"}
        aria-label={voiceState === "recording" ? "Stop and transcribe" : "Transcribing"}
        onclick={() => void toggleVoice()}
      >
        {#if voiceState === "recording"}
          <span class="rec-dot" aria-hidden="true"></span>
          <span class="rec-time">{formatDuration(voiceSeconds)}</span>
        {:else}
          <svg class="spin" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M21 12a9 9 0 1 1-6.22-8.56" /></svg>
        {/if}
      </button>
    </div>
  {:else if canVoice}
    <button class="icon-button voice" type="button" title="Dictate" aria-label="Dictate" onclick={() => void toggleVoice()}>
      <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="3" width="6" height="12" rx="3" /><path d="M5 10a7 7 0 0 0 14 0M12 19v3M8 22h8" /></svg>
    </button>
  {/if}
  <button
    class="icon-button send"
    type="button"
    disabled={!stop && (voiceState === "transcribing" || (promptEmpty && voiceState !== "recording"))}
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
  {#if cwd}
    <span class="cwd" bind:this={cwdEl} title={cwd}>{displayCwd}</span>
  {/if}
  <div class="meta-right">
    {#if connection.known(pane.agent)}
      <Picker
        title="Model"
        label={feed.selection.model.split("/").pop() ?? ""}
        values={connection.chatModels.map((choice) => choice.name)}
        value={feed.selection.model}
        choose={(model) => request("agent_update", { agent: pane.agent, model })}
      />
      {#if choices.length > 0}
        <Picker
          secondary
          title="Thinking level"
          label={feed.selection.level ?? ""}
          values={choices}
          value={feed.selection.level ?? ""}
          choose={(level) => request("agent_update", { agent: pane.agent, level: level as Level })}
        />
      {/if}
    {:else if feed.selection.model}
      <span class="cost">{feed.selection.model.split("/").pop() ?? ""}</span>
    {/if}
    {#if app.options.cost && cost}
      <span class="cost">{cost}</span>
    {/if}
    {#if context}
      <span
        class="context"
        class:warning={context.level === "warning"}
        class:error={context.level === "error"}
        role="meter"
        aria-label="Context usage"
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={context.percent}
        title={context.title}
      >
        {#if small.current}
          <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="3" aria-hidden="true">
            <circle class="track" cx="10" cy="10" r="7.5" />
            <circle cx="10" cy="10" r="7.5" pathLength="100" stroke-dasharray={`${context.fill} 100`} transform="rotate(-90 10 10)" />
          </svg>
        {:else}
          <span class="context-fill" style:width={`${context.fill}%`}></span>
        {/if}
      </span>
    {/if}
  </div>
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
  .composer {
    display: flex; align-items: flex-end; gap: 8px; border: 1px solid var(--line); border-radius: 14px;
    padding: 8px 8px 8px 10px; background: var(--bg);
  }
  .composer:focus-within { border-color: var(--faint); }
  .composer.drop { border-color: var(--accent); background: var(--soft); }
  :global([data-theme="warm"]) .composer { border-radius: 10px; box-shadow: 0 2px 10px rgb(0 0 0 / 5%); }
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
  .voice.transcribing { color: var(--accent); opacity: .85; cursor: progress; }
  .rec-dot {
    width: 8px; height: 8px; border-radius: 50%; background: var(--error);
    animation: voice-pulse 1.1s ease-in-out infinite;
  }
  .spin { animation: voice-spin .9s linear infinite; }
  @keyframes voice-pulse { 0%, 100% { opacity: 1; } 50% { opacity: .35; } }
  @keyframes voice-spin { to { transform: rotate(360deg); } }
  textarea {
    flex: 1; border: 0; outline: 0; resize: none; background: transparent; padding: 4px 0;
    min-height: 1.6em; max-height: 40vh; line-height: 1.5;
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
  .cwd {
    flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  }
  .meta-right {
    display: flex; align-items: center; gap: 10px; flex-shrink: 0; margin-left: auto;
  }
  .cost { font-variant-numeric: tabular-nums; }
  .context {
    display: inline-flex; align-items: center; width: 32px; height: 6px;
    border-radius: 999px; background: var(--line); overflow: hidden; flex-shrink: 0;
    transform: translateY(0.5px);
  }
  .context-fill {
    display: block; height: 100%; background: var(--accent); transition: width 150ms ease;
  }
  .context.warning .context-fill { background: var(--warning); }
  .context.error .context-fill { background: var(--error); }
  .meta :global(svg) { width: 12px; height: 12px; }
  @media (max-width: 760px) {
    .box {
      display: grid; grid-template-columns: auto auto minmax(0, 1fr) auto auto; align-items: center;
      padding: 8px; border: 1px solid var(--line); border-radius: 22px;
    }
    .box:focus-within { border-color: var(--faint); }
    .composer, .meta { display: contents; }
    textarea { grid-column: 1 / -1; padding: 4px 8px 8px; }
    .attach, .commands, .meta-right, .voice, .voice-controls, .send { grid-row: 2; }
    .attach, .commands, .send, .voice, .voice-cancel { display: flex; align-items: center; justify-content: center; width: 44px; height: 44px; }
    .voice.recording { width: auto; height: 40px; padding: 0 12px; }
    .voice.transcribing { border-radius: 50%; background: var(--soft); }
    .commands svg { width: 20px; height: 20px; }
    .attach { grid-column: 1; }
    .commands { grid-column: 2; }
    .meta-right { grid-column: 3; margin: 0; padding: 0 4px; min-width: 0; font-size: var(--smaller); color: var(--muted); }
    .voice, .voice-controls { grid-column: 4; }
    .send { grid-column: 5; border-radius: 50%; background: var(--fg); color: var(--bg); }
    .cwd, .voice-active .meta-right { display: none; }
    .context { width: 18px; height: 18px; border-radius: 0; background: none; overflow: visible; color: var(--accent); transform: none; }
    .context .track { stroke: var(--line); }
    .context svg { width: 18px; height: 18px; }
    .context.warning { color: var(--warning); }
    .context.error { color: var(--error); }
  }
  @media (max-width: 360px) {
    .cost { display: none; }
  }
</style>

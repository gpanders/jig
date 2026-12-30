import type { Connection } from "./connection.svelte.ts";
import type { Feed } from "./feed.svelte.ts";
import {
  applyTextEdit,
  isValidByteRange,
  markerToAttachment,
  normalizePaste,
  pasteMarkerLabel,
  rebaseMarker,
  utf16ToUtf8,
  utf8ByteLength,
  type EditorMarker,
} from "./footer/paste.ts";
import { rootId } from "./ids.ts";
import type { Audio, Image, PromptAttachment } from "$protocol";
import type { SearchHit } from "./search.svelte.ts";
import { showToast } from "./toast.svelte.ts";

export interface Attachment {
  id: number;
  name: string;
  previewUrl: string;
  image: Image | null;
  error: string;
  encoding: boolean;
  done: Promise<void>;
}

/** A voice recording that goes with a prompt. */
export interface Recording {
  audio: Audio;
  /** URL that plays the recording. */
  url: string;
  seconds: number;
  /** The loudness of equal parts of the recording, from 0 to 1. */
  levels: number[];
  /** Why the recording returned to the prompt box. Empty for a new recording. */
  problem: string;
}

/** A prompt that the core has not accepted yet. */
export interface SentPrompt {
  id: number;
  connection: Connection;
  agent: string;
  text: string;
  markers: EditorMarker[];
  attachments: Attachment[];
  recording: Recording | null;
  failed: boolean;
}

const MAX_PROMPT_IMAGES = 8;

let nextPane = 1;
let nextAttachment = 1;
let nextPrompt = 1;

function revokePreview(url: string) {
  if (url.startsWith("blob:")) URL.revokeObjectURL(url);
}

function revokePreviews({ attachments, recording }: Pick<SentPrompt, "attachments" | "recording">) {
  for (const item of attachments) revokePreview(item.previewUrl);
  if (recording) revokePreview(recording.url);
}

/** A view of one agent or one session surface, with its own scroll and (for agents) prompt box. */
export class Pane {
  readonly id = nextPane++;
  /** The connection to the session of the pane's agent or surface. */
  connection = $state.raw<Connection>(null!);
  agent = $state("");
  /** When non-null, this pane displays the named persistent session surface instead of an agent transcript. */
  surface = $state<string | null>(null);
  feed = $state.raw<Feed>(null!);
  prompt = $state("");
  markers = $state<EditorMarker[]>([]);
  attachments = $state<Attachment[]>([]);
  recording = $state<Recording | null>(null);
  #nextMarkerId = 1;
  /** Whether the prompt box records a new recording. */
  capturing = false;
  /** Whether the view follows the end of the transcript. */
  pinned = $state(true);
  /** Whether the model sent output since the user scrolled up. */
  unseen = $state(false);
  /** The pane's element, which holds its transcript or surface body. */
  element: HTMLElement | null = null;
  /** Bound by the mounted composer so the command palette can start and stop a voice recording. */
  toggleVoice: (() => void) | null = null;
  /** Bound by the mounted transcript to scroll to the user prompt above or below the top of the view. */
  jumpToPrompt: ((direction: "previous" | "next") => void) | null = null;
  /** The search match to show once its entry loads. */
  target = $state.raw<SearchHit | null>(null);
  #submitting = false;
  #awaited = 0;
  #sent = $state<SentPrompt[]>([]);

  constructor(connection: Connection, agent: string, surface: string | null = null) {
    this.connection = connection;
    this.agent = rootId(agent);
    this.surface = surface;
    if (surface == null) this.feed = connection.retain(this.agent);
  }

  /** The prompts to the current agent whose recordings are not transcribed yet. */
  get transcribing(): SentPrompt[] {
    return this.#sent.filter((prompt) => prompt.recording && this.#shows(prompt));
  }

  /** Whether a sent recording's transcript has not been shown yet. */
  get awaitsTranscript(): boolean {
    return this.#awaited > 0;
  }

  /** Records that a sent recording's transcript was shown. */
  transcriptShown() {
    this.#awaited = Math.max(0, this.#awaited - 1);
  }

  #shows(prompt: SentPrompt) {
    return this.surface == null && prompt.agent === this.agent && prompt.connection === this.connection;
  }

  /** Keeps the scroll position while content that the user expands grows. */
  expand() {
    this.pinned = false;
  }

  /** Shows the agent `agent`, of the session that `connection` connects to, in place of the current view. */
  show(agent: string, connection = this.connection) {
    const key = rootId(agent);
    if (this.surface == null && key === this.agent && connection === this.connection) return;
    if (this.surface == null) this.connection.release(this.agent);
    this.surface = null;
    this.target = null;
    this.connection = connection;
    this.agent = key;
    this.#awaited = 0;
    this.feed = connection.retain(key);
    this.pinned = true;
    this.unseen = false;
    this.restoreFailed();
  }

  /** Shows the persistent surface `surfaceId` of `connection` in this pane. */
  showSurface(surfaceId: string, connection = this.connection) {
    if (this.surface === surfaceId && connection === this.connection) return;
    if (this.surface == null) {
      this.connection.release(this.agent);
      this.feed = null!;
    }
    this.target = null;
    this.connection = connection;
    this.agent = rootId(connection.root || this.agent);
    this.surface = surfaceId;
  }

  close() {
    if (this.surface == null) this.connection.release(this.agent);
    for (const prompt of [this, ...this.#sent]) revokePreviews(prompt);
  }

  /** Adds an image, which `encode` prepares while the user writes. */
  attach(file: File, encode: (file: File) => Promise<Image>) {
    this.attachments.push({
      id: nextAttachment++,
      name: file.name || "image.png",
      previewUrl: URL.createObjectURL(file),
      image: null,
      error: "",
      encoding: true,
      done: Promise.resolve(),
    });
    const shown = this.attachments[this.attachments.length - 1];
    shown.done = encode(file).then(
      (image) => void (shown.image = image),
      (error: Error) => void (shown.error = error.message || "image failed"),
    ).finally(() => (shown.encoding = false));
  }

  removeAttachment(id: number) {
    const index = this.attachments.findIndex((item) => item.id === id);
    if (index < 0) return;
    revokePreview(this.attachments[index].previewUrl);
    this.attachments.splice(index, 1);
  }

  removeRecording() {
    if (this.recording) revokePreview(this.recording.url);
    this.recording = null;
    this.restoreFailed();
  }

  /** Replaces the prompt text and updates range-tracked markers atomically. */
  setPrompt(next: string) {
    if (next === this.prompt) return;
    this.markers = applyTextEdit(this.prompt, next, this.markers);
    this.prompt = next;
  }

  /** Inserts pasted text at `[startUtf16, endUtf16)`, collapsing large pastes into one atomic marker. */
  insertPaste(raw: string, startUtf16: number, endUtf16: number): { text: string; cursor: number } {
    const normalized = normalizePaste(raw);
    const label = pasteMarkerLabel(this.#nextMarkerId, normalized);
    const inserted = label ?? normalized;
    const before = this.prompt.slice(0, startUtf16);
    const after = this.prompt.slice(endUtf16);
    const next = before + inserted + after;
    const updated = applyTextEdit(this.prompt, next, this.markers);
    if (label) {
      const start = utf16ToUtf8(next, startUtf16);
      const end = start + utf8ByteLength(label);
      updated.push({ id: this.#nextMarkerId++, range: { start, end }, kind: "paste", content: normalized });
      updated.sort((a, b) => a.range.start - b.range.start);
    }
    this.prompt = next;
    this.markers = updated;
    return { text: next, cursor: startUtf16 + inserted.length };
  }

  /**
   * Returns failed prompts of the current agent to the prompt box. A prompt
   * with a recording waits while the prompt box has or records another one.
   */
  restoreFailed() {
    for (const prompt of this.#sent.filter((item) => item.failed && this.#shows(item)).reverse()) {
      if (prompt.recording) {
        if (this.recording || this.capturing) continue;
        this.recording = prompt.recording;
      }
      this.restore(prompt.text, prompt.markers.map(markerToAttachment));
      this.attachments = [...prompt.attachments, ...this.attachments];
      this.#forget(prompt.id);
    }
  }

  #forget(id: number) {
    this.#sent = this.#sent.filter((prompt) => prompt.id !== id);
  }

  /** Restores returned prompt text and attachments into the composer using exact byte ranges. */
  restore(text: string, returned: PromptAttachment[] = []) {
    const hadPrompt = this.prompt.length > 0;
    const hasText = text.length > 0;
    const shift = hasText ? utf8ByteLength(text) + (hadPrompt ? 2 : 0) : 0;
    const rebased = shift > 0 ? this.markers.map((m) => rebaseMarker(m, shift)) : [...this.markers];
    if (hasText) this.prompt = text + (hadPrompt ? `\n\n${this.prompt}` : "");

    const installed: EditorMarker[] = [...rebased];
    const directImages: Image[] = [];
    for (const item of returned) {
      if (item.range && hasText && isValidByteRange(text, item.range)) {
        const overlaps = installed.some(
          (m) => m.range.start < item.range!.end && item.range!.start < m.range.end,
        );
        if (!overlaps) {
          if ("paste" in item.kind) {
            installed.push({
              id: this.#nextMarkerId++,
              range: { ...item.range },
              kind: "paste",
              content: item.kind.paste,
            });
            continue;
          }
          if ("image" in item.kind) {
            installed.push({
              id: this.#nextMarkerId++,
              range: { ...item.range },
              kind: "image",
              image: item.kind.image,
            });
            continue;
          }
        }
      }
      if ("image" in item.kind) directImages.push(item.kind.image);
    }
    installed.sort((a, b) => a.range.start - b.range.start);
    this.markers = installed;
    if (directImages.length === 0) return;
    const restored: Attachment[] = directImages.map((image, i) => ({
      id: nextAttachment++,
      name: `image-${i + 1}.${image.media_type.split("/")[1] || "png"}`,
      previewUrl: `data:${image.media_type};base64,${image.data}`,
      image,
      error: "",
      encoding: false,
      done: Promise.resolve(),
    }));
    this.attachments = [...restored, ...this.attachments];
  }

  /** Sends the prompt, the images, and the recording to the agent, interrupting its turn when `interrupt` holds. */
  async submit(interrupt: boolean) {
    if (this.#submitting) return;
    this.#submitting = true;
    const agent = this.agent;
    const connection = this.connection;
    try {
      await Promise.all(this.attachments.map((item) => item.done));
      if (this.agent !== agent || this.connection !== connection) return;
      const failed = this.attachments.find((item) => item.error);
      if (failed) {
        showToast("err", `Image failed: ${failed.error}`);
        return;
      }
      const request = connection.request;
      const rawText = this.prompt;
      const images = this.attachments.flatMap((item) => (item.image ? [item.image] : []));
      const markerImages = this.markers.filter((m) => m.kind === "image").length;
      if (images.length + markerImages > MAX_PROMPT_IMAGES) {
        showToast("err", `Too many images on one prompt (max ${MAX_PROMPT_IMAGES})`);
        return;
      }
      if (!rawText.trim() && images.length === 0 && this.markers.length === 0 && !this.recording) {
        if (interrupt && this.feed.queued.length > 0) request("action_run", { agent, name: "send_now" });
        return;
      }
      const text = rawText.trim() ? rawText : "";
      const markers = [...this.markers];
      const recording = this.recording;
      const id = nextPrompt++;
      this.#sent.push({ id, connection, agent, text: rawText, markers, attachments: this.attachments, recording, failed: false });
      this.prompt = "";
      this.markers = [];
      this.attachments = [];
      this.recording = null;
      if (recording) this.#awaited += 1;
      const submitted: PromptAttachment[] = [
        ...markers.map(markerToAttachment),
        ...images.map((image) => ({ range: null, kind: { image } })),
      ];
      request(
        "prompt_send",
        {
          agent,
          text,
          ...(submitted.length > 0 && { attachments: submitted }),
          ...(recording && { audio: $state.snapshot(recording.audio) }),
          ...(interrupt && { interrupt }),
        },
        (_result, error) => {
          const prompt = this.#sent.find((item) => item.id === id);
          if (!prompt) return;
          if (!error) {
            this.#forget(id);
            revokePreviews(prompt);
            return;
          }
          prompt.failed = true;
          if (prompt.recording) {
            this.transcriptShown();
            prompt.recording.problem = error.code === "detached" ? "May have been sent" : "Not transcribed";
          }
          this.restoreFailed();
        },
      );
      this.restoreFailed();
    } finally {
      this.#submitting = false;
    }
  }

  /** Runs one of the agent's actions with optional JSON arguments. */
  run(name: string, args?: Record<string, unknown>) {
    const hasArgs = args !== undefined && Object.keys(args).length > 0;
    this.connection.request("action_run", { agent: this.agent, name, ...(hasArgs && { args }) });
  }

  /** Fetches dynamic parameter choices for an extension action. */
  actionOptions(name: string, param: string, args: Record<string, unknown>) {
    const hasArgs = Object.keys(args).length > 0;
    return new Promise<import("$protocol").OptionsResult>((resolve, reject) => {
      this.connection.request(
        "action_options",
        { agent: this.agent, name, param, ...(hasArgs && { args }) },
        (result, error) => {
          if (error) {
            reject(new Error(error.message || error.code || "failed to load options"));
            return true;
          }
          resolve(result ?? { options: [], selected: [], value: "", placeholder: "" });
          return true;
        },
      );
    });
  }

  /** Runs an action of the agent's running call `callId`. */
  runOnCall(name: string, callId: string) {
    this.connection.request("action_run", { agent: this.agent, name, call_id: callId });
  }

  /** Runs a declarative part action with optional JSON arguments. Returns whether it succeeded. */
  runPartAction(name: string, args?: unknown, agent = this.agent || this.connection.root): Promise<boolean> {
    return new Promise((resolve) => {
      this.connection.request(
        "action_run",
        { agent, name, ...(args !== undefined && { args }) },
        (_result, error) => {
          if (error) {
            showToast("err", error.message || error.code || "action failed");
            resolve(false);
            return true;
          }
          resolve(true);
        },
      );
    });
  }
}

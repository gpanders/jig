import type { Connection } from "./connection.svelte.ts";
import type { Feed } from "./feed.svelte.ts";
import { rootId } from "./ids.ts";
import type { CoreActionArgs, CoreActionResult, Image, PromptMedium } from "$protocol";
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

const MAX_PROMPT_IMAGES = 8;

let nextPane = 1;
let nextAttachment = 1;

function revokePreview(url: string) {
  if (url.startsWith("blob:")) URL.revokeObjectURL(url);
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
  promptMedium = $state<PromptMedium>("text");
  attachments = $state<Attachment[]>([]);
  /** Whether the view follows the end of the transcript. */
  pinned = $state(true);
  /** Whether the model sent output since the user scrolled up. */
  unseen = $state(false);
  /** The pane's element, which holds its transcript or surface body. */
  element: HTMLElement | null = null;
  /** Bound by the mounted composer so the command palette can toggle voice dictation. */
  toggleVoice: (() => void) | null = null;
  #submitting = false;

  constructor(connection: Connection, agent: string, surface: string | null = null) {
    this.connection = connection;
    this.agent = rootId(agent);
    this.surface = surface;
    if (surface == null) this.feed = connection.retain(this.agent);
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
    this.connection = connection;
    this.agent = key;
    this.feed = connection.retain(key);
    this.pinned = true;
    this.unseen = false;
  }

  /** Shows the persistent surface `surfaceId` of `connection` in this pane. */
  showSurface(surfaceId: string, connection = this.connection) {
    if (this.surface === surfaceId && connection === this.connection) return;
    if (this.surface == null) {
      this.connection.release(this.agent);
      this.feed = null!;
    }
    this.connection = connection;
    this.agent = rootId(connection.root || this.agent);
    this.surface = surfaceId;
  }

  close() {
    if (this.surface == null) this.connection.release(this.agent);
    for (const item of this.attachments) revokePreview(item.previewUrl);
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

  /** Restores returned prompt text and images into the composer. */
  restore(text: string, images: Image[] = []) {
    if (text) this.prompt = text + (this.prompt ? `\n\n${this.prompt}` : "");
    if (images.length === 0) return;
    const restored: Attachment[] = images.map((image, i) => ({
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

  /** Sends the prompt and the images to the agent, interrupting its run when `interrupt` holds. */
  async submit(interrupt: boolean, medium: PromptMedium = this.promptMedium) {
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
      if (images.length > MAX_PROMPT_IMAGES) {
        showToast("err", `Too many images on one prompt (max ${MAX_PROMPT_IMAGES})`);
        return;
      }
      if (!rawText.trim() && images.length === 0) {
        if (interrupt && this.feed.queued.length > 0) request("action_run", { agent, name: "send_now" });
        return;
      }
      const text = rawText.trim() ? rawText : "";
      const sentAttachments = this.attachments;
      this.prompt = "";
      this.promptMedium = "text";
      this.attachments = [];
      request(
        "prompt_send",
        {
          agent,
          text,
          ...(images.length > 0 && { images }),
          ...(medium !== "text" && { medium }),
          ...(interrupt && { interrupt }),
        },
        (_result, error) => {
          if (error) {
            if (this.agent === agent && this.connection === connection) {
              if (rawText) this.prompt = rawText + (this.prompt ? `\n\n${this.prompt}` : "");
              if (medium === "voice") this.promptMedium = "voice";
              this.attachments = [...sentAttachments, ...this.attachments];
            } else {
              for (const item of sentAttachments) revokePreview(item.previewUrl);
            }
            return;
          }
          for (const item of sentAttachments) revokePreview(item.previewUrl);
        },
      );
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

  /** Runs the `transcribe` core or extension action with base64 audio and returns the transcript result. */
  transcribe(args: CoreActionArgs["transcribe"]): Promise<CoreActionResult["transcribe"]> {
    const agent = this.agent;
    return new Promise((resolve, reject) => {
      this.connection.request(
        "action_run",
        { agent, name: "transcribe", args },
        (result, error) => {
          if (error) {
            reject(new Error(error.message || error.code || "transcription failed"));
            return true;
          }
          const obj = typeof result === "object" && result !== null ? (result as Record<string, unknown>) : null;
          const text = obj?.text;
          if (typeof text !== "string") {
            reject(new Error("transcription returned no text"));
            return true;
          }
          const model = typeof obj?.model === "string" ? obj.model : "";
          resolve({ text, model });
          return true;
        },
      );
    });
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

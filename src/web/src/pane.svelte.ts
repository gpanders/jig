import type { Connection } from "./connection.svelte.ts";
import type { Feed } from "./feed.svelte.ts";
import { rootId } from "./ids.ts";
import type { Image } from "./protocol.ts";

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

/** A view of one agent, with its own scroll, prompt box and attachments. */
export class Pane {
  readonly id = nextPane++;
  /** The connection to the session of the pane's agent. */
  connection = $state.raw<Connection>(null!);
  agent = $state("");
  feed = $state.raw<Feed>(null!);
  prompt = $state("");
  attachments = $state<Attachment[]>([]);
  /** Whether the view follows the end of the transcript. */
  pinned = $state(true);
  /** Whether output arrived below the view since the user scrolled up. */
  unseen = $state(false);
  /** The pane's element, which holds its transcript. */
  element: HTMLElement | null = null;
  #submitting = false;

  constructor(connection: Connection, agent: string) {
    this.connection = connection;
    this.agent = rootId(agent);
    this.feed = connection.retain(this.agent);
  }

  /** Shows the agent `agent`, of the session that `connection` connects to, in place of the one shown. */
  show(agent: string, connection = this.connection) {
    const key = rootId(agent);
    if (key === this.agent && connection === this.connection) return;
    this.connection.release(this.agent);
    this.connection = connection;
    this.agent = key;
    this.feed = connection.retain(key);
    this.pinned = true;
    this.unseen = false;
  }

  close() {
    this.connection.release(this.agent);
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
        this.feed.transcript.note("err", `image failed: ${failed.error}`);
        return;
      }
      const request = connection.request;
      const rawText = this.prompt;
      const images = this.attachments.flatMap((item) => (item.image ? [item.image] : []));
      if (images.length > MAX_PROMPT_IMAGES) {
        this.feed.transcript.note("err", `too many images on one prompt (max ${MAX_PROMPT_IMAGES})`);
        return;
      }
      if (!rawText.trim() && images.length === 0) {
        if (interrupt && this.feed.queued.length > 0) request("run_action", { agent, name: "send_now" });
        return;
      }
      const text = rawText.trim() ? rawText : "";
      const sentAttachments = this.attachments;
      this.prompt = "";
      this.attachments = [];
      request(
        "send_prompt",
        { agent, text, ...(images.length > 0 && { images }), ...(interrupt && { interrupt }) },
        (_result, error) => {
          if (error) {
            if (this.agent === agent && this.connection === connection) {
              if (rawText) this.prompt = rawText + (this.prompt ? `\n\n${this.prompt}` : "");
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

  /** Runs one of the agent's actions. */
  run(name: string) {
    this.connection.request("run_action", { agent: this.agent, name });
  }

  /** Runs an action of the agent's running call `callId`. */
  runOnCall(name: string, callId: string) {
    this.connection.request("run_action", { agent: this.agent, name, call_id: callId });
  }
}

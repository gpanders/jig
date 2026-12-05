import type { Connection } from "./connection.svelte.ts";
import type { Feed } from "./feed.svelte.ts";
import { rootId } from "./sidebar/store.svelte.ts";

export interface Attachment {
  id: number;
  name: string;
  previewUrl: string;
  path: string;
  error: string;
  uploading: boolean;
  done: Promise<void>;
}

let nextPane = 1;
let nextAttachment = 1;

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
    for (const item of this.attachments) URL.revokeObjectURL(item.previewUrl);
  }

  /** Adds an image, which `upload` sends while the user writes. */
  attach(file: File, upload: (file: File) => Promise<string>) {
    this.attachments.push({
      id: nextAttachment++,
      name: file.name || "image.png",
      previewUrl: URL.createObjectURL(file),
      path: "",
      error: "",
      uploading: true,
      done: Promise.resolve(),
    });
    const shown = this.attachments[this.attachments.length - 1];
    shown.done = upload(file).then(
      (path) => void (shown.path = path),
      (error: Error) => void (shown.error = error.message || "upload failed"),
    ).finally(() => (shown.uploading = false));
  }

  removeAttachment(id: number) {
    const index = this.attachments.findIndex((item) => item.id === id);
    if (index < 0) return;
    URL.revokeObjectURL(this.attachments[index].previewUrl);
    this.attachments.splice(index, 1);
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
        this.feed.transcript.note("err", `image upload failed: ${failed.error}`);
        return;
      }
      const request = connection.request;
      const text = this.prompt;
      const paths = this.attachments.map((item) => item.path).filter(Boolean);
      if (!text.trim() && paths.length === 0) {
        if (interrupt && this.feed.queued.length > 0) request("run_action", { agent, name: "send_now" });
        return;
      }
      const combined = paths.length === 0 ? text : text.trim() ? `${paths.join("\n")}\n\n${text}` : paths.join("\n");
      request("submit", interrupt ? { agent, text: combined, interrupt } : { agent, text: combined });
      this.prompt = "";
      for (const item of this.attachments) URL.revokeObjectURL(item.previewUrl);
      this.attachments = [];
    } finally {
      this.#submitting = false;
    }
  }

  /** Runs one of the agent's actions. */
  run(name: string) {
    this.connection.request("run_action", { agent: this.agent, name });
  }
}

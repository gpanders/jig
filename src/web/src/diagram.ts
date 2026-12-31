import type { Colors, Conversions, Render } from "./conversions.svelte.ts";
import { type Measure, Mermaid } from "./mermaid.ts";
import { artifactFrame, readThemeVars, renderMarkdownBlocks, wrapArtifactDocument } from "./render.ts";

let mermaid: Mermaid | null = null;
let loading: Promise<Mermaid | null> | null = null;

/** Loads the renderer once. Resolves to null when it cannot load. */
function load(): Promise<Mermaid | null> {
  loading ??= WebAssembly.compileStreaming(fetch(new URL("../generated/mermaid.wasm", import.meta.url)))
    .then((module) => (mermaid = new Mermaid(module)))
    .catch((error) => {
      console.error("cannot load the diagram renderer", error);
      loading = null;
      return null;
    });
  return loading;
}

const STYLE = `
  :host { display: block; position: relative; --diagram-bg: var(--section-bg, var(--bg)); }
  .diagram { overflow-x: auto; font: var(--code-size)/1.5 var(--mono); }
  svg { display: block; }
  text { white-space: pre; }
  a tspan { text-decoration: underline; }
  .converted { overflow-x: auto; margin: 6px 0; user-select: none; -webkit-user-select: none; }
  .converted > pre { margin: 0; font: var(--code-size)/1.5 var(--mono); }
  img { display: block; max-width: 100%; }
  iframe { display: block; width: 100%; height: 160px; border: 0; }
  .diagram:not(:empty) ~ slot, .converted:not(:empty) ~ .diagram { display: none; }
  .converted:not(:empty) ~ slot { display: block; position: absolute; top: 0; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); }
`;

const context = typeof document === "undefined" ? null : document.createElement("canvas").getContext("2d");

/** Returns the width of a character in `font`, and a function that measures texts in it. */
function measureIn(font: string): { width: number; measure: Measure } | null {
  if (!context) return null;
  context.font = font;
  const width = context.measureText("0").width;
  const measure = (text: string) => Math.ceil(context.measureText(text).width / width - 0.01);
  return width > 0 ? { width, measure } : null;
}

/** Where a code block's converted form comes from, and how it must look. */
export interface Source {
  conversions: Conversions;
  generation: number;
  agent: string;
  colors: Colors;
  /** Whether the text that holds the block is complete. */
  complete: boolean;
}

export interface Diagram extends HTMLElement {
  /**
   * Shows the block in the form that a converter returns, once the block is
   * complete and visible. A selection of the form copies the source.
   */
  convert(source: Source): void;
}

/**
 * `<jig-diagram>` draws the source that it contains. The page draws Mermaid.
 * With a `lang` attribute, a converter can return another form of the source.
 * The content shows as is until a drawing is ready, or when there is none.
 */
function define() {
  class DiagramElement extends HTMLElement implements Diagram {
    #root = this.attachShadow({ mode: "open" });
    #canvas = document.createElement("div");
    #converted = document.createElement("div");
    #resize = new ResizeObserver(() => this.#draw());
    #drawn = "";
    #source: Source | null = null;
    #visible = false;
    #view: IntersectionObserver | null = null;
    /** The source of the last request. */
    #asked: Source | null = null;
    #cancel = () => {};
    #frame: { window: Window | null; nonce: string; iframe: HTMLIFrameElement } | null = null;

    constructor() {
      super();
      const style = document.createElement("style");
      style.textContent = STYLE;
      this.#canvas.className = "diagram";
      this.#converted.className = "converted";
      this.#root.append(style, this.#converted, this.#canvas, document.createElement("slot"));
    }

    get #mermaid() {
      return (this.getAttribute("lang") ?? "mermaid") === "mermaid";
    }

    connectedCallback() {
      if (this.#mermaid) this.#start();
      if (this.#source) this.#watch();
      window.addEventListener("message", this.#resizeFrame);
    }

    disconnectedCallback() {
      this.#resize.disconnect();
      this.#view?.disconnect();
      this.#view = null;
      this.#visible = false;
      this.#cancel();
      this.#asked = null;
      if (this.#frame) this.#replace(null);
      window.removeEventListener("message", this.#resizeFrame);
    }

    convert(source: Source) {
      this.#source = source;
      if (!this.#view && this.isConnected) this.#watch();
      this.#ask();
    }

    #watch() {
      this.#view = new IntersectionObserver((entries) => {
        this.#visible = entries.at(-1)!.isIntersecting;
        this.#ask();
      });
      this.#view.observe(this);
    }

    #ask() {
      const source = this.#source;
      if (!source || !this.#visible || (this.hasAttribute("partial") && !source.complete)) return;
      const { conversions, generation, agent, colors } = source;
      if (this.#asked?.conversions === conversions && this.#asked.generation === generation && this.#asked.colors === colors) return;
      this.#asked = source;
      this.#cancel();
      const block = { agent, language: this.getAttribute("lang")!, text: this.textContent.replace(/\n+$/, ""), colors };
      this.#cancel = conversions.convert(block, (render) => {
        if (render !== undefined) this.#show(render, source);
      });
    }

    /** Shows `render` in place of the last one, or the content when it cannot be shown. */
    #show(render: Render | null, source: Source) {
      const { mime, data } = render ?? { mime: "", data: "" };
      if (mime.startsWith("image/")) {
        const image = new Image();
        image.alt = "";
        image.onload = () => this.#asked === source && this.#replace(image);
        image.onerror = () => this.#asked === source && this.#replace(null);
        image.src = mime === "image/svg+xml"
          ? `data:image/svg+xml;charset=utf-8,${encodeURIComponent(data)}`
          : `data:${mime};base64,${data}`;
      } else if (mime === "text/html") {
        const nonce = crypto.randomUUID?.() ?? String(Math.random());
        const iframe = document.createElement("iframe");
        iframe.title = "Diagram";
        const frame = artifactFrame(wrapArtifactDocument(data, "html", nonce, readThemeVars()));
        for (const [name, value] of Object.entries(frame)) iframe.setAttribute(name, value);
        this.#replace(iframe);
        this.#frame = { window: iframe.contentWindow, nonce, iframe };
      } else if (mime === "text/vnd.mermaid") {
        const diagram = document.createElement("jig-diagram");
        const source = document.createElement("pre");
        source.textContent = data;
        diagram.append(source);
        this.#replace(diagram);
      } else if (mime === "text/markdown") {
        const body = document.createElement("div");
        body.innerHTML = renderMarkdownBlocks(data).join("");
        this.#replace(body);
      } else if (mime.startsWith("text/")) {
        const text = document.createElement("pre");
        text.textContent = data;
        this.#replace(text);
      } else {
        this.#replace(null);
      }
    }

    #replace(shown: HTMLElement | null) {
      if (this.#frame) URL.revokeObjectURL(this.#frame.iframe.src);
      this.#frame = null;
      this.#converted.replaceChildren(...(shown ? [shown] : []));
    }

    #resizeFrame = ({ source, data }: MessageEvent) => {
      const frame = this.#frame;
      if (!frame || source !== frame.window || data?.type !== "jig-artifact-height" || data.nonce !== frame.nonce) return;
      if (Number.isFinite(data.height) && data.height > 0) frame.iframe.style.height = `${Math.min(Math.ceil(data.height), 600)}px`;
    };

    #start() {
      this.#resize.observe(this);
      if (mermaid) this.#draw();
      else void load().then(() => this.isConnected && this.#draw());
    }

    #draw() {
      if (!mermaid || this.clientWidth === 0) return;
      const { font, lineHeight } = getComputedStyle(this.#canvas);
      const type = measureIn(font);
      if (!type) return;
      const cols = Math.floor(this.clientWidth / type.width);
      const key = `${cols} ${font}`;
      if (key === this.#drawn) return;
      this.#drawn = key;
      const cell = { width: type.width, height: parseFloat(lineHeight) };
      this.#canvas.innerHTML = mermaid.render(this.textContent, cols, cell, type.measure, this.hasAttribute("partial")) ?? "";
    }
  }
  customElements.define("jig-diagram", DiagramElement);
}

if (typeof customElements !== "undefined" && !customElements.get("jig-diagram")) define();

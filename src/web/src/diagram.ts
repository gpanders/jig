import { type Measure, Mermaid } from "./mermaid.ts";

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
  :host { display: block; --diagram-bg: var(--section-bg, var(--bg)); }
  .diagram { overflow-x: auto; font: var(--code-size)/1.5 var(--mono); }
  svg { display: block; }
  text { white-space: pre; }
  .diagram:not(:empty) + slot { display: none; }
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

/**
 * `<jig-diagram>` draws the Mermaid source that it contains. It shows its
 * content as is until the renderer loads, or when the renderer does not
 * support the diagram.
 */
function define() {
  class Diagram extends HTMLElement {
    #root = this.attachShadow({ mode: "open" });
    #canvas = document.createElement("div");
    #resize = new ResizeObserver(() => this.#draw());
    #drawn = "";

    constructor() {
      super();
      const style = document.createElement("style");
      style.textContent = STYLE;
      this.#canvas.className = "diagram";
      this.#root.append(style, this.#canvas, document.createElement("slot"));
    }

    connectedCallback() {
      this.#resize.observe(this);
      if (mermaid) this.#draw();
      else void load().then(() => this.isConnected && this.#draw());
    }

    disconnectedCallback() {
      this.#resize.disconnect();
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
      this.#canvas.innerHTML = mermaid.render(this.textContent, cols, cell, type.measure) ?? "";
    }
  }
  customElements.define("jig-diagram", Diagram);
}

if (typeof customElements !== "undefined" && !customElements.get("jig-diagram")) define();

interface Exports {
  memory: WebAssembly.Memory;
  input(length: number): number;
  render(breaks: boolean): number;
}

export interface Rendered {
  /** The HTML of each top-level block. */
  blocks: string[];
  /** The number of blocks that cannot change when text is added. */
  finishedBlocks: number;
  /** The length of the text of those blocks. */
  finishedLength: number;
  /** The text defines a link target, which can change a block anywhere in it. */
  hasDefinitions: boolean;
}

/** Returns the HTML of a code block. `closed` is false while the closing fence is missing. */
export type CodeBlock = (language: string, text: string, closed: boolean) => string;

const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { ignoreBOM: true });

/** Renders Markdown as HTML. Raw HTML in the text shows as text. */
export class Markdown {
  #module: WebAssembly.Module;
  #code: CodeBlock;
  /** Null after a trap, which leaves the module's memory undefined. */
  #exports: Exports | null = null;

  constructor(module: WebAssembly.Module, code: CodeBlock) {
    this.#module = module;
    this.#code = code;
  }

  /** Returns null when the renderer fails. */
  render(text: string, breaks: boolean): Rendered | null {
    const wasm = (this.#exports ??= this.#start());
    const bytes = encoder.encode(text);
    try {
      const at = wasm.input(bytes.length);
      new Uint8Array(wasm.memory.buffer, at, bytes.length).set(bytes);
      const result = wasm.render(breaks) / 4;
      const words = new Uint32Array(wasm.memory.buffer);
      const [html, ends, count, finishedBlocks, finishedLength, hasDefinitions] = words.subarray(result, result + 6);
      let start = 0;
      const blocks = Array.from(words.subarray(ends / 4, ends / 4 + count), (end) => {
        const block = read(wasm, html + start, end - start);
        start = end;
        return block;
      });
      return { blocks, finishedBlocks, finishedLength, hasDefinitions: hasDefinitions !== 0 };
    } catch (error) {
      this.#exports = null;
      if (error instanceof WebAssembly.RuntimeError) return null;
      throw error;
    }
  }

  #start(): Exports {
    let block = new Uint8Array();
    const host = {
      code: (info: number, infoLength: number, text: number, textLength: number, closed: number) => {
        block = encoder.encode(this.#code(read(wasm, info, infoLength), read(wasm, text, textLength), closed !== 0));
        return block.length;
      },
      take: (out: number) => new Uint8Array(wasm.memory.buffer, out, block.length).set(block),
    };
    const wasm = new WebAssembly.Instance(this.#module, { host }).exports as unknown as Exports;
    return wasm;
  }
}

function read(wasm: Exports, at: number, length: number): string {
  return decoder.decode(new Uint8Array(wasm.memory.buffer, at, length));
}

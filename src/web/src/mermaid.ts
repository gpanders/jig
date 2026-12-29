interface Exports {
  memory: WebAssembly.Memory;
  input(length: number): number;
  render(cols: number, cellWidth: number, cellHeight: number, partial: boolean): number;
  outputPtr(): number;
}

/** The size of a character of the monospace font, in CSS pixels. */
export interface Cell {
  width: number;
  height: number;
}

/** Returns the number of character cells that a text takes. */
export type Measure = (text: string) => number;

/** Draws Mermaid diagrams as SVG. */
export class Mermaid {
  #module: WebAssembly.Module;
  #exports: Exports | null = null;
  #measure: Measure = (text) => text.length;

  constructor(module: WebAssembly.Module) {
    this.#module = module;
  }

  /**
   * Returns the SVG of `source` in at most `cols` cells when it fits, or null
   * when `source` is not a supported diagram. The last line of a `partial`
   * source may be incomplete.
   */
  render(source: string, cols: number, cell: Cell, measure: Measure, partial = false): string | null {
    this.#measure = measure;
    const wasm = (this.#exports ??= this.#start());
    const bytes = new TextEncoder().encode(source);
    try {
      const at = wasm.input(bytes.length);
      new Uint8Array(wasm.memory.buffer, at, bytes.length).set(bytes);
      const length = wasm.render(cols, cell.width, cell.height, partial);
      return length === 0 ? null : read(wasm, wasm.outputPtr(), length);
    } catch (error) {
      // The memory of a module is undefined after a trap.
      this.#exports = null;
      if (error instanceof WebAssembly.RuntimeError) return null;
      throw error;
    }
  }

  #start(): Exports {
    const host = { measure: (at: number, length: number) => this.#measure(read(wasm, at, length)) };
    const wasm = new WebAssembly.Instance(this.#module, { host }).exports as unknown as Exports;
    return wasm;
  }
}

function read(wasm: Exports, at: number, length: number): string {
  return new TextDecoder().decode(new Uint8Array(wasm.memory.buffer, at, length));
}

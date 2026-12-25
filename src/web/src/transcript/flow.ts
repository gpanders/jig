/** How long a burst of text takes to show, in milliseconds. */
export const DRAIN_MS = 400;

const MAX_WORD = 24;

/** Paces streamed text, so that a burst shows as a steady flow of words. */
export class Flow {
  #rate = 0;

  /** Sets the pace that shows `waiting` characters within the drain time. */
  arrive(waiting: number) {
    this.#rate = waiting / DRAIN_MS;
  }

  /** The length of `text` to show `elapsed` ms after `shown` characters showed. */
  next(text: string, shown: number, elapsed: number): number {
    const target = shown + Math.max(1, Math.round(this.#rate * elapsed));
    if (target >= text.length) return text.length;
    for (let end = target; end < Math.min(text.length, target + MAX_WORD); end += 1) {
      if (/\s/.test(text[end])) return end;
    }
    if (target + MAX_WORD >= text.length) return text.length;
    return /[\uDC00-\uDFFF]/.test(text[target]) ? target + 1 : target;
  }
}

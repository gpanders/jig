/** How long a word takes to fade in, in milliseconds. */
export const FADE_MS = 350;
/** The time over which the words of one update start to fade in, in milliseconds. */
export const SPREAD_MS = 66;

/** The time between two steps of the fade, in milliseconds. */
const STEP_MS = 33;
/** An update that adds more text than this catches up, and shows at once. */
const MAX_CHARS = 400;

interface Batch {
  start: number;
  end: number;
  time: number;
}

/** Fades in the words that each update adds to a rendered text. */
export class Fade {
  #batches: Batch[] = [];
  #length = 0;
  #words: { span: HTMLElement; time: number }[] = [];
  #timer: ReturnType<typeof setTimeout> | undefined;

  /**
   * Records at `now` that the rendered text has `length` characters. Text that
   * is not `fresh` shows at once. Returns whether any text still fades in.
   */
  grow(length: number, now: number, fresh: boolean): boolean {
    this.#batches = this.#batches.filter(({ start, time }) => start < length && now - time < FADE_MS + SPREAD_MS);
    if (fresh && length > this.#length && length - this.#length <= MAX_CHARS) this.#batches.push({ start: this.#length, end: length, time: now });
    this.#length = length;
    return this.#batches.length > 0;
  }

  /** Where the text that still fades in starts. */
  get start(): number {
    return this.#batches[0]?.start ?? this.#length;
  }

  /** The time until the character at `offset` starts to fade in, or null if it shows fully. */
  delay(offset: number, now: number): number | null {
    const batch = this.#batches.findLast(({ start }) => start <= offset);
    if (!batch) return null;
    const spread = SPREAD_MS * Math.min(1, (offset - batch.start) / (batch.end - batch.start));
    return Math.round(batch.time + spread - now);
  }

  /** Fades in the end of the text in `root`. Call it after each change to its content. */
  apply(root: HTMLElement, fresh: boolean) {
    const now = performance.now();
    let end = root.textContent.length;
    this.#words = this.#words.filter(({ span }) => span.isConnected);
    if (!this.grow(end, now, fresh)) return;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    while (walker.lastChild()) {}
    let node = walker.currentNode === root ? null : (walker.currentNode as Text);
    while (node && end > this.start) {
      const text = node;
      node = walker.previousNode() as Text | null;
      const start = end - text.data.length;
      if (text.data.trim() && !text.parentElement?.classList.contains("fade")) this.#wrap(text, start, now);
      end = start;
    }
    this.#step();
  }

  #wrap(text: Text, start: number, now: number) {
    const skip = Math.max(0, this.start - start);
    const parts = document.createDocumentFragment();
    if (skip > 0) parts.append(text.data.slice(0, skip));
    for (const match of text.data.slice(skip).matchAll(/\s*\S+\s*$|\s*\S+/g)) {
      const delay = this.delay(start + skip + match.index, now);
      if (delay === null || delay <= -FADE_MS) {
        parts.append(match[0]);
        continue;
      }
      const span = document.createElement("span");
      span.className = "fade";
      span.textContent = match[0];
      this.#words.push({ span, time: now + delay });
      parts.append(span);
    }
    text.replaceWith(parts);
  }

  /**
   * Steps the opacity of each word. A CSS animation needs a graphics layer for
   * each word and redraws at the display's full rate. A word that shows fully
   * becomes plain text, unless it is selected: that would clear the selection.
   */
  #step = () => {
    clearTimeout(this.#timer);
    const now = performance.now();
    this.#words = this.#words.filter(({ span, time }) => {
      const progress = Math.min(1, Math.max(0, (now - time) / FADE_MS));
      if (progress < 1) {
        span.style.opacity = progress.toFixed(2);
        return true;
      }
      if (getSelection()?.containsNode(span, true)) {
        span.removeAttribute("class");
        span.removeAttribute("style");
      } else {
        span.replaceWith(...span.childNodes);
      }
      return false;
    });
    if (this.#words.length > 0) this.#timer = setTimeout(() => requestAnimationFrame(this.#step), STEP_MS - 8);
  };
}

// The scripts in public/vendor define these globals.

declare const hljs: {
  getLanguage(name: string): object | undefined;
  highlight(code: string, options: { language: string; ignoreIllegals: boolean }): { value: string };
};

interface MarkdownToken {
  nesting: number;
  /** The first line of a block and the line after its last. */
  map?: [number, number] | null;
  content: string;
  /** The text after the opening marker of a fenced code block. */
  info: string;
  attrGet(name: string): string | null;
  attrSet(name: string, value: string): void;
}

interface MarkdownRenderer {
  rules: Record<string, (tokens: MarkdownToken[], index: number, options: object, env: object, self: MarkdownRenderer) => string>;
  render(tokens: MarkdownToken[], options: object, env: object): string;
  renderToken(tokens: MarkdownToken[], index: number, options: object): string;
}

interface MarkdownIt {
  options: object;
  renderer: MarkdownRenderer;
  parse(text: string, env: object): MarkdownToken[];
  render(text: string): string;
  disable(rule: string): MarkdownIt;
}

declare function markdownit(options: {
  html: boolean;
  linkify: boolean;
  breaks?: boolean;
  highlight(code: string, language: string): string;
}): MarkdownIt;

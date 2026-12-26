import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const { createBlockRenderer, renderMarkdownBlocks, useMarkdown } = await import("../src/render.ts");
useMarkdown(new WebAssembly.Module(readFileSync(new URL("../generated/markdown.wasm", import.meta.url))));

const texts = [
  "One\n\nTwo\nthree\n\nFour",
  "1. a\n\n2. b\n\n3. c\n\ntext\n\n1. d\n",
  "- a\n\n  b\n\n- c\n\n* d\n\n  * e\n\nend",
  "- a\n\n\n- b\n\n-\n\n- c",
  "Title\n===\n\ntext\n---\n\npara\n\n***bold***\n\n***\n\nend",
  "```js\nconst a = 1;\n\nconst b = 2;\n```\n\nafter\n\n~~~\nopen\n\nstill open",
  "para\n```a`\n\nx\n\n```\ncode\n```\n",
  "| a | b |\n|---|---|\n| 1 | 2 |\n\n| c |\n\n> quote\n\n> quote\nlazy\n\nend",
  "text\n\n    code\n\n    more\n\nend\n\n\tcode\n\n\tmore",
  "see [a] and [b]\n\nmore\n\n[a]: https://example.com\n\nlast [a]\n\n[b]: https://example.org\n",
  "one\r\n\r\ntwo\r\n\r\nthree",
  "😀 é\n\n漢 https://a.example/b\n\n😀\n\nend",
  "<div>\n\n*a*\n\n</div>\n\n# H\n\n#nope\n\n  \n\nend",
];

test("a growing text renders the same blocks as a complete text", () => {
  for (const breaks of [false, true]) {
    for (const text of texts) {
      for (const step of [1, 3]) {
        const render = createBlockRenderer();
        for (let end = 0; end < text.length + step; end += step) {
          const part = text.slice(0, end);
          assert.deepEqual(render(part, breaks), renderMarkdownBlocks(part, breaks), JSON.stringify(part));
        }
      }
    }
  }
});

test("a growing text of random Markdown renders the same blocks as a complete text", () => {
  const parts = ["a", "b c", "\n", "\n", "\n\n", "- ", "* ", "1", "2. ", "> ", "#", " ", "    ", "```", "---", "===", "| a |", "|--|", "[x]", "[x]: y", "**", "`", "\t"];
  let seed = 7;
  const next = () => (seed = (seed * 48271) % 2147483647);
  for (let run = 0; run < 400; run++) {
    const render = createBlockRenderer();
    let text = "";
    for (let i = 0; i < 40; i++) {
      text += parts[next() % parts.length];
      assert.deepEqual(render(text), renderMarkdownBlocks(text), JSON.stringify(text));
    }
  }
});

test("a text that is replaced renders again", () => {
  const render = createBlockRenderer();
  render("one\n\ntwo\n\nthree\nfour");
  assert.deepEqual(render("one\n\n2"), renderMarkdownBlocks("one\n\n2"));
  assert.deepEqual(render("one\n\n2\n3", true), renderMarkdownBlocks("one\n\n2\n3", true));
});

test("a reply renders as HTML that cannot run a script or load a file", () => {
  const [html] = renderMarkdownBlocks("<img src=x onerror=alert(1)> [a](javascript:alert(1)) [b](https://b.example/?q=\"x\")");
  assert.equal(
    html,
    '<p>&lt;img src=x onerror=alert(1)&gt; a <a href="https://b.example/?q=%22x%22" target="_blank" rel="noopener noreferrer">b</a></p>\n',
  );
  const [code] = renderMarkdownBlocks('```"><script>\n</code><script>\n```');
  assert.equal(code, "<pre><code>&lt;/code&gt;&lt;script&gt;\n</code></pre>");
});

test("a line end in a prompt is a line break", () => {
  assert.deepEqual(renderMarkdownBlocks("a\nb"), ["<p>a\nb</p>\n"]);
  assert.deepEqual(renderMarkdownBlocks("a\nb", true), ["<p>a<br />\nb</p>\n"]);
});

test("a URL without markup is a link", () => {
  assert.match(renderMarkdownBlocks("see https://example.com/漢.")[0], /<a href="https:\/\/example.com\/%E6%BC%A2"[^>]*>https:\/\/example.com\/漢<\/a>\./);
});

test("an image shows only when its data is in the text", () => {
  assert.match(renderMarkdownBlocks("![a](https://a.example/x.png)")[0], /^<p><a href="https:\/\/a.example\/x.png"[^>]*>a<\/a><\/p>\n$/);
  assert.equal(renderMarkdownBlocks("![a](data:image/png;base64,QQ==)")[0], '<p><img src="data:image/png;base64,QQ==" alt="a" /></p>\n');
});

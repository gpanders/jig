export interface TextPart {
  text: string;
  href?: string;
}

function findUrlStart(source: string, from: number): number {
  let pos = from;
  while (pos < source.length) {
    const found = source.indexOf("http", pos);
    if (found < 0) return -1;
    const rest = source.slice(found + 4);
    const hasScheme = rest.startsWith("://") || rest.startsWith("s://");
    const prev = found > 0 ? source.charCodeAt(found - 1) : 0;
    const prevAlnum =
      (prev >= 0x30 && prev <= 0x39) ||
      (prev >= 0x41 && prev <= 0x5a) ||
      (prev >= 0x61 && prev <= 0x7a);
    if (hasScheme && !prevAlnum) return found;
    pos = found + 4;
  }
  return -1;
}

function countChar(text: string, ch: string): number {
  let n = 0;
  for (let i = 0; i < text.length; i++) if (text[i] === ch) n++;
  return n;
}

function urlEnd(slice: string): number {
  let end = 0;
  while (end < slice.length) {
    const code = slice.charCodeAt(end);
    if (code <= 0x20 || code >= 0x7f) break;
    const ch = slice[end];
    if (ch === "\"" || ch === "'" || ch === "`" || ch === "<" || ch === ">") break;
    end++;
  }
  while (end > 0) {
    const last = slice[end - 1];
    if (last === "." || last === "," || last === ";" || last === ":" || last === "!" || last === "?") {
      end--;
    } else if (last === ")" && countChar(slice.slice(0, end), ")") > countChar(slice.slice(0, end), "(")) {
      end--;
    } else if (last === "]" && countChar(slice.slice(0, end), "]") > countChar(slice.slice(0, end), "[")) {
      end--;
    } else if (last === "}" && countChar(slice.slice(0, end), "}") > countChar(slice.slice(0, end), "{")) {
      end--;
    } else {
      break;
    }
  }
  return end;
}

/** Splits `source` into plain text and `http://` / `https://` link parts. */
export function linkifyParts(source: string): TextPart[] {
  const parts: TextPart[] = [];
  let pos = 0;
  let plainStart = 0;
  while (pos < source.length) {
    const start = findUrlStart(source, pos);
    if (start < 0) break;
    const schemeLen = source.startsWith("https://", start) ? 8 : 7;
    const end = start + urlEnd(source.slice(start));
    if (end <= start + schemeLen) {
      pos = start + schemeLen;
      continue;
    }
    if (start > plainStart) parts.push({ text: source.slice(plainStart, start) });
    const url = source.slice(start, end);
    parts.push({ text: url, href: url });
    pos = end;
    plainStart = end;
  }
  if (parts.length === 0) return [{ text: source }];
  if (plainStart < source.length) parts.push({ text: source.slice(plainStart) });
  return parts;
}

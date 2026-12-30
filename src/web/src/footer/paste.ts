import type { ByteRange, Image, PromptAttachment } from "$protocol";

export const MAX_PASTE_LINES = 10;
export const MAX_PASTE_BYTES = 1000;

const encoder = new TextEncoder();

export type EditorMarker =
  | { id: number; range: ByteRange; kind: "paste"; content: string }
  | { id: number; range: ByteRange; kind: "image"; image: Image };

export function normalizePaste(raw: string): string {
  return raw.replace(/\r\n|\r/g, "\n").replace(/\t/g, "    ");
}

export function countPasteLines(text: string): number {
  if (text.length === 0) return 0;
  let lines = 1;
  for (let i = 0; i < text.length; i++) {
    if (text.charCodeAt(i) === 10) lines += 1;
  }
  if (text.endsWith("\n")) lines -= 1;
  return lines;
}

export function utf8ByteLength(text: string): number {
  return encoder.encode(text).length;
}

export function utf16ToUtf8(text: string, utf16Offset: number): number {
  const clamped = Math.max(0, Math.min(utf16Offset, text.length));
  return encoder.encode(text.slice(0, clamped)).length;
}

export function utf8ToUtf16(text: string, utf8Offset: number): number {
  if (utf8Offset <= 0) return 0;
  let bytes = 0;
  let i = 0;
  while (i < text.length && bytes < utf8Offset) {
    const code = text.codePointAt(i)!;
    const utf8Len = code <= 0x7f ? 1 : code <= 0x7ff ? 2 : code <= 0xffff ? 3 : 4;
    if (bytes + utf8Len > utf8Offset) break;
    bytes += utf8Len;
    i += code > 0xffff ? 2 : 1;
  }
  return i;
}

export function pasteMarkerLabel(id: number, normalized: string): string | null {
  const lines = countPasteLines(normalized);
  const bytes = utf8ByteLength(normalized);
  if (lines <= MAX_PASTE_LINES && bytes <= MAX_PASTE_BYTES) return null;
  if (lines > MAX_PASTE_LINES) return `[paste #${id} +${lines} lines]`;
  return `[paste #${id} ${bytes} chars]`;
}

export function isValidByteRange(text: string, range: ByteRange): boolean {
  const total = utf8ByteLength(text);
  if (range.start < 0 || range.start >= range.end || range.end > total) return false;
  const start16 = utf8ToUtf16(text, range.start);
  const end16 = utf8ToUtf16(text, range.end);
  return utf16ToUtf8(text, start16) === range.start && utf16ToUtf8(text, end16) === range.end;
}

export function markerToAttachment(marker: EditorMarker): PromptAttachment {
  if (marker.kind === "paste") {
    return { range: { ...marker.range }, kind: { paste: marker.content } };
  }
  return { range: { ...marker.range }, kind: { image: marker.image } };
}

export function rebaseMarker(marker: EditorMarker, offsetUtf8: number): EditorMarker {
  if (offsetUtf8 === 0) return marker;
  return {
    ...marker,
    range: { start: marker.range.start + offsetUtf8, end: marker.range.end + offsetUtf8 },
  };
}

/**
 * Updates marker ranges after `prev` changes to `next`. Edits before a marker
 * shift its range, edits after leave it unchanged, and edits intersecting a
 * marker remove the marker and its payload.
 */
export function applyTextEdit(prev: string, next: string, markers: EditorMarker[]): EditorMarker[] {
  if (prev === next || markers.length === 0) return markers;
  let prefix = 0;
  const minLen = Math.min(prev.length, next.length);
  while (prefix < minLen && prev.charCodeAt(prefix) === next.charCodeAt(prefix)) prefix += 1;
  let suffix = 0;
  while (
    suffix < minLen - prefix &&
    prev.charCodeAt(prev.length - 1 - suffix) === next.charCodeAt(next.length - 1 - suffix)
  ) {
    suffix += 1;
  }
  const prevEnd16 = prev.length - suffix;
  const nextEnd16 = next.length - suffix;
  const editStart = utf16ToUtf8(prev, prefix);
  const editEnd = utf16ToUtf8(prev, prevEnd16);
  const inserted = utf16ToUtf8(next, nextEnd16) - utf16ToUtf8(next, prefix);
  const delta = inserted - (editEnd - editStart);
  const isPureInsert = editStart === editEnd;

  const kept: EditorMarker[] = [];
  for (const marker of markers) {
    if (marker.range.end < editStart || (marker.range.end === editStart && !isPureInsert)) {
      kept.push(marker);
      continue;
    }
    if (marker.range.end === editStart && isPureInsert) {
      kept.push(marker);
      continue;
    }
    if (marker.range.start > editEnd || (marker.range.start === editEnd && (!isPureInsert || editStart === marker.range.start))) {
      kept.push({
        ...marker,
        range: { start: marker.range.start + delta, end: marker.range.end + delta },
      });
      continue;
    }
    if (isPureInsert && marker.range.start >= editStart) {
      kept.push({
        ...marker,
        range: { start: marker.range.start + delta, end: marker.range.end + delta },
      });
    }
  }
  return kept;
}

/** Expands a deletion range to cover any marker touched by `[startUtf16, endUtf16)`. */
export function expandAtomicDeletion(
  text: string,
  markers: EditorMarker[],
  startUtf16: number,
  endUtf16: number,
): { start: number; end: number; removed: boolean } {
  let start = utf16ToUtf8(text, startUtf16);
  let end = utf16ToUtf8(text, endUtf16);
  let touched = false;
  for (const marker of markers) {
    if (start < marker.range.end && end > marker.range.start) {
      start = Math.min(start, marker.range.start);
      end = Math.max(end, marker.range.end);
      touched = true;
    }
  }
  if (!touched) return { start: startUtf16, end: endUtf16, removed: false };
  return { start: utf8ToUtf16(text, start), end: utf8ToUtf16(text, end), removed: true };
}

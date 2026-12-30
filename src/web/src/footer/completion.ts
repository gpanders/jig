import type { AttachmentProvider, ByteRange, CompleteItem, CompleteResult, PromptAttachment } from "$protocol";
import { isValidByteRange, utf16ToUtf8, utf8ToUtf16 } from "./paste.ts";

export const DEBOUNCE_MS = 120;

export interface ReferenceAnnotation {
  range: ByteRange;
  provider: string;
  value: string;
  available: boolean;
}

export interface FetchRequest {
  requestId: number;
  provider: string;
  query: string;
  base: string;
  agentId: string;
  providersEpoch: number;
}

export interface CompletionSession {
  provider: string;
  prefix: string;
  canComplete: boolean;
  canResolve: boolean;
  range: ByteRange;
  query: string;
  base: string;
  items: CompleteItem[];
  filtered: number[];
  separators: string[];
  incomplete: boolean;
  loading: boolean;
  selected: number;
  activeRequestId: number;
  pendingDueMs: number | null;
  requestedQuery: string;
}

export type AcceptOutcome =
  | { kind: "none" }
  | { kind: "navigate"; range: ByteRange; replacement: string; request: FetchRequest | null }
  | { kind: "commit"; range: ByteRange; replacement: string; annotation: ReferenceAnnotation | null };

export interface DraftSnapshot {
  text: string;
  annotations: ReferenceAnnotation[];
}

export class CompletionController {
  agentId = "";
  providersEpoch = 0;
  nextRequestId = 1;
  session: CompletionSession | null = null;

  setAgent(agentId: string): void {
    if (this.agentId === agentId) return;
    this.agentId = agentId;
    this.dismiss();
  }

  syncProviders(providers: AttachmentProvider[], annotations: ReferenceAnnotation[]): ReferenceAnnotation[] {
    this.providersEpoch += 1;
    this.dismiss();
    return annotations.map((ann) => ({
      ...ann,
      available: hasResolvableProvider(providers, ann.provider),
    }));
  }

  dismiss(): void {
    this.session = null;
  }

  moveSelection(delta: number): void {
    const sess = this.session;
    if (!sess || sess.filtered.length === 0) return;
    const len = sess.filtered.length;
    sess.selected = ((sess.selected + delta) % len + len) % len;
  }

  setSelected(index: number): void {
    const sess = this.session;
    if (!sess) return;
    if (sess.filtered.length === 0) {
      sess.selected = 0;
      return;
    }
    sess.selected = Math.max(0, Math.min(index, sess.filtered.length - 1));
  }

  failRequest(requestId: number): void {
    const sess = this.session;
    if (sess && sess.activeRequestId === requestId) sess.loading = false;
  }

  onTextChangedUtf16(
    text: string,
    cursorUtf16: number,
    providers: AttachmentProvider[],
    nowMs: number,
  ): FetchRequest | null {
    return this.onTextChanged(text, utf16ToUtf8(text, cursorUtf16), providers, nowMs);
  }

  onTextChanged(
    text: string,
    cursorUtf8: number,
    providers: AttachmentProvider[],
    nowMs: number,
  ): FetchRequest | null {
    const active = this.session;
    if (active) {
      const spaceRes = this.matchActiveSpaceQuery(active, text, cursorUtf8, nowMs);
      if (spaceRes !== undefined) return spaceRes;
    }
    const found = detectToken(text, cursorUtf8, providers);
    if (!found) {
      this.dismiss();
      return null;
    }
    const prov = found.provider;
    const query = sliceUtf8(text, found.range.start + utf8Len(prov.prefix), found.range.end);
    const sess = this.session;
    if (sess && sess.provider === prov.name && sess.range.start === found.range.start) {
      return this.updateActiveSession(sess, found.range, query, nowMs);
    }
    return this.startSession(prov, found.range, query);
  }

  private matchActiveSpaceQuery(
    sess: CompletionSession,
    text: string,
    cursorUtf8: number,
    nowMs: number,
  ): FetchRequest | null | undefined {
    const start16 = utf8ToUtf16(text, sess.range.start);
    const cursor16 = utf8ToUtf16(text, cursorUtf8);
    if (cursor16 < start16 + sess.prefix.length) return undefined;
    if (!text.slice(start16).startsWith(sess.prefix)) return undefined;
    const beforeCursor = text.slice(start16, cursor16);
    if (beforeCursor.includes("\n") || beforeCursor.includes("\r")) return undefined;
    if (!beforeCursor.includes(" ") && !beforeCursor.includes("\t")) return undefined;
    let end16 = cursor16;
    while (end16 < text.length && !isBoundary(text.charCodeAt(end16))) end16 += 1;
    const extQuery = text.slice(start16 + sess.prefix.length, end16);
    const keep = !sess.canComplete || sess.incomplete || hasAnyMatch(sess, extQuery);
    if (!keep) return undefined;
    const extRange: ByteRange = { start: sess.range.start, end: utf16ToUtf8(text, end16) };
    return this.updateActiveSession(sess, extRange, extQuery, nowMs);
  }

  tick(nowMs: number): FetchRequest | null {
    const sess = this.session;
    if (!sess || sess.pendingDueMs === null) return null;
    if (nowMs < sess.pendingDueMs) return null;
    const query = sess.query;
    sess.pendingDueMs = null;
    return this.issueRequest(sess, query);
  }

  onReply(
    requestId: number,
    agentId: string,
    providersEpoch: number,
    base: string,
    result: CompleteResult,
  ): boolean {
    const sess = this.session;
    if (!sess) return false;
    if (requestId !== sess.activeRequestId) return false;
    if (providersEpoch !== this.providersEpoch) return false;
    if (agentId !== this.agentId) return false;
    if (base !== sess.base) return false;
    sess.separators = [...result.separators];
    sess.base = baseOfQuery(sess.query, sess.separators);
    if (baseOfQuery(sess.requestedQuery, sess.separators) !== sess.base ||
        (result.incomplete && sess.requestedQuery !== sess.query)) {
      clearCandidates(sess);
      sess.pendingDueMs = 0;
      return false;
    }
    sess.items = result.items;
    sess.incomplete = result.incomplete;
    sess.loading = false;
    refilter(sess);
    return true;
  }

  accept(): AcceptOutcome {
    const sess = this.session;
    if (!sess) return { kind: "none" };
    if (sess.filtered.length === 0) {
      if (sess.loading) return { kind: "none" };
      this.dismiss();
      return { kind: "none" };
    }
    const origRange = sess.range;
    const item = sess.items[sess.filtered[sess.selected]];
    const replacement = `${sess.prefix}${item.value}`;
    const endRange: ByteRange = {
      start: origRange.start,
      end: origRange.start + utf8Len(replacement),
    };
    if (endsWithSeparator(item.value, sess.separators)) {
      sess.base = item.value;
      sess.query = item.value;
      sess.range = endRange;
      sess.pendingDueMs = null;
      clearCandidates(sess);
      const request = sess.canComplete ? this.issueRequest(sess, item.value) : null;
      return { kind: "navigate", range: origRange, replacement, request };
    }
    const annotation: ReferenceAnnotation | null = sess.canResolve
      ? { range: endRange, provider: sess.provider, value: item.value, available: true }
      : null;
    this.dismiss();
    return { kind: "commit", range: origRange, replacement, annotation };
  }

  private startSession(prov: AttachmentProvider, range: ByteRange, query: string): FetchRequest | null {
    this.dismiss();
    const sess: CompletionSession = {
      provider: prov.name,
      prefix: prov.prefix,
      canComplete: prov.can_complete,
      canResolve: prov.can_resolve,
      range,
      query,
      base: "",
      items: [],
      filtered: [],
      separators: [],
      incomplete: false,
      loading: false,
      selected: 0,
      activeRequestId: 0,
      pendingDueMs: null,
      requestedQuery: query,
    };
    this.session = sess;
    if (!prov.can_complete && prov.can_resolve) {
      setLocalAttachItem(sess);
      return null;
    }
    return this.issueRequest(sess, query);
  }

  private updateActiveSession(
    sess: CompletionSession,
    range: ByteRange,
    query: string,
    nowMs: number,
  ): FetchRequest | null {
    sess.query = query;
    sess.range = range;
    if (!sess.canComplete && sess.canResolve) {
      setLocalAttachItem(sess);
      return null;
    }
    const newBase = baseOfQuery(query, sess.separators);
    if (newBase !== sess.base) {
      sess.base = newBase;
      sess.pendingDueMs = null;
      clearCandidates(sess);
      return this.issueRequest(sess, query);
    }
    if (!sess.incomplete) {
      refilter(sess);
      return null;
    }
    clearCandidates(sess);
    sess.incomplete = true;
    sess.activeRequestId = 0;
    sess.loading = true;
    sess.pendingDueMs = nowMs + DEBOUNCE_MS;
    return null;
  }

  private issueRequest(sess: CompletionSession, query: string): FetchRequest {
    const requestId = this.nextRequestId++;
    sess.requestedQuery = query;
    sess.activeRequestId = requestId;
    sess.loading = true;
    return {
      requestId,
      provider: sess.provider,
      query,
      base: sess.base,
      agentId: this.agentId,
      providersEpoch: this.providersEpoch,
    };
  }
}

export function applyAnnotationEdit(
  prev: string,
  next: string,
  annotations: ReferenceAnnotation[],
): ReferenceAnnotation[] {
  if (prev === next || annotations.length === 0) return annotations;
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
  const editStart = utf16ToUtf8(prev, prefix);
  const editEnd = utf16ToUtf8(prev, prev.length - suffix);
  const inserted = utf16ToUtf8(next, next.length - suffix) - utf16ToUtf8(next, prefix);
  return replaceAnnotations(annotations, editStart, editEnd, inserted);
}

export function replaceAnnotations(
  annotations: ReferenceAnnotation[],
  editStart: number,
  editEnd: number,
  inserted: number,
): ReferenceAnnotation[] {
  const delta = inserted - (editEnd - editStart);
  const isInsert = editStart === editEnd;

  const out: ReferenceAnnotation[] = [];
  for (const ann of annotations) {
    if (ann.range.end < editStart || (ann.range.end === editStart && editStart !== ann.range.start)) {
      if (isInsert || ann.range.end <= editStart) {
        out.push(ann);
        continue;
      }
    }
    if (ann.range.start > editEnd || (ann.range.start === editEnd && !isInsert)) {
      out.push({ ...ann, range: { start: ann.range.start + delta, end: ann.range.end + delta } });
      continue;
    }
    if (isInsert && ann.range.start === editStart) {
      out.push({ ...ann, range: { start: ann.range.start + delta, end: ann.range.end + delta } });
    }
  }
  return out;
}

export function restoreAnnotations(
  text: string,
  items: PromptAttachment[],
  providers: AttachmentProvider[],
): ReferenceAnnotation[] {
  const out: ReferenceAnnotation[] = [];
  for (const item of items) {
    if (!("reference" in item.kind) || !item.range) continue;
    if (!isValidByteRange(text, item.range)) continue;
    out.push({
      range: { ...item.range },
      provider: item.kind.reference.provider,
      value: item.kind.reference.value,
      available: hasResolvableProvider(providers, item.kind.reference.provider),
    });
  }
  return out;
}

export function cloneDraftSnapshot(text: string, annotations: ReferenceAnnotation[]): DraftSnapshot {
  return {
    text,
    annotations: annotations.map((ann) => ({ ...ann, range: { ...ann.range } })),
  };
}

function detectToken(
  text: string,
  cursorUtf8: number,
  providers: AttachmentProvider[],
): { provider: AttachmentProvider; range: ByteRange } | null {
  const total = utf8Len(text);
  if (cursorUtf8 < 0 || cursorUtf8 > total || providers.length === 0) return null;
  const cursor16 = utf8ToUtf16(text, cursorUtf8);
  let start16 = cursor16;
  while (start16 > 0 && !isBoundary(text.charCodeAt(start16 - 1))) start16 -= 1;
  let end16 = cursor16;
  while (end16 < text.length && !isBoundary(text.charCodeAt(end16))) end16 += 1;
  const token = text.slice(start16, end16);
  let best: AttachmentProvider | null = null;
  for (const prov of providers) {
    if (!prov.can_complete && !prov.can_resolve) continue;
    if (!token.startsWith(prov.prefix)) continue;
    if (best && prov.prefix.length <= best.prefix.length) continue;
    best = prov;
  }
  if (!best) return null;
  const start = utf16ToUtf8(text, start16);
  const end = utf16ToUtf8(text, end16);
  if (cursorUtf8 < start + utf8Len(best.prefix)) return null;
  if (best.prefix === "@" && token.length > 1 && token[1] === "{") return null;
  return { provider: best, range: { start, end } };
}

function isBoundary(code: number): boolean {
  return code === 32 || code === 9 || code === 10 || code === 13;
}

function baseOfQuery(query: string, separators: string[]): string {
  let bestEnd = 0;
  for (const sep of separators) {
    if (!sep) continue;
    const idx = query.lastIndexOf(sep);
    if (idx !== -1 && idx + sep.length > bestEnd) bestEnd = idx + sep.length;
  }
  return query.slice(0, bestEnd);
}

function endsWithSeparator(value: string, separators: string[]): boolean {
  return separators.some((sep) => sep.length > 0 && value.endsWith(sep));
}

function clearCandidates(sess: CompletionSession): void {
  sess.items = [];
  sess.filtered = [];
  sess.selected = 0;
  sess.incomplete = false;
}

function componentOf(value: string, base: string): string {
  return base.length > 0 && value.startsWith(base) ? value.slice(base.length) : value;
}

function filterOf(query: string, base: string): string {
  return base.length <= query.length && query.startsWith(base) ? query.slice(base.length) : query;
}

function isWordSep(ch: string): boolean {
  return ch === "/" || ch === "-" || ch === "_" || ch === "." || ch === " " || ch === ":";
}

function fuzzyScore(haystack: string, needle: string): number | null {
  if (needle.length === 0) return 0;
  if (haystack.length < needle.length) return null;
  const hLower = haystack.toLowerCase();
  const nLower = needle.toLowerCase();
  if (hLower === nLower) return 10_000;
  let score = 0;
  let h = 0;
  let prevMatch = -1;
  for (let i = 0; i < nLower.length; i++) {
    const idx = hLower.indexOf(nLower[i], h);
    if (idx === -1) return null;
    score += 1;
    if (prevMatch >= 0) {
      if (idx === prevMatch + 1) score += 8;
      else score -= Math.min(idx - prevMatch - 1, 4);
    } else if (idx === 0) {
      score += 10;
    }
    if (idx > 0 && isWordSep(haystack[idx - 1])) score += 5;
    prevMatch = idx;
    h = idx + 1;
  }
  score -= Math.min(haystack.length - needle.length, 16);
  return score;
}

function hasAnyMatch(sess: CompletionSession, query: string): boolean {
  const filter = filterOf(query, sess.base);
  for (const item of sess.items) {
    if (fuzzyScore(componentOf(item.value, sess.base), filter) !== null) return true;
    if (item.label && fuzzyScore(item.label, filter) !== null) return true;
  }
  return false;
}

function refilter(sess: CompletionSession): void {
  const filter = filterOf(sess.query, sess.base);
  const filtered: number[] = [];
  let exact = -1;
  let bestIdx = -1;
  let bestScore = -Infinity;
  for (let i = 0; i < sess.items.length; i++) {
    const item = sess.items[i];
    const component = componentOf(item.value, sess.base);
    const score = filter.length === 0
      ? 0
      : (fuzzyScore(component, filter) ?? (item.label ? fuzzyScore(item.label, filter) : null));
    if (score === null) continue;
    const pos = filtered.length;
    if (item.value === sess.query) exact = pos;
    if (filter.length > 0 && score > bestScore) {
      bestScore = score;
      bestIdx = pos;
    }
    filtered.push(i);
  }
  sess.filtered = filtered;
  sess.selected = exact >= 0 ? exact : bestIdx >= 0 ? bestIdx : 0;
}

function setLocalAttachItem(sess: CompletionSession): void {
  if (!sess.query) return clearCandidates(sess);
  sess.items = [{ value: sess.query, label: `Attach ${sess.prefix}${sess.query}`, description: null, icon: null }];
  sess.filtered = [0];
  sess.selected = 0;
  sess.incomplete = false;
  sess.loading = false;
}

export function hasResolvableProvider(providers: AttachmentProvider[], name: string): boolean {
  return providers.some((prov) => prov.name === name && prov.can_resolve);
}

export function annotationToAttachment(ann: ReferenceAnnotation): PromptAttachment {
  return { range: { ...ann.range }, kind: { reference: { provider: ann.provider, value: ann.value } } };
}

export function rebaseAnnotation(ann: ReferenceAnnotation, offsetUtf8: number): ReferenceAnnotation {
  if (offsetUtf8 === 0) return ann;
  return {
    ...ann,
    range: { start: ann.range.start + offsetUtf8, end: ann.range.end + offsetUtf8 },
  };
}

function utf8Len(text: string): number {
  return utf16ToUtf8(text, text.length);
}

function sliceUtf8(text: string, start: number, end: number): string {
  return text.slice(utf8ToUtf16(text, start), utf8ToUtf16(text, end));
}

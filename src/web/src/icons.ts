export type IconsOption = false | Record<string, string | false>;

export type FillRule = "nonzero" | "evenodd";
export type LineCap = "butt" | "round" | "square";
export type LineJoin = "miter" | "round" | "bevel";

export interface PaintStyle {
  fill: "none" | "currentColor";
  fillRule?: FillRule;
  stroke: "none" | "currentColor";
  strokeWidth?: string;
  lineCap?: LineCap;
  lineJoin?: LineJoin;
}

export type IconShape =
  | ({ tag: "path"; d: string } & PaintStyle)
  | ({ tag: "rect"; x?: string; y?: string; width: string; height: string; rx?: string; ry?: string } & PaintStyle)
  | ({ tag: "circle"; cx?: string; cy?: string; r: string } & PaintStyle)
  | ({ tag: "ellipse"; cx?: string; cy?: string; rx: string; ry: string } & PaintStyle)
  | ({ tag: "line"; x1?: string; y1?: string; x2?: string; y2?: string } & PaintStyle)
  | ({ tag: "polyline"; points: string } & PaintStyle)
  | ({ tag: "polygon"; points: string } & PaintStyle);

export interface ParsedIcon {
  viewBox: string;
  shapes: IconShape[];
}

const MAX_SOURCE_BYTES = 16 * 1024;
const MAX_ELEMENTS = 64;
const MAX_GROUP_DEPTH = 16;

function svg24(body: string): string {
  return `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">${body}</svg>`;
}

export const BUILTIN_ICONS: Readonly<Record<string, string>> = {
  copy: svg24(
    '<rect x="8.5" y="8.5" width="11.5" height="11.5" rx="2.2"/>' +
      '<path d="M5.8 15.5H5.5A1.5 1.5 0 0 1 4 14V5.5A1.5 1.5 0 0 1 5.5 4H14A1.5 1.5 0 0 1 15.5 5.5V5.8"/>',
  ),
  "chevron-right": "M8.5 5.5L15.5 12L8.5 18.5",
  "chevron-down": "M7 8.5L12 14.5L17 8.5",
  check: "M4.5 12.5L9.5 17.5L19.5 6.5",
  close: "M6 6L18 18M18 6L6 18",
  maximize: "M14 4H20V10M20 4L13.5 10.5M10 20H4V14M4 20L10.5 13.5",
  minimize: "M4 14H10V20M10 14L4 20M20 10H14V4M14 10L20 4",
  stop: '<svg viewBox="0 0 24 24" fill="currentColor"><rect x="4.5" y="4.5" width="15" height="15" rx="2.5"/></svg>',
  background: "M9 6L15 12L9 18L3 12ZM15 6L21 12L15 18",
  open: "M14 4H20V10M10 14L20 4M19 14v5a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2h5",
  terminal: "M4 17L10 11L4 5M12 19H20",
  file: svg24(
    '<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6"/>',
  ),
  "file-plus": svg24(
    '<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6M12 18v-6M9 15h6"/>',
  ),
  pencil: "M17 3a2.83 2.83 0 1 1 4 4L7.5 20.5L2 22l1.5-5.5Z",
  code: "M16 18l6-6-6-6M8 6l-6 6 6 6",
  folder: "M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z",
  eye: svg24(
    '<path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7-10-7-10-7Z"/><circle cx="12" cy="12" r="3"/>',
  ),
  book: "M4 19.5v-15A2.5 2.5 0 0 1 6.5 2H20v20H6.5a2.5 2.5 0 0 1 0-5H20",
  bot: svg24(
    '<path d="M12 8V4H8"/><rect x="4" y="8" width="16" height="12" rx="2"/><path d="M2 14h2M20 14h2M9 13v2M15 13v2"/>',
  ),
  clock: svg24('<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>'),
  search: svg24('<circle cx="11" cy="11" r="7"/><path d="M20 20l-4.2-4.2"/>'),
  globe: svg24('<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/>'),
  database: svg24('<ellipse cx="12" cy="5" rx="8" ry="3"/><path d="M4 5v14a8 3 0 0 0 16 0V5M4 12a8 3 0 0 0 16 0"/>'),
  cloud: "M17.5 19H9a5 5 0 0 1-.5-9.97A7 7 0 0 1 21 12a4 4 0 0 1-3.5 7Z",
  git: svg24(
    '<circle cx="6" cy="6" r="3"/><circle cx="18" cy="6" r="3"/><circle cx="6" cy="18" r="3"/><path d="M6 9v6M18 9a6 6 0 0 1-6 6H9"/>',
  ),
  wrench: "M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.77-3.77a6 6 0 0 1-7.94 7.94l-6.91 6.91a2.12 2.12 0 0 1-3-3l6.91-6.91a6 6 0 0 1 7.94-7.94Z",
  play: "M6 4l14 8-14 8Z",
  spark: "M12 2l2.4 7.6L22 12l-7.6 2.4L12 22l-2.4-7.6L2 12l7.6-2.4Z",
  bell: "M18 8A6 6 0 0 0 6 8c0 7-3 9-3 9h18s-3-2-3-9M13.73 21a2 2 0 0 1-3.46 0",
  info: svg24('<circle cx="12" cy="12" r="9"/><path d="M12 16v-4M12 8h.01"/>'),
  warning: svg24(
    '<path d="M10.3 3.9L1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0Z"/>' +
      '<path d="M12 9v4M12 17h.01"/>',
  ),
  error: svg24('<circle cx="12" cy="12" r="9"/><path d="M15 9l-6 6M9 9l6 6"/>'),
  "arrow-up": "M12 19V5M5 12l7-7 7 7",
  "arrow-down": "M12 5v14M19 12l-7 7-7-7",
};

const BARE_PATH_STYLE: PaintStyle = {
  fill: "none",
  stroke: "currentColor",
  strokeWidth: "2",
  lineCap: "round",
  lineJoin: "round",
};

const SVG_DEFAULT_STYLE: PaintStyle = {
  fill: "currentColor",
  stroke: "none",
  strokeWidth: "1",
  lineCap: "butt",
  lineJoin: "miter",
};

const SAFE_PATH_RE = /^[0-9eE.+\-,\sMmLlHhVvCcSsQqTtAaZz]+$/;
const SAFE_POINTS_RE = /^[0-9eE.+\-,\s]+$/;
const SAFE_NUM_RE = /^\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\s*(?:px)?\s*$/;

function safeNum(value: string | undefined): string | undefined {
  if (value === undefined || !SAFE_NUM_RE.test(value)) return undefined;
  const n = Number.parseFloat(value);
  return Number.isFinite(n) ? String(n) : undefined;
}

function parseAttrs(raw: string): Record<string, string> {
  const attrs: Record<string, string> = {};
  const re = /([a-zA-Z_:][\w:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')/g;
  let match: RegExpExecArray | null;
  while ((match = re.exec(raw)) !== null) {
    attrs[match[1]] = match[2] ?? match[3] ?? "";
  }
  return attrs;
}

function applyPaint(base: PaintStyle, attrs: Record<string, string>): PaintStyle {
  const next: PaintStyle = { ...base };
  if (attrs.fill !== undefined) {
    next.fill = attrs.fill.trim().toLowerCase() === "none" ? "none" : "currentColor";
  }
  if (attrs["fill-rule"] !== undefined) {
    const v = attrs["fill-rule"].trim().toLowerCase();
    if (v === "evenodd" || v === "nonzero") next.fillRule = v;
  }
  if (attrs.stroke !== undefined) {
    next.stroke = attrs.stroke.trim().toLowerCase() === "none" ? "none" : "currentColor";
  }
  const sw = safeNum(attrs["stroke-width"]);
  if (sw !== undefined && Number(sw) >= 0) next.strokeWidth = sw;
  if (attrs["stroke-linecap"] !== undefined) {
    const v = attrs["stroke-linecap"].trim().toLowerCase();
    if (v === "butt" || v === "round" || v === "square") next.lineCap = v;
  }
  if (attrs["stroke-linejoin"] !== undefined) {
    const v = attrs["stroke-linejoin"].trim().toLowerCase();
    if (v === "miter" || v === "round" || v === "bevel") next.lineJoin = v;
  }
  return next;
}

function parseViewBox(attrs: Record<string, string>): string | null {
  if (attrs.viewBox !== undefined) {
    const parts = attrs.viewBox.trim().split(/[\s,]+/).map(Number);
    if (parts.length !== 4 || parts.some((n) => !Number.isFinite(n)) || parts[2] <= 0 || parts[3] <= 0) {
      return null;
    }
    return parts.join(" ");
  }
  const w = safeNum(attrs.width) ?? "24";
  const h = safeNum(attrs.height) ?? "24";
  if (Number(w) <= 0 || Number(h) <= 0) return null;
  return `0 0 ${w} ${h}`;
}

function parseShape(tag: string, attrs: Record<string, string>, style: PaintStyle): IconShape | null {
  switch (tag) {
    case "path": {
      const d = attrs.d?.trim();
      if (!d || !SAFE_PATH_RE.test(d)) return null;
      return { tag: "path", d, ...style };
    }
    case "rect": {
      const width = safeNum(attrs.width);
      const height = safeNum(attrs.height);
      if (!width || !height || Number(width) <= 0 || Number(height) <= 0) return null;
      return {
        tag: "rect",
        x: safeNum(attrs.x),
        y: safeNum(attrs.y),
        width,
        height,
        rx: safeNum(attrs.rx),
        ry: safeNum(attrs.ry),
        ...style,
      };
    }
    case "circle": {
      const r = safeNum(attrs.r);
      if (!r || Number(r) <= 0) return null;
      return { tag: "circle", cx: safeNum(attrs.cx), cy: safeNum(attrs.cy), r, ...style };
    }
    case "ellipse": {
      const rx = safeNum(attrs.rx);
      const ry = safeNum(attrs.ry);
      if (!rx || !ry || Number(rx) <= 0 || Number(ry) <= 0) return null;
      return { tag: "ellipse", cx: safeNum(attrs.cx), cy: safeNum(attrs.cy), rx, ry, ...style };
    }
    case "line":
      return {
        tag: "line",
        x1: safeNum(attrs.x1),
        y1: safeNum(attrs.y1),
        x2: safeNum(attrs.x2),
        y2: safeNum(attrs.y2),
        ...style,
      };
    case "polyline":
    case "polygon": {
      const points = attrs.points?.trim();
      if (!points || !SAFE_POINTS_RE.test(points)) return null;
      return { tag, points, ...style };
    }
    default:
      return null;
  }
}

/**
 * Parses a bare SVG path `d` string or a safe minimal `<svg>` document into a
 * strictly whitelisted AST. Rejects unsafe tags, scripts, event handlers, and
 * malformed syntax.
 */
export function parseIcon(source: string): ParsedIcon | null {
  const trimmed = source.trim();
  if (!trimmed || trimmed.length > MAX_SOURCE_BYTES) return null;
  if (!trimmed.startsWith("<")) {
    if (!SAFE_PATH_RE.test(trimmed) || !/^[Mm]/.test(trimmed)) return null;
    return { viewBox: "0 0 24 24", shapes: [{ tag: "path", d: trimmed, ...BARE_PATH_STYLE }] };
  }

  const tagRe = /<!--[\s\S]*?-->|<(\/?)([a-zA-Z][\w:-]*)((?:\s+[^<>]*?)?)(\/?)>/g;
  const styleStack: PaintStyle[] = [];
  const shapes: IconShape[] = [];
  let viewBox: string | null = null;
  let sawSvg = false;
  let match: RegExpExecArray | null;

  while ((match = tagRe.exec(trimmed)) !== null) {
    if (match[0].startsWith("<!--")) continue;
    const isClosing = match[1] === "/";
    const tag = match[2];
    const attrText = match[3] ?? "";
    const selfClosing = match[4] === "/";

    if (isClosing) {
      if (tag === "g" || tag === "svg") styleStack.pop();
      continue;
    }
    if (tag === "svg") {
      if (sawSvg) return null;
      sawSvg = true;
      const attrs = parseAttrs(attrText);
      viewBox = parseViewBox(attrs);
      if (!viewBox) return null;
      styleStack.push(applyPaint(SVG_DEFAULT_STYLE, attrs));
      continue;
    }
    if (!sawSvg) return null;
    const parent = styleStack[styleStack.length - 1] ?? SVG_DEFAULT_STYLE;
    if (tag === "g") {
      if (!selfClosing) {
        if (styleStack.length >= MAX_GROUP_DEPTH) return null;
        styleStack.push(applyPaint(parent, parseAttrs(attrText)));
      }
      continue;
    }
    const attrs = parseAttrs(attrText);
    const shape = parseShape(tag, attrs, applyPaint(parent, attrs));
    if (shape) {
      shapes.push(shape);
      if (shapes.length > MAX_ELEMENTS) return null;
    }
  }
  return sawSvg && viewBox && shapes.length > 0 ? { viewBox, shapes } : null;
}

const parsedCache = new Map<string, ParsedIcon | null>();

function cachedParse(source: string): ParsedIcon | null {
  let parsed = parsedCache.get(source);
  if (parsed === undefined) {
    parsed = parseIcon(source);
    if (parsedCache.size > 256) parsedCache.clear();
    parsedCache.set(source, parsed);
  }
  return parsed;
}

/** Resolves a named icon using `config` overrides before built-in icons. */
export function resolveIcon(name: string | null | undefined, config: IconsOption): ParsedIcon | null {
  if (!name || config === false) return null;
  if (Object.prototype.hasOwnProperty.call(config, name)) {
    const entry = config[name];
    return typeof entry === "string" ? cachedParse(entry) : null;
  }
  const builtin = BUILTIN_ICONS[name];
  return builtin ? cachedParse(builtin) : null;
}

/** Validates an `options.icons` value sent from Lua `ui_attach`. */
export function isValidIconsOption(value: unknown): value is IconsOption {
  if (value === false) return true;
  if (Array.isArray(value) && value.length === 0) return true;
  if (typeof value !== "object" || value === null || Array.isArray(value)) return false;
  for (const entry of Object.values(value as Record<string, unknown>)) {
    if (entry !== false && typeof entry !== "string") return false;
  }
  return true;
}

export function normalizeIconsOption(value: unknown): IconsOption {
  if (value === false) return false;
  if (Array.isArray(value) && value.length === 0) return {};
  return { ...(value as Record<string, string | false>) };
}

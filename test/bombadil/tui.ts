import { always, eventually } from "@antithesishq/bombadil";
import { CharSet } from "@antithesishq/bombadil/actions";
import {
  actions,
  extract,
  weighted,
  type ActionTemplate,
} from "@antithesishq/bombadil/terminal";
import { noReplacementChars } from "@antithesishq/bombadil/terminal/defaults";
import { CharSets } from "@antithesishq/bombadil/terminal/defaults/actions";

export { noReplacementChars };

const ctrlC = "\x03";
const quit = "x" + ctrlC + ctrlC;
const poll = "\x05";

function submit(prompt: string): string {
  return "x" + ctrlC + prompt + "\r";
}

function ping(id: number): string {
  return submit("\x1b[200~request" + id + "\n\nping\x1b[201~");
}

let sequence = 0;
let idle = 0;
let pending: "ping" | "interrupt" | "probe" | "quit" | null = null;
let running = false;

const screen = extract((state) => {
  if (state.lastAction === null) {
    sequence = 0;
    idle = 0;
    pending = null;
    running = false;
  }
  const lines = Array.from({ length: state.grid.size.rows }, (_, i) => state.grid.rowText(i).trimEnd());
  const bottom = lines.findLastIndex((line) => line.startsWith("─"));
  const top = lines.slice(0, bottom).findLastIndex((line) => line.startsWith("─"));
  const busy = top >= 0 && /[\u2800-\u28ff]|Working/.test(lines[top]);
  const action = state.lastAction;
  const key = action && "TypeText" in action ? action.TypeText : "";
  const asked = key === ping(sequence + 1);
  const interrupted = running && (key === "\x1b" || key === ctrlC);
  if (key === quit) pending = "quit";
  if (asked || interrupted) {
    sequence++;
    pending = asked ? "ping" : "interrupt";
  }
  const marker = "ready" + sequence;
  if (pending === "interrupt" && key === marker) pending = "probe";
  if (pending === "probe" && !busy && top >= 0 &&
      lines.slice(top + 1, bottom).some((line) => line.includes(marker))) pending = null;
  if (pending === "ping") {
    const start = lines.indexOf("┃ request" + sequence);
    const prompt = lines.indexOf("┃ ping", start + 1);
    if (start >= 0 && prompt > start && lines.slice(prompt + 1, top).some((line) => line.trim() === "pong")) {
      pending = null;
    }
  }
  running = busy;
  idle = busy || key.includes("\r") ? 0 : idle + 1;
  return { busy, asked, interrupted, pending, marker, next: sequence + 1, settled: idle >= 50 };
});

const exitStatus = extract((state) => state.exitStatus);

export const exitsCleanly = always(() => {
  const status = exitStatus.current;
  if (status === null) return true;
  if (status.signal === null) return status.code === 0;
  return screen.current.pending === "quit" && status.signal.startsWith("Interrupt");
});

export const exitsOnlyOnQuit = always(() => exitStatus.current === null || screen.current.pending === "quit");

export const pingGetsPong = always(() =>
  screen.current.asked ? eventually(() => screen.current.pending === null).within(5, "seconds") : true,
);

export const interruptStopsRun = always(() =>
  screen.current.interrupted ? eventually(() => screen.current.pending === null).within(5, "seconds") : true,
);

const text = CharSet.union(
  CharSet.fromRange(0x20, 0x23),
  CharSet.fromRange(0x25, 0x7e),
  CharSets.UNICODE_LATIN_EXTENDED,
  CharSets.UNICODE_GREEK,
  CharSets.UNICODE_CJK,
  CharSets.UNICODE_EMOTICONS,
);

const editing = CharSet.union(
  CharSets.CONTROL_EDITING,
  CharSets.CONTROL_EDITING_ALT,
  CharSets.CONTROL_ARROWS,
  CharSets.CONTROL_NAVIGATION,
);

const scripts = ["slow", "sleep", "agent", "tools"];

function templates(...texts: string[]): ActionTemplate[] {
  return texts.map((t) => ({ TypeText: { CharSet: CharSet.fromLiterals(t) } }));
}

function type(...texts: string[]) {
  return actions(() => templates(...texts));
}

const random = weighted([
  [10000, actions((): ActionTemplate[] => [{ TypeText: { CharSet: text } }])],
  [3000, actions((): ActionTemplate[] => [{ TypeText: { CharSet: editing } }])],
  [100, type("\r")],
  [1600, type(...scripts.map(submit)).when(() => screen.current.settled)],
  [400, actions(() => templates(ping(screen.current.next))).when(() => screen.current.settled)],
  [1500, type("\x1b").when(() => screen.current.busy)],
  [20, type(ctrlC).when(() => screen.current.busy)],
  [1, type(quit).when(() => screen.current.settled)],
  [500, actions((): ActionTemplate[] => [{ Resize: { columns: [40, 160], rows: [12, 50] } }])],
]);

export const input = weighted([
  [1, random.when(() => screen.current.pending === null)],
  [1, actions(() => {
    const { pending, busy, marker } = screen.current;
    return templates(pending === "interrupt" && !busy ? marker : poll);
  }).when(() => screen.current.pending !== null)],
]);

import { always, eventually } from "@antithesishq/bombadil";
import { CharSet } from "@antithesishq/bombadil/actions";
import { actions, extract, type ActionTemplate } from "@antithesishq/bombadil/terminal";

const prefix = "\x13";
const focus = prefix + "w";
const close = prefix + "q";
const poll = "\x05";

let step = 0;
let round = 0;
let closedFirst = false;

const panes = extract((state) => {
  if (state.lastAction === null) {
    step = 0;
    round = 0;
  }
  const action = state.lastAction;
  const key = action && "TypeText" in action ? action.TypeText : "";
  if (key && key !== poll) {
    step++;
    if (step === 4) closedFirst = key === focus + close;
  }
  const drafts = [];
  for (let i = 0; i < state.grid.size.rows; i++) {
    for (const cell of state.grid.rowText(i).split("│")) {
      if (cell.includes("left") || cell.includes("right")) drafts.push(cell.trim());
    }
  }
  const first = "left" + round + (step >= 2 ? "A" : "");
  const second = "right" + round + (step >= 3 ? "B" : "");
  const expected = step === 4 ? [closedFirst ? second : first] : [first, second];
  const waiting = step > 0 && (drafts.length !== expected.length || expected.some((text, i) => drafts[i] !== text));
  if (step === 4 && !waiting) {
    step = 0;
    round++;
  }
  return { step, round, waiting, exited: state.exitStatus !== null };
});

export const staysOpen = always(() => !panes.current.exited);
export const draftsStayInTheirPanes = always(() =>
  panes.current.waiting ? eventually(() => !panes.current.waiting).within(3, "seconds") : true,
);

export const input = actions((): ActionTemplate[] => {
  const { step, round, waiting } = panes.current;
  const split = (key: string) => "x\x03left" + round + prefix + key + "right" + round;
  const keys = waiting ? [poll] : [
    [split("v"), split("s")],
    [focus + "A"],
    [focus + "B"],
    [close, focus + close],
  ][step];
  return keys.map((key) => ({ TypeText: { CharSet: CharSet.fromLiterals(key) } }));
});

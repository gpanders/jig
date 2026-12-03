import type { Answer, Dialog } from "../protocol.ts";

export const dialogs: Dialog[] = $state([]);

let send: (id: number, answer: Answer) => void = () => {};

export function onReply(handler: (id: number, answer: Answer) => void) {
  send = handler;
}

export function reply(id: number, answer: Answer) {
  send(id, answer);
}

export function openDialog(dialog: Dialog) {
  if (!dialogs.some((open) => open.id === dialog.id)) dialogs.push(dialog);
}

export function closeDialog(id: number) {
  const index = dialogs.findIndex((open) => open.id === id);
  if (index >= 0) dialogs.splice(index, 1);
}

export function clearDialogs() {
  dialogs.length = 0;
}

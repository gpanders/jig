import type { NoticeKind } from "$protocol";

const INFO_MS = 1500;
const PROBLEM_MS = 4000;

/** The toast that the focused pane shows. */
export const toast = $state<{ current: { kind: NoticeKind; text: string } | null }>({ current: null });

let timer: ReturnType<typeof setTimeout> | undefined;

/** Shows a short message for a limited time. A warning or an error shows longer than info. A later toast replaces it. */
export function showToast(kind: NoticeKind, text: string) {
  toast.current = { kind, text };
  clearTimeout(timer);
  timer = setTimeout(() => (toast.current = null), kind === "info" ? INFO_MS : PROBLEM_MS);
}

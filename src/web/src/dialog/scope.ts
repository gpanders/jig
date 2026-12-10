import { rootId } from "../ids.ts";
import type { Dialog } from "../protocol.ts";

export interface DialogPane {
  id: number;
  agent: string;
  surface?: string | null;
  connection: {
    root: string;
    dialogs: Dialog[];
  };
}

function owner(candidates: readonly DialogPane[], focusedId: number): DialogPane | undefined {
  return candidates.find((candidate) => candidate.id === focusedId) ?? candidates[0];
}

/**
 * Returns the dialogs on `pane.connection` that `pane` owns within its tab.
 * A dialog targeting an agent visible in the tab belongs to that agent's pane;
 * otherwise it falls back to the focused or first pane of the same session in the tab.
 */
export function dialogsForPane(
  pane: DialogPane,
  tabPanes: readonly DialogPane[],
  focusedId: number,
): Dialog[] {
  const open = pane.connection.dialogs;
  if (open.length === 0) return [];
  const sameSession = tabPanes.filter((candidate) => candidate.connection === pane.connection && !candidate.surface);
  if (sameSession.length === 0) return [];
  const fallback = owner(sameSession, focusedId);
  return open.filter((dialog) => {
    const asker = dialog.agent ? rootId(dialog.agent) : "";
    if (asker) {
      const exact = sameSession.filter((candidate) => rootId(candidate.agent) === asker);
      if (exact.length > 0) return owner(exact, focusedId)?.id === pane.id;
    }
    return fallback?.id === pane.id;
  });
}

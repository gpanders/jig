import { spawn } from "node:child_process";

const script = `
  while read -r pid; do groups="$groups -$pid"; done
  [ -z "$groups" ] || kill -s KILL -- $groups
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    rm -rf -- "$1" && exit
    sleep 0.2
  done
  exit 1
`;

/**
 * Removes the directory `root` and stops the owned processes when `run` is
 * called or this process ends, also when it is killed.
 */
export function cleanupOf(root) {
  const guard = spawn("/bin/sh", ["-c", script, "sh", root], {
    detached: true,
    stdio: ["pipe", "ignore", "ignore"],
  });
  guard.stdin.on("error", () => {});
  const ended = new Promise((resolve) => guard.once("exit", resolve));
  return {
    /** Adds `child`, which must be the leader of a process group. */
    own(child) {
      if (child.pid) guard.stdin.write(`${child.pid}\n`);
      return child;
    },
    async run() {
      guard.stdin.end();
      if ((await ended) !== 0) throw new Error(`cannot clean up ${root}`);
    },
  };
}

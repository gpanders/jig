# Version 1 replay

Captured with the fake model at 6d6c1f4c after the callable registry
(080ca50c). The driver loaded only the synthetic init.lua in this directory.
The idle compression delay was 10 seconds. No producer changes are required.

Copy the journal and its matching artifact directory into an isolated session
directory. Use `gzip -dc *.jsonl.gz > 20261231T205726-ab574653.jsonl` in a separate copy for the active records.
Idle compression adds the header's sealed preview. Keep the PNG beside the
journal under the session ID in `artifacts/a1.png`.

## Capture

Copy this directory into a 6d6c1f4c checkout at the same path. Add `"--lua", "/absolute/path/to/init.lua"` after
`"--no-init"` in test/driver/main.zig. For a shorter wait, set
`idle_compress_s` in src/core/core.zig to 10 seconds (default 300).
Run from the repository root.

```sh
d=$(mktemp -d /tmp/jig.XXXXXX)
mkdir "$d/work"
python3 -c 'for i in range(500): print("%04d" % i, "x" * 74)' > "$d/work/large"
driver() { zig build driver -- "$d" "$@"; }
id=$(driver start)
trap 'driver stop' EXIT
prompt() {
    driver send "$(jq -nc --arg agent "$id" --arg text "$1" --argjson attachments "${2:-[]}" \
        '{method:"prompt_send",params:{$agent,$text,$attachments}}')"
    driver settle
}
png=$(base64 < test/fixtures/journal-v1/*/artifacts/a1.png)
prompt '[paste]' "[{\"range\":{\"start\":0,\"end\":7},\"kind\":{\"paste\":\"pasted text\"}},{\"kind\":{\"image\":{\"media_type\":\"image/png\",\"data\":\"$png\"}}}]"
prompt '$ fail'
prompt '$ printf rich'
prompt '$ posts'
prompt '$ stage'
prompt 'wait 1'
prompt 'lua return jig.tools.bash({command="printf rich"})'
driver state
for i in 1 2 3; do
    prompt 'lua local x = assert(jig.tools.read({path="large"})); return #x.content'
done
find "$d/home" -name '*.jsonl' -exec wc -c {} +
```

Wait for the idle timer with the core running. Measure the .jsonl.gz file
before stopping the core. Three reads of the same 40,000 bytes (entries
40, 46, 52) produced a 256,982-byte active journal and a 12,446-byte idle
journal including the earlier prompts. Times, paths and IDs vary.

## Expected replay

- User entry 0 retains the paste range and the 68-byte PNG. Substitute
  `pasted text` once for the model and include one image.
- Entries 5 and 9 show Sample and Rendered body. The model receives
  `partial\nfailed` with an error, then `rich` with the exit status.
  Preserve the hook's numeric details 7. The nested script returns 7
  (entries 34 and 35).
- History contains posts 13, 15, 16 and 17. The UI shows for user and
  for both. The model receives for both and for agent. Keep false and
  42 available to extensions. Exclude user-only and data-only posts
  from script history. Strip post data there.
- Entry 21 offers job 1 with result offer. Entry 23 announces completion.
  The wait result at 28 has status completed and result resumed.
  The Lua script returns the full wait object at 29.

## Legacy writer

At 6d6c1f4c run `mise run test -Dtest-filter="text that is not a session file of this version is refused"`.
The version 2 header must produce UnsupportedVersion. For the append check,
use a disposable copy of an upgraded journal. Record its SHA-256 digest,
run the old binary with `session start --no-init --model fake --session ID`
in the same isolated workspace, then compare the digest after refusal.

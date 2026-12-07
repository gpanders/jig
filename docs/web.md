# Web server

`jig web` serves Jig's protocol over HTTP so that a web page can be a Jig UI. It also serves a web UI. The build bundles a reference UI, which [the web UI example](../examples/web/README.md) describes. Any other web UI can use the same HTTP API.

## Run

```sh
jig web
jig web --port 7419 --token-file ~/.local/state/jig/web-token
jig web -- --model fake --no-session
```

`jig web` listens on `127.0.0.1` and prints a URL with a token. Open the URL to attach to any live core on the machine, resume a saved session, or start a new session. Arguments after `--` go to the cores that `jig web` starts.

To limit `jig web` to one session or core socket, use `--attach`. `jig web` then exits when that core stops:

```sh
jig web --attach <session-id> --port 0
jig web --attach unix:///path/to/sock --port 0
```

- `--port PORT` sets the port. The default is `7419`. `0` picks a free port.
- `--attach TARGET` attaches to a session ID or a core socket (`unix://PATH`). A session without a live core resumes from disk.
- `--jig PATH` sets the `jig` binary that starts cores. The default is the running `jig` executable.
- `--token-file PATH` reads the token from a private (`0600`) file, or writes a new token to it. The URL then stays the same across restarts. `JIG_WEB_TOKEN` also sets the token.
- `--assets-dir DIR` serves the files in `DIR` instead of the bundled UI.

Send `SIGHUP` to `jig web` to restart it in place with the same port and token. Connected pages then reload.

## Serve another web UI

Put the UI's files in a directory and start `jig web --assets-dir DIR`. A request for a path serves the file at that path in `DIR`. A path that ends in `/` serves the `index.html` file in that directory. The file extension sets the content type.

To build Jig without the bundled UI, add `-Dweb-ui=false` to `zig build`. This build does not need Node.js. Without `--assets-dir`, `jig web` then serves only the HTTP API.

## HTTP API

`jig web` accepts only requests with a `Host` of `127.0.0.1:PORT` or `localhost:PORT`. All API requests need the `token` query parameter. Files of the UI do not need it. These checks stop other web pages from sending prompts to an agent.

| Request | Does |
| --- | --- |
| `GET /events` | Streams core messages to one UI client. |
| `POST /rpc` | Sends one protocol request from a UI client to its core. |
| `POST /open` | Makes sure that a core runs a session. |
| `POST /unload` | Stops a proxy-started core for a session. |
| `GET /sessions` | Lists saved and live sessions. |
| `DELETE /sessions` | Permanently removes a saved, inactive session. |
| `GET /search` | Searches saved session transcripts by text. |
| `GET /status` | Gets the state of each live core. |
| `GET /dirs` | Lists local subdirectories matching a path prefix. |
| `POST /reload` | Restarts `jig web` in place with the same port and token. |

### Events

`GET /events?token=TOKEN&session=ID` connects a new UI client to the core of session `ID`. If no core runs the session, `jig web` starts one. The response is a stream of server-sent events. The stream is gzip-compressed when the request accepts gzip.

- `hello` comes first. Its data is `{"client":"CLIENT"}`. Send `CLIENT` with each request to `/rpc`.
- Each message without an event name holds one protocol message from the core: a notification or the response to a request.
- `reload` tells the page that `jig web` is restarting. Reload the page when `/status` answers again.
- `end` tells the page that the core stopped.

The client must attach before the core sends it messages. To skip a round trip, add `attach=PARAMS`, where `PARAMS` is the JSON params of the `attach` request. `jig web` then sends `attach` with ID 1, `subscribe` for the session with ID 2, and `replay` with ID 3. Add `limit=N` to limit the first page of the replay to `N` records. The responses come on the stream.

### Requests

`POST /rpc?token=TOKEN&client=CLIENT` sends the body to the core of client `CLIENT`. The body is one protocol request as JSON. The response is `204 No Content`. The core's response comes on the client's event stream. The response is `409 Conflict` when the client is not connected.

### Sessions

`POST /open?token=TOKEN` with the body `{"session":"ID"}` starts a core for session `ID` if none runs. Use `{"session":"new","cwd":"DIR"}` to start a new session in directory `DIR` (leading `~` expands to `HOME`; omit `cwd` to inherit `jig web`'s working directory). The body `{}` opens the session of the `--attach` core, or else the newest live session. The response is `{"session":"ID"}`, or `{"session":null}` when there is no session to open.

`POST /unload?token=TOKEN` with the body `{"session":"ID"}` stops the core that `jig web` started for session `ID`, ends any browser streams attached to it, releases its lock and socket, and returns `204 No Content`. It returns `409 Conflict` when another Jig process holds the session, or `404 Not Found` when no core is loaded for `ID`.

`GET /dirs?token=TOKEN&path=PREFIX` lists up to 64 subdirectories matching `PREFIX` as a JSON array of absolute paths. A trailing `/` (or `~` or empty `path`) lists the subdirectories inside that directory; otherwise the last component filters by case-insensitive prefix. Hidden directories appear only when the prefix starts with `.`.

`GET /sessions?token=TOKEN&cwd=DIR` lists the saved sessions of directory `DIR`. Add `all=1` to list the sessions of all directories. Each entry has these fields:

- `id`, `cwd`, `project`, `title` and `preview` (`project` is the main checkout of the session's jj repository or git worktree, or `cwd` outside a repository)
- `mtime_ms`: the time of the last change, in milliseconds since the epoch
- `locked`: whether a core holds the session
- `loaded`: whether `jig web` started and manages the core holding the session
- `live`: `working`, `idle`, `blocked`, `error`, or `null` without a live core
- `activity`: the current activity or failure, or `null`
- `older_core`: whether a core that `jig web` cannot reach holds the session

`GET /status?token=TOKEN` returns an object that maps the session ID of each live core to its `live` state and `activity`.

`DELETE /sessions?token=TOKEN&session=ID` removes the saved journal and companion directory for session `ID` and returns `204 No Content`. It returns `409 Conflict` if a live core holds the session, or `404 Not Found` if no saved session matches `ID`.

`GET /search?token=TOKEN&q=QUERY` searches saved session transcripts for all whitespace-separated case-insensitive terms in `QUERY` (across user prompts, assistant replies, titles, events, and tool results). It returns up to 50 matches sorted newest first as `[{"id":"ID","snippet":"..."}]`.


-- Opens the current session in Jig's web UI from the command palette.

local url = nil

local function open_command()
  if jig.platform.os == "macos" then
    return "open"
  end
  return "xdg-open"
end

local launch_script = [[
out=$(mktemp)
err=$(mktemp)
"$1" web --attach "$2" --port 0 >"$out" 2>"$err" </dev/null &
pid=$!
i=0
while [ "$i" -lt 100 ]; do
  line=$(head -n 1 "$out")
  if [ -n "$line" ]; then
    rm -f "$out" "$err"
    printf '%s\n' "$line"
    exit 0
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    cat "$err" >&2
    rm -f "$out" "$err"
    exit 1
  fi
  sleep 0.05
  i=$((i + 1))
done
kill "$pid" 2>/dev/null || true
cat "$err" >&2
rm -f "$out" "$err"
exit 1
]]

jig.action({
  name = "ui.web",
  label = "Open in web UI",
  description = "Launch the local web UI attached to this session and open it in a browser",
  execute = function(ctx)
    local session = ctx.session
    if not session then
      jig.notify("Session ID is not available", "error")
      return
    end
    local program = jig.paths.program
    if not program then
      jig.notify("Jig executable path is not available", "error")
      return
    end

    if not url then
      local res, err = jig.exec({ "sh", "-c", launch_script, "jig-web", program, session })
      if not res then
        jig.notify("Failed to start web UI: " .. err, "error")
        return
      end
      if not res.ok then
        local msg = res.stderr:gsub("%s+$", "")
        jig.notify("Failed to start web UI: " .. (msg ~= "" and msg or ("exit " .. res.code)), "error")
        return
      end
      url = res.stdout:match("^%s*(.-)%s*$")
      if url == "" then
        url = nil
        jig.notify("Web UI returned no URL", "error")
        return
      end
    end

    local opener = open_command()
    local res, err = jig.exec({ opener, url }, { stdout = false, stderr = false })
    if not res or not res.ok then
      local reason = err or ("exit " .. res.code)
      jig.notify("Web UI running at " .. url .. " (" .. opener .. " failed: " .. reason .. ")", "warning")
    end
  end,
})

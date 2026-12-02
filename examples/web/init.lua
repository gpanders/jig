-- Opens the current session in Jig's example web UI from the command palette.

local url = nil

local function open_command()
  if jig.fs.stat("/System/Library/CoreServices/SystemVersion.plist") then
    return "open"
  end
  return "xdg-open"
end

jig.action({
  name = "web",
  label = "Open in web UI",
  description = "Launch the local web UI proxy and open this session in a browser",
  execute = function()
    local sock = jig.paths.socket
    if not sock then
      jig.notify("Core socket is not available", "error")
      return
    end
    local docs = jig.paths.docs
    if not docs then
      jig.notify("Installed examples are not available", "error")
      return
    end
    local script = jig.fs.path.join(docs, "examples", "web", "serve.py")
    if not jig.fs.stat(script) then
      jig.notify("Web UI proxy not found at " .. script, "error")
      return
    end

    if not url then
      local res, err = jig.exec({
        "python3",
        script,
        "--socket",
        sock,
        "--port",
        "0",
        "--background",
      })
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
        jig.notify("Web UI proxy returned no URL", "error")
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

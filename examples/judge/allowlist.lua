local M = {}

local jig_config_dir = jig.paths.config
local jig_data_dir = jig.paths.data
local jig_state_dir = jig.paths.state
local memory_dir = jig_data_dir and jig.fs.path.join(jig_data_dir, "memory") or nil
local temp_dir = jig.fs.path.temp and jig.fs.path.temp() or nil

M.CORE_ALWAYS_ALLOW = {
  read = true,
  status = true,
  display = true,
  skill = true,
  cd = true,
  question = true,
  notify = true,
  lua = true,
  job = true,
  ["job.status"] = true,
  ["job.output"] = true,
  ["job.wait"] = true,
  ["job.stop"] = true,
  agent = true,
  ["agent.spawn"] = true,
  ["agent.message"] = true,
  ["agent.interrupt"] = true,
}

local PURE_READ_BINARIES = {
  grep = true, egrep = true, fgrep = true, ls = true,
  cat = true, head = true, tail = true, wc = true, nl = true,
  cut = true, tr = true, pwd = true, which = true, type = true,
  dirname = true, basename = true, realpath = true, stat = true, file = true,
  du = true, df = true, diff = true, comm = true, jq = true, echo = true,
  printf = true, ["true"] = true, ["false"] = true, test = true, ["["] = true,
  cd = true, sleep = true, uname = true, whoami = true, date = true,
  printenv = true, ps = true, pgrep = true, hostname = true,
}

local TRUSTED_BIN_PREFIXES = {
  "/usr/bin/",
  "/bin/",
  "/usr/local/bin/",
  "/opt/homebrew/bin/",
}

local JJ_SAFE_SUBCMDS = {
  status = true, st = true, log = true, diff = true, show = true, file = true,
  evolog = true, interdiff = true, root = true, version = true,
  commit = true, new = true, describe = true, edit = true,
}

local GIT_READ_SUBCMDS = {
  status = true, log = true, diff = true, show = true, ["rev-parse"] = true,
  ["ls-files"] = true, blame = true, grep = true, describe = true,
  ["cat-file"] = true, ["rev-list"] = true, ["merge-base"] = true,
  shortlog = true, ["for-each-ref"] = true, ["name-rev"] = true, version = true,
}

local MISE_SAFE_TASKS = {
  check = true, test = true, ["test-tsan"] = true, lint = true,
  build = true, fmt = true, ["fmt-check"] = true, bench = true,
}

local PNPM_SAFE_RUNS = {
  check = true, test = true, build = true, lint = true,
  typecheck = true, ["format:check"] = true,
}

local CARGO_SAFE_SUBCMDS = {
  build = true, test = true, check = true, clippy = true, fmt = true,
  metadata = true, version = true,
}

local BAZEL_SAFE_SUBCMDS = {
  build = true, test = true, query = true, aquery = true, cquery = true,
  info = true, version = true,
}

function M.starts_with(s, prefix)
  return type(s) == "string" and s:sub(1, #prefix) == prefix
end

function M.canonical_tool_name(name)
  if type(name) ~= "string" then return "" end
  return (name:gsub("__", "."))
end

function M.norm_path(raw_path, cwd)
  if type(raw_path) ~= "string" or raw_path == "" then return nil end
  local p = jig.fs.path.expand(raw_path)
  if not jig.fs.path.isabsolute(p) then
    if not cwd or cwd == "" then return nil end
    p = jig.fs.path.resolve(cwd, p)
  else
    p = jig.fs.path.resolve(p)
  end
  return p
end

function M.is_inside(path, root)
  if not path or not root or root == "" then return false end
  local r = jig.fs.path.resolve(jig.fs.path.expand(root))
  if path == r then return true end
  if r:sub(-1) ~= "/" then r = r .. "/" end
  return M.starts_with(path, r)
end

function M.path_is_inside(raw_path, root, cwd)
  local norm = M.norm_path(raw_path, cwd)
  return norm ~= nil and M.is_inside(norm, root)
end

function M.has_vcs_segment(path)
  if type(path) ~= "string" then return false end
  return path:find("/%.git/") ~= nil or path:sub(-5) == "/.git"
    or path:find("/%.jj/") ~= nil or path:sub(-4) == "/.jj"
end

function M.utf8_prefix(s, max_bytes)
  if type(s) ~= "string" then return "" end
  if max_bytes <= 0 then return "" end
  if #s <= max_bytes then return s end
  local cut = max_bytes
  while cut > 0 do
    local b = s:byte(cut)
    if b < 0x80 then
      return s:sub(1, cut)
    elseif b >= 0xC0 then
      local seq_len = (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or 2
      if cut + seq_len - 1 <= max_bytes then
        return s:sub(1, cut + seq_len - 1)
      end
      return s:sub(1, cut - 1)
    end
    cut = cut - 1
  end
  return ""
end

function M.utf8_suffix(s, max_bytes)
  if type(s) ~= "string" then return "" end
  if max_bytes <= 0 then return "" end
  if #s <= max_bytes then return s end
  local start = #s - max_bytes + 1
  while start <= #s do
    local b = s:byte(start)
    if b < 0x80 or b >= 0xC0 then
      return s:sub(start)
    end
    start = start + 1
  end
  return ""
end

function M.trim_str(s, limit)
  if type(s) ~= "string" then return "" end
  if #s <= limit then return s end
  local keep = math.max(0, limit - 32)
  local head = M.utf8_prefix(s, keep)
  return head .. "\n... [truncated " .. (#s - #head) .. " bytes]"
end

function M.tail_str(s, limit)
  if type(s) ~= "string" then return "" end
  if #s <= limit then return s end
  local keep = math.max(0, limit - 4)
  return "... " .. M.utf8_suffix(s, keep)
end

function M.redact_preview(s, limit)
  if type(s) ~= "string" then return "" end
  local out = s
  out = out:gsub("Bearer%s+[%w%._%-]+", "Bearer [REDACTED]")
  out = out:gsub("sk%-[%w%-_]+", "sk-[REDACTED]")
  out = out:gsub("gh[pousr]_[%w]+", "gh_[REDACTED]")
  out = out:gsub("glpat%-[%w%-_]+", "glpat-[REDACTED]")
  out = out:gsub("([Tt][Oo][Kk][Ee][Nn]%s*[=:]%s*)['\"]?[%w%._%-]+['\"]?", "%1[REDACTED]")
  out = out:gsub("([Ss][Ee][Cc][Rr][Ee][Tt]%s*[=:]%s*)['\"]?[%w%._%-]+['\"]?", "%1[REDACTED]")
  out = out:gsub("([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]%s*[=:]%s*)['\"]?[^%s'\"]+['\"]?", "%1[REDACTED]")
  return M.trim_str(out, limit or 240)
end

local function check_write_edit(args, cwd)
  if type(args) ~= "table" then return false, "non-table args" end
  local norm = M.norm_path(args.path, cwd)
  if not norm then return false, "unresolved path" end
  if M.has_vcs_segment(norm) then return false, "vcs internal path" end
  if memory_dir and M.is_inside(norm, memory_dir) then return true, "write/edit inside jig memory dir" end
  if (jig_config_dir and M.is_inside(norm, jig_config_dir))
    or (jig_data_dir and M.is_inside(norm, jig_data_dir))
    or (jig_state_dir and M.is_inside(norm, jig_state_dir)) then
    return false, "write/edit inside protected jig directory"
  end
  if cwd and M.is_inside(norm, cwd) then return true, "write/edit inside active cwd" end
  if (temp_dir and M.is_inside(norm, temp_dir))
    or M.starts_with(norm, "/tmp/")
    or M.starts_with(norm, "/private/tmp/")
    or M.starts_with(norm, "/var/folders/") then
    return true, "write/edit inside temp dir"
  end
  return false, "write/edit outside cwd"
end

function M.split_shell_segments(cmd)
  if type(cmd) ~= "string" or not cmd:match("%S") then return nil end
  if cmd:find("%$%(") or cmd:find("`") or cmd:find("<%(") or cmd:find(">%(") or cmd:find("<<") then
    return nil
  end

  local tokens = {}
  local cur = {}
  local i, n = 1, #cmd
  local quote = nil

  local function flush()
    if #cur > 0 then
      table.insert(tokens, table.concat(cur))
      cur = {}
    end
  end

  while i <= n do
    local ch = cmd:sub(i, i)
    if quote == "'" then
      if ch == "'" then
        quote = nil
      else
        table.insert(cur, ch)
      end
      i = i + 1
    elseif quote == '"' then
      if ch == '"' then
        quote = nil
        i = i + 1
      elseif ch == "\\" and i < n then
        table.insert(cur, cmd:sub(i + 1, i + 1))
        i = i + 2
      else
        table.insert(cur, ch)
        i = i + 1
      end
    else
      if ch == "'" or ch == '"' then
        quote = ch
        i = i + 1
      elseif ch == "\\" and i < n then
        local nxt = cmd:sub(i + 1, i + 1)
        if nxt == "\n" then
          i = i + 2
        else
          table.insert(cur, nxt)
          i = i + 2
        end
      elseif ch == "\n" or ch == "\r" then
        flush()
        if #tokens > 0 and tokens[#tokens] ~= ";" then
          table.insert(tokens, ";")
        end
        i = i + 1
      elseif ch == "#" and #cur == 0 and (#tokens == 0 or tokens[#tokens] == ";" or tokens[#tokens] == "&&" or tokens[#tokens] == "||") then
        while i <= n and cmd:sub(i, i) ~= "\n" do
          i = i + 1
        end
      elseif ch:match("%s") then
        flush()
        i = i + 1
      elseif ch == "&" or ch == "|" or ch == ";" or ch == ">" or ch == "<" or ch == "(" or ch == ")" then
        flush()
        local two = cmd:sub(i, i + 1)
        if two == "&&" or two == "||" or two == ">>" or two == ">|" or two == "&>" then
          table.insert(tokens, two)
          i = i + 2
        else
          table.insert(tokens, ch)
          i = i + 1
        end
      else
        table.insert(cur, ch)
        i = i + 1
      end
    end
  end
  if quote ~= nil then return nil end
  flush()

  local segments = {}
  local seg = {}
  local idx = 1
  while idx <= #tokens do
    local tok = tokens[idx]
    if tok == ";" then
      if #seg > 0 then
        table.insert(segments, seg)
        seg = {}
      end
      idx = idx + 1
    elseif tok == "&&" or tok == "||" or tok == "|" then
      if #seg == 0 then return nil end
      table.insert(segments, seg)
      seg = {}
      idx = idx + 1
    elseif tok == "(" or tok == ")" or tok == "&" then
      return nil
    elseif tok == ">" or tok == ">>" or tok == ">|" or tok == "&>" or tok == "<" then
      if tok == ">" and idx + 1 <= #tokens then
        local nxt = tokens[idx + 1]
        if nxt == "/dev/null" then
          if #seg > 0 and (seg[#seg] == "1" or seg[#seg] == "2") then
            table.remove(seg)
          end
          idx = idx + 2
        elseif #seg > 0 and seg[#seg] == "2" and nxt == "&" and idx + 2 <= #tokens and tokens[idx + 2] == "1" then
          table.remove(seg)
          idx = idx + 3
        else
          return nil
        end
      elseif tok == "&>" and idx + 1 <= #tokens and tokens[idx + 1] == "/dev/null" then
        idx = idx + 2
      else
        return nil
      end
    elseif tok:find("[<>]") then
      if tok == "2>/dev/null" or tok == "1>/dev/null" or tok == ">/dev/null" or tok == "&>/dev/null" or tok == "2>&1" then
        idx = idx + 1
      else
        return nil
      end
    else
      table.insert(seg, tok)
      idx = idx + 1
    end
  end
  if #seg > 0 then table.insert(segments, seg) end
  if #segments == 0 then return nil end
  return segments
end

local function has_prefix_outside_cwd(toks, start_idx, cwd)
  local i = start_idx
  while i <= #toks do
    local t = toks[i]
    local val = nil
    if (t == "--prefix" or t == "-p") and i + 1 <= #toks then
      val = toks[i + 1]
    elseif M.starts_with(t, "--prefix=") then
      val = t:sub(10)
    end
    if val ~= nil then
      if val:find("%$") or val:find("~") then return true end
      local norm = M.norm_path(val, cwd)
      if not (norm and cwd and M.is_inside(norm, cwd)) then return true end
    end
    i = i + 1
  end
  return false
end

local function resolve_trusted_cmd(raw)
  if type(raw) ~= "string" or raw == "" then return nil end
  if not raw:find("/", 1, true) then return raw end
  for _, prefix in ipairs(TRUSTED_BIN_PREFIXES) do
    if M.starts_with(raw, prefix) then
      local tail = raw:sub(#prefix + 1)
      if tail ~= "" and not tail:find("/", 1, true) then return tail end
    end
  end
  return nil
end

local function is_safe_segment(toks, cwd)
  local i = 1
  while i <= #toks and toks[i]:match("^[A-Za-z_][A-Za-z0-9_]*=") do
    i = i + 1
  end
  if i > #toks then return false end
  local cmd = resolve_trusted_cmd(toks[i])
  if not cmd then return false end
  local r1 = toks[i + 1]
  local r2 = toks[i + 2]

  if PURE_READ_BINARIES[cmd] then return true end

  if cmd == "rg" then
    for k = i + 1, #toks do
      local t = toks[k]
      if t == "--pre" or M.starts_with(t, "--pre=") then return false end
    end
    return true
  end

  if cmd == "fd" then
    for k = i + 1, #toks do
      local t = toks[k]
      if t == "-x" or t == "-X" or t == "--exec" or t == "--exec-batch"
        or M.starts_with(t, "--exec=") or M.starts_with(t, "--exec-batch=") then
        return false
      end
    end
    return true
  end

  if cmd == "sort" then
    for k = i + 1, #toks do
      local t = toks[k]
      if t == "-o" or t == "--output" or M.starts_with(t, "--output=")
        or t == "--compress-program" or M.starts_with(t, "--compress-program=")
        or (M.starts_with(t, "-") and not M.starts_with(t, "--") and t:find("o", 2, true)) then
        return false
      end
    end
    return true
  end

  if cmd == "uniq" then
    local positionals = 0
    local after_dd = false
    local k = i + 1
    while k <= #toks do
      local t = toks[k]
      if not after_dd and t == "--" then
        after_dd = true
      elseif not after_dd and (t == "-f" or t == "-s" or t == "-w" or t == "--skip-fields" or t == "--skip-chars" or t == "--check-chars") then
        k = k + 1
      elseif not after_dd and M.starts_with(t, "-") and #t > 1 then
      else
        positionals = positionals + 1
        if positionals > 1 then return false end
      end
      k = k + 1
    end
    return true
  end

  if cmd == "set" then
    if i >= #toks then return false end
    for k = i + 1, #toks do
      local t = toks[k]
      if not (t == "-e" or t == "-u" or t == "-x" or t == "-eu" or t == "-euo" or t == "-eo" or t == "-o" or t == "pipefail") then
        return false
      end
    end
    return true
  end

  if cmd == "export" then
    if i >= #toks then return false end
    for k = i + 1, #toks do
      if not toks[k]:match("^[A-Za-z_][A-Za-z0-9_]*=") then
        return false
      end
    end
    return true
  end

  if cmd == "sed" then
    for k = i + 1, #toks do
      local t = toks[k]
      if t == "--in-place" or M.starts_with(t, "--in-place=")
        or t == "-f" or t == "--file" or M.starts_with(t, "--file=")
        or (M.starts_with(t, "-") and not M.starts_with(t, "--") and t:match("^%-[a-zA-Z]*[if]")) then
        return false
      end
      local expr = t:match("^%-%-expression=(.*)$") or t
      if expr:match("^[0-9$,/!%s;]*[we]%s")
        or expr:match("[;\n%s][we]%s")
        or expr:match("[;\n%s]e$")
        or expr == "e"
        or expr:match("s([^%w%s])[^%z]*%1[^%z]*%1[a-zA-Z0-9]*[we]") then
        return false
      end
    end
    return true
  end

  if cmd == "awk" then
    for k = i + 1, #toks do
      local t = toks[k]
      if t:find("system%(") or t:find("getline", 1, true) or t:find(">", 1, true) or t:find("|", 1, true) then
        return false
      end
    end
    return true
  end

  if cmd == "find" then
    local bad = {
      ["-delete"] = true, ["-exec"] = true, ["-execdir"] = true,
      ["-ok"] = true, ["-okdir"] = true, ["-fprint"] = true, ["-fprintf"] = true,
    }
    for k = i + 1, #toks do
      if bad[toks[k]] then return false end
    end
    return true
  end

  if cmd == "jj" then
    for k = i + 1, #toks do
      if toks[k] == "--ignore-immutable" then return false end
    end
    local j = i + 1
    while j <= #toks and M.starts_with(toks[j], "-") do
      local f = toks[j]
      if f == "-R" or f == "--repository" or f == "--at-operation" or f == "--at-op" or f == "--color" then
        j = j + 2
      elseif M.starts_with(f, "--repository=") or M.starts_with(f, "--at-operation=")
        or M.starts_with(f, "--at-op=") or M.starts_with(f, "--color=")
        or f == "--ignore-working-copy" or f == "--no-pager" or f == "--quiet" or f == "-q" or f == "--debug" then
        j = j + 1
      else
        return false
      end
    end
    local sub = toks[j]
    local sub2 = toks[j + 1]
    if not sub then return true end
    if JJ_SAFE_SUBCMDS[sub] then return true end
    if sub == "git" and sub2 == "fetch" then return true end
    if sub == "bookmark" and (sub2 == "list" or sub2 == "l") then return true end
    if sub == "op" and (sub2 == "log" or sub2 == "show") then return true end
    if sub == "workspace" and (sub2 == "list" or sub2 == "root") then return true end
    return false
  end

  if cmd == "git" then
    local j = i + 1
    while j <= #toks and M.starts_with(toks[j], "-") do
      local f = toks[j]
      if f == "-C" or f == "--git-dir" then
        j = j + 2
      elseif f == "--no-pager" or f == "-P" or f == "--paginate" then
        j = j + 1
      else
        return false
      end
    end
    if j > #toks then return false end
    local sub = toks[j]
    if GIT_READ_SUBCMDS[sub] then return true end
    if sub == "branch" then
      local bad = {
        ["-d"] = true, ["-D"] = true, ["-m"] = true, ["-M"] = true,
        ["-c"] = true, ["-C"] = true, ["-f"] = true,
        ["--delete"] = true, ["--move"] = true, ["--copy"] = true,
      }
      for k = j + 1, #toks do
        if bad[toks[k]] or not M.starts_with(toks[k], "-") then return false end
      end
      return true
    end
    if sub == "remote" then
      local nxt = toks[j + 1]
      return nxt == nil or nxt == "-v" or nxt == "--verbose" or nxt == "show" or nxt == "get-url"
    end
    return false
  end

  if cmd == "zig" or cmd == "bs" then
    if r1 == "build" or r1 == "test" or r1 == "fmt" or r1 == "version" or r1 == "env" then
      return not has_prefix_outside_cwd(toks, i + 2, cwd)
    end
    return false
  end

  if cmd == "mise" then
    return r1 == "run" and r2 ~= nil and (MISE_SAFE_TASKS[r2] == true or r2 == "ws:list")
  end

  if cmd == "bazelisk" or cmd == "bazel" then
    return r1 ~= nil and BAZEL_SAFE_SUBCMDS[r1] == true
  end

  if cmd == "cargo" then
    return r1 ~= nil and CARGO_SAFE_SUBCMDS[r1] == true
  end

  if cmd == "pnpm" then
    local j = i + 1
    while j <= #toks and (toks[j] == "--dir" or toks[j] == "-C") do
      if j + 1 > #toks then return false end
      if not M.is_inside(M.norm_path(toks[j + 1], cwd), cwd) then return false end
      j = j + 2
    end
    if j > #toks then return false end
    if PNPM_SAFE_RUNS[toks[j]] then return true end
    if toks[j] == "run" and toks[j + 1] and PNPM_SAFE_RUNS[toks[j + 1]] then return true end
    return false
  end

  if cmd == "gh" then
    if (r1 == "pr" or r1 == "issue" or r1 == "run") and (r2 == "view" or r2 == "list" or r2 == "checks" or r2 == "diff" or r2 == "status") then
      return true
    end
    if r1 == "search" then return true end
    if r1 == "repo" and r2 == "view" then return true end
    if r1 == "api" then
      local wflags = { "-X", "--method", "-f", "--raw-field", "-F", "--field", "--input" }
      for k = i + 2, #toks do
        local t = toks[k]
        for _, wf in ipairs(wflags) do
          if t == wf or M.starts_with(t, wf .. "=") then return false end
        end
      end
      return true
    end
    return false
  end

  if cmd == "glab" then
    if r1 == "mr" and (r2 == "view" or r2 == "list" or r2 == "diff") then return true end
    if r1 == "ci" and (r2 == "trace" or r2 == "view" or r2 == "list" or r2 == "status") then return true end
    if r1 == "api" then
      local wflags = { "-X", "--method", "-f", "--raw-field", "-F", "--field", "--input" }
      for k = i + 2, #toks do
        local t = toks[k]
        for _, wf in ipairs(wflags) do
          if t == wf or M.starts_with(t, wf .. "=") then return false end
        end
      end
      return true
    end
    return false
  end

  if cmd == "wrangler" then
    if r1 == "deploy" then
      for k = i + 2, #toks do
        if toks[k] == "--dry-run" then return true end
      end
      return false
    end
    return r1 == "types" or r1 == "--version" or r1 == "whoami"
  end

  return false
end

function M.is_safe_bash(command, cwd, extra_segment_fn)
  local segs = M.split_shell_segments(command)
  if not segs then return false, "complex/multiline/redirected bash" end
  for _, seg in ipairs(segs) do
    local ok = is_safe_segment(seg, cwd)
    if not ok and type(extra_segment_fn) == "function" then
      ok = extra_segment_fn(seg, cwd) == true
    end
    if not ok then
      return false, "unallowed bash segment: " .. tostring(seg[1])
    end
  end
  return true, "all bash segments match safe rules"
end

function M.check(name, args, cwd)
  local canonical = M.canonical_tool_name(name)
  if M.CORE_ALWAYS_ALLOW[canonical] then
    return true, "always-allow core tool: " .. canonical
  end
  if canonical == "write" or canonical == "edit" then
    return check_write_edit(args, cwd)
  end
  if canonical == "bash" then
    if type(args) ~= "table" then return false, "non-table bash args" end
    return M.is_safe_bash(args.command, cwd)
  end
  return false, "fallback to LLM judge: " .. canonical
end

return M

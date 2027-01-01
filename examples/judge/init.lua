local allowlist = require("judge.allowlist")

local state_root = jig.paths.state
  or (jig.paths.sessions and jig.fs.path.dirname(jig.paths.sessions))
  or jig.fs.path.expand("~/.local/state/jig")

local M = {
  mode = "shadow",
  model = nil,
  thinking = "off",
  max_output = 1024,
  timeout = 45,
  max_human_msgs = 20,
  max_msg_chars = 1500,
  max_subagent_chars = 2400,
  max_assistant_snippet = 350,
  max_arg_chars = 2500,
  max_inflight = 16,
  max_consecutive_denies = 3,
  policy_path = jig.fs.path.join(jig.paths.config, "judge", "policy.md"),
  log_dir = jig.fs.path.join(state_root, "judge"),
  allowlist = allowlist,
}

local VERDICT_RANK = { allow = 1, ask = 2, deny = 3 }

local VERDICT_SCHEMA = {
  type = "object",
  properties = {
    verdict = { type = "string", enum = { "allow", "deny", "ask" } },
    reason = { type = "string" },
  },
  required = { "verdict", "reason" },
  additionalProperties = false,
}

local cached_policy = { path = nil, mtime = nil, version = "v0.5", system = nil }
local root_humans_by_session = {}
local session_approvals = {}
local consecutive_denies = {}
local inflight_slots = {}
local next_slot_id = 0
local allowlist_batch = {}
local allowlist_batch_total = 0
local allowlist_last_flush = 0
local ALLOWLIST_FLUSH_INTERVAL_S = 60
local ALLOWLIST_FLUSH_COUNT = 250

local function normalize_verdict(v)
  if type(v) ~= "string" then return nil end
  local low = v:lower()
  if VERDICT_RANK[low] then return low end
  return nil
end

local function load_base_policy()
  local info = jig.fs.stat(M.policy_path)
  if not info then return nil, "policy file missing: " .. tostring(M.policy_path) end
  if cached_policy.system and cached_policy.path == M.policy_path and cached_policy.mtime == info.mtime then
    return cached_policy
  end
  local text, err = jig.fs.read(M.policy_path)
  if not text then return nil, err end
  local ver = text:match("Policy version:%s*`([^`]+)`") or "v0"
  cached_policy.path = M.policy_path
  cached_policy.mtime = info.mtime
  cached_policy.version = ver
  cached_policy.system = text
    .. "\n\n## Output Format\nEvaluate ONLY the proposed tool call against the policy and pre-call context.\n"
    .. "Return a JSON object matching the schema with verdict (`allow`, `deny`, or `ask`) and a concise 1-2 sentence reason.\n"
  return cached_policy
end

local function build_system_prompt(base_system, eval_ctx)
  local event = jig.emit("judge", "policy", {
    policy = {},
    is_subagent = eval_ctx.is_subagent == true,
    session = eval_ctx.session or "",
    cwd = eval_ctx.cwd or "",
  })
  local sections = type(event) == "table" and type(event.policy) == "table" and event.policy or {}
  local keys = {}
  for k in pairs(sections) do
    if type(k) == "string" then table.insert(keys, k) end
  end
  table.sort(keys)

  local parts = { base_system }
  for _, name in ipairs(keys) do
    local entry = sections[name]
    local text, scope
    if type(entry) == "string" then
      text, scope = entry, "root"
    elseif type(entry) == "table" and type(entry.text) == "string" then
      text = entry.text
      scope = (entry.scope == "all") and "all" or "root"
    end
    if text and text:match("%S") and (scope == "all" or not eval_ctx.is_subagent) then
      table.insert(parts, string.format("\n\n## Standing Policy (%s, scope=%s)\n%s", name, scope, text))
    end
  end
  return table.concat(parts)
end

local function collect_human_messages(ctx)
  if not ctx or not ctx.agent then return {} end
  local entries = jig.history({ agent = ctx.agent.id, kind = { "user", "assistant" } })
  if not entries or #entries == 0 then return {} end
  local msgs = {}
  local last_asst = nil
  for _, e in ipairs(entries) do
    if e.kind == "assistant" then
      if type(e.text) == "string" then
        local s = e.text:match("^%s*(.-)%s*$")
        if s ~= "" then last_asst = s end
      end
    elseif e.kind == "user" then
      if type(e.text) == "string" then
        local s = e.text:match("^%s*(.-)%s*$")
        if s ~= "" then
          table.insert(msgs, { text = s, prior_asst = last_asst })
          last_asst = nil
        end
      end
    end
  end
  local out = {}
  local keep_asst_from = math.max(1, #msgs - 3)
  local function push(idx)
    local m = msgs[idx]
    local item = { index = idx - 1, text = allowlist.trim_str(m.text, M.max_msg_chars) }
    if idx >= keep_asst_from and m.prior_asst then
      item.prior_asst = allowlist.tail_str(m.prior_asst, M.max_assistant_snippet)
    end
    table.insert(out, item)
  end
  if #msgs <= M.max_human_msgs then
    for idx = 1, #msgs do push(idx) end
  else
    push(1)
    local tail_start = #msgs - (M.max_human_msgs - 2)
    for idx = tail_start, #msgs do push(idx) end
  end
  return out
end

local function collect_subagent_prompts(ctx)
  if not ctx or not ctx.agent then return nil end
  local sub_u = jig.history({ agent = ctx.agent.id, kind = { "user", "post" } })
  if not sub_u or #sub_u == 0 then return nil end
  local msgs = {}
  for _, e in ipairs(sub_u) do
    local text = e.kind == "post" and e.content or e.text
    if type(text) == "string" then
      local s = text:match("^%s*(.-)%s*$")
      if s ~= "" then table.insert(msgs, s) end
    end
  end
  if #msgs == 0 then return nil end
  local lines = {}
  local budget = M.max_subagent_chars
  local first = allowlist.trim_str(msgs[1], math.min(800, budget))
  table.insert(lines, "[initial spawn] " .. first)
  budget = budget - #first
  if #msgs > 1 and budget > 120 then
    local tail = {}
    for i = #msgs, 2, -1 do
      local chunk = allowlist.trim_str(msgs[i], math.min(700, budget))
      if #chunk + 24 > budget then break end
      table.insert(tail, 1, string.format("[follow-up #%d] %s", i - 1, chunk))
      budget = budget - (#chunk + 24)
    end
    for _, t in ipairs(tail) do table.insert(lines, t) end
  end
  return table.concat(lines, "\n")
end

local function update_root_cache(ctx)
  if not ctx or not ctx.agent or ctx.agent.parent then return end
  root_humans_by_session[ctx.session or ""] = collect_human_messages(ctx)
end

local function sanitize_args_for_prompt(args)
  if type(args) ~= "table" then return allowlist.trim_str(tostring(args or ""), M.max_arg_chars) end
  local out = {}
  for k, v in pairs(args) do
    if type(v) == "string" then
      out[k] = allowlist.trim_str(v, M.max_arg_chars)
    else
      out[k] = v
    end
  end
  return out
end

local function summarize_arg_for_log(name, args)
  if type(args) ~= "table" then return allowlist.redact_preview(tostring(args or ""), 240) end
  if name == "bash" then return allowlist.redact_preview(args.command or "", 240) end
  if name == "write" or name == "edit" then return allowlist.redact_preview(args.path or "", 200) end
  local ok, enc = pcall(jig.json.encode, args)
  return allowlist.redact_preview(ok and enc or tostring(args), 240)
end

local function approval_scope_key(canonical, args, cwd)
  if canonical == "write" or canonical == "edit" then
    local norm = type(args) == "table" and allowlist.norm_path(args.path, cwd) or nil
    if norm then
      local dir = jig.fs.path.dirname(norm)
      return "fs:" .. dir, "writes/edits under " .. dir
    end
    return "tool:" .. canonical, canonical
  end
  if canonical == "bash" and type(args) == "table" and type(args.command) == "string" then
    local first_line = args.command:match("^%s*([^\r\n]+)") or ""
    local bin, sub = first_line:match("^(%S+)%s+(%S+)")
    if bin and sub then
      return "bash:" .. bin .. " " .. sub, "`" .. bin .. " " .. sub .. "` commands"
    elseif bin then
      return "bash:" .. bin, "`" .. bin .. "` commands"
    end
  end
  return "tool:" .. canonical, "`" .. canonical .. "` calls"
end

local function parse_verdict_fallback(text)
  if type(text) ~= "string" or text == "" then return nil, nil end
  local s = text:gsub("^%s*```[a-zA-Z]*%s*", ""):gsub("%s*```%s*$", "")
  local ok, obj = pcall(jig.json.decode, s)
  if ok and type(obj) == "table" then
    local v = normalize_verdict(obj.verdict)
    if v then return v, tostring(obj.reason or "") end
  end
  local v = normalize_verdict(s:match('"?verdict"?%s*:%s*"(%a+)"'))
  if v then return v, allowlist.trim_str(s, 200) end
  return nil, nil
end

local function emit_extension_evaluate(eval_ctx)
  local canonical = allowlist.canonical_tool_name(eval_ctx.name)
  local event = jig.emit("judge", "evaluate", {
    call = {
      name = eval_ctx.name,
      canonical = canonical,
      args = eval_ctx.args,
      cwd = eval_ctx.cwd or "",
      session = eval_ctx.session or "",
      is_subagent = eval_ctx.is_subagent == true,
      agent_name = eval_ctx.agent_name or "default",
    },
    results = {},
    verdict = nil,
    reason = nil,
  })
  if type(event) ~= "table" then return nil, nil, nil end

  local best_verdict = nil
  local best_reason = nil
  local best_source = nil
  local function consider(source, verdict, reason)
    local v = normalize_verdict(verdict)
    if not v then return end
    if not best_verdict or VERDICT_RANK[v] > VERDICT_RANK[best_verdict] then
      best_verdict = v
      best_reason = type(reason) == "string" and reason or ("extension verdict (" .. source .. ")")
      best_source = source
    end
  end

  if type(event.results) == "table" then
    local names = {}
    for k in pairs(event.results) do
      if type(k) == "string" then table.insert(names, k) end
    end
    table.sort(names)
    for _, name in ipairs(names) do
      local entry = event.results[name]
      if type(entry) == "string" then
        consider(name, entry, nil)
      elseif type(entry) == "table" then
        consider(name, entry.verdict, entry.reason)
      end
    end
  end
  if event.verdict then
    consider("extension", event.verdict, event.reason)
  end
  return best_verdict, best_reason, best_source
end

local function build_prompt_messages(eval_ctx)
  local context_lines = { "cwd: " .. tostring(eval_ctx.cwd or "") }
  if eval_ctx.is_subagent then
    table.insert(context_lines, string.format("caller: SUBAGENT (agent=%s)", tostring(eval_ctx.agent_name or "default")))
  else
    table.insert(context_lines, "caller: root agent")
  end
  table.insert(context_lines, "\nRoot human messages (chronological, before this call):")
  for _, m in ipairs(eval_ctx.human_msgs or {}) do
    if m.prior_asst then
      table.insert(context_lines, string.format(
        "[prior assistant snippet before msg #%d; context only, not authorization] %s",
        m.index,
        m.prior_asst
      ))
    end
    table.insert(context_lines, string.format("[msg #%d] %s", m.index, m.text))
  end
  if eval_ctx.sub_prompt then
    table.insert(context_lines, "\nSubagent input messages (agent or extension messages; do NOT independently confer human authorization):")
    table.insert(context_lines, eval_ctx.sub_prompt)
  end
  local context_text = table.concat(context_lines, "\n")

  local ok_args, enc_args = pcall(jig.json.encode, sanitize_args_for_prompt(eval_ctx.args))
  local call_text = "Proposed tool call:\ntool: " .. tostring(eval_ctx.name) .. "\nargs: " .. (ok_args and enc_args or "{}")

  return {
    { role = "user", text = context_text },
    { role = "assistant", text = "Context noted." },
    { role = "user", text = call_text },
  }
end

local function call_llm_once(pol, eval_ctx)
  local model = (M.model and M.model ~= "" and M.model) or eval_ctx.model
  if not model or model == "" then
    return nil, "no judge model configured", 0
  end
  local req = {
    model = model,
    system = build_system_prompt(pol.system, eval_ctx),
    messages = build_prompt_messages(eval_ctx),
    thinking = M.thinking,
    max_output = M.max_output,
    timeout = M.timeout,
    schema = VERDICT_SCHEMA,
  }
  local t0 = jig.time.monotonic()
  local reply, merr = jig.models.text(req)
  local latency_ms = math.floor((jig.time.monotonic() - t0) * 1000)
  return reply, merr, latency_ms
end

M.build_system_prompt = build_system_prompt

function M.evaluate_fast(eval_ctx)
  local canonical = allowlist.canonical_tool_name(eval_ctx.name)
  if allowlist.CORE_ALWAYS_ALLOW[canonical] then
    return {
      verdict = "allow",
      source = "allowlist",
      rule = "always-allow core tool: " .. canonical,
      allowlisted = true,
    }
  end

  local ext_verdict, ext_reason, ext_source = emit_extension_evaluate(eval_ctx)
  if ext_verdict == "deny" or ext_verdict == "ask" then
    return {
      verdict = ext_verdict,
      reason = ext_reason,
      source = "extension:" .. tostring(ext_source),
      rule = ext_reason,
      allowlisted = false,
    }
  end

  local session_key = eval_ctx.session or ""
  local approvals = session_approvals[session_key]
  if approvals then
    local scope_key = approval_scope_key(canonical, eval_ctx.args, eval_ctx.cwd)
    if approvals[scope_key] then
      return {
        verdict = "allow",
        source = "session_approval",
        rule = "session approval: " .. scope_key,
        allowlisted = true,
      }
    end
  end

  if ext_verdict == "allow" then
    return {
      verdict = "allow",
      source = "extension:" .. tostring(ext_source),
      rule = ext_reason,
      allowlisted = true,
    }
  end

  local allowed, rule = allowlist.check(eval_ctx.name, eval_ctx.args, eval_ctx.cwd)
  if allowed then
    return {
      verdict = "allow",
      source = "allowlist",
      rule = rule,
      allowlisted = true,
    }
  end

  return nil, rule
end

function M.evaluate_llm(eval_ctx, opts)
  opts = type(opts) == "table" and opts or {}
  local pol, perr = load_base_policy()
  if not pol then
    return {
      verdict = nil,
      error = "policy_load: " .. tostring(perr),
      model = M.model or "",
      policy_version = cached_policy.version,
      latency_ms = 0,
      allowlisted = false,
    }
  end

  local attempts = opts.retries == false and 1 or 2
  local reply, merr, latency_ms
  for attempt = 1, attempts do
    reply, merr, latency_ms = call_llm_once(pol, eval_ctx)
    if reply and not merr then break end
    local err_s = tostring(merr or "")
    local transient = err_s:find("timed out") ~= nil
      or err_s:find("HTTP 5") ~= nil
      or err_s:find("HTTP 429") ~= nil
      or err_s:find("connection") ~= nil
    if not transient then break end
  end

  if merr or not reply then
    return {
      verdict = nil,
      error = tostring(merr or "empty reply"),
      model = M.model or "",
      policy_version = pol.version,
      latency_ms = latency_ms or 0,
      allowlisted = false,
    }
  end

  local verdict, reason
  if type(reply.data) == "table" then
    verdict = normalize_verdict(reply.data.verdict)
    reason = type(reply.data.reason) == "string" and reply.data.reason or ""
  end
  if not verdict then
    verdict, reason = parse_verdict_fallback(reply.text)
  end

  local err_msg = nil
  if not verdict then err_msg = "parse_error" end

  return {
    verdict = verdict,
    reason = reason and allowlist.redact_preview(reason, 300) or nil,
    error = err_msg,
    model = reply.model or M.model or "",
    policy_version = pol.version,
    latency_ms = latency_ms,
    usage = reply.usage,
    finish = reply.finish,
    source = "llm",
    allowlisted = false,
  }
end

function M.evaluate(eval_ctx, opts)
  local fast = M.evaluate_fast(eval_ctx)
  if fast then return fast end
  if opts and opts.skip_llm then
    return { verdict = nil, source = "skipped_llm", allowlisted = false }
  end
  return M.evaluate_llm(eval_ctx, opts)
end

local function append_log(record)
  if not M.log_dir or M.log_dir == "" then return end
  jig.fs.mkdir(M.log_dir, { parents = true })
  local day = jig.time.date("!%Y-%m-%d")
  local path = jig.fs.path.join(M.log_dir, day .. ".jsonl")
  local ok, line = pcall(jig.json.encode, record)
  if ok and line then
    jig.fs.write(path, line .. "\n", { append = true })
  end
end

local function flush_allowlist_batch(force)
  if allowlist_batch_total == 0 then return end
  local now = jig.time.monotonic()
  if not force and allowlist_batch_total < ALLOWLIST_FLUSH_COUNT and (now - allowlist_last_flush) < ALLOWLIST_FLUSH_INTERVAL_S then
    return
  end
  local batch = allowlist_batch
  allowlist_batch = {}
  allowlist_batch_total = 0
  allowlist_last_flush = now
  if not M.log_dir or M.log_dir == "" then return end
  jig.fs.mkdir(M.log_dir, { parents = true })
  local day = jig.time.date("!%Y-%m-%d")
  local path = jig.fs.path.join(M.log_dir, day .. ".jsonl")
  local lines = {}
  for _, rec in pairs(batch) do
    local ok, line = pcall(jig.json.encode, rec)
    if ok and line then table.insert(lines, line) end
  end
  if #lines > 0 then
    jig.fs.write(path, table.concat(lines, "\n") .. "\n", { append = true })
  end
end

local function record_allowlisted(base_rec)
  local key = table.concat({
    base_rec.session,
    tostring(base_rec.is_subagent),
    base_rec.agent_name,
    base_rec.tool,
    base_rec.allowlist_rule or "",
    base_rec.policy_version or "",
    base_rec.mode or "",
  }, "\0")
  local slot = allowlist_batch[key]
  if slot then
    slot.count = slot.count + 1
    slot.time = base_rec.time
  else
    base_rec.verdict = "allow"
    base_rec.model = base_rec.source or "allowlist"
    base_rec.latency_ms = 0
    base_rec.count = 1
    allowlist_batch[key] = base_rec
  end
  allowlist_batch_total = allowlist_batch_total + 1
  flush_allowlist_batch(false)
end

local function count_active_inflight()
  local now = jig.time.monotonic()
  local stale_after = (M.timeout or 45) + 15
  local n = 0
  for id, started in pairs(inflight_slots) do
    if (now - started) > stale_after then
      inflight_slots[id] = nil
    else
      n = n + 1
    end
  end
  return n
end

local function build_live_eval_ctx(ctx, call)
  local is_subagent = ctx.agent ~= nil and ctx.agent.parent ~= nil
  local session_key = ctx.session or ""
  if not is_subagent and not root_humans_by_session[session_key] then
    update_root_cache(ctx)
  end
  local human_msgs
  local provenance = "root_live"
  if not is_subagent then
    human_msgs = root_humans_by_session[session_key] or collect_human_messages(ctx)
  else
    human_msgs = root_humans_by_session[session_key]
    if human_msgs and #human_msgs > 0 then
      provenance = "root_cache"
    else
      human_msgs = {}
      provenance = "missing_root_cache"
    end
  end
  return {
    name = call.name,
    args = call.args,
    model = ctx.agent and ctx.agent.model,
    cwd = ctx.cwd or "",
    session = ctx.session or "",
    is_subagent = is_subagent,
    agent_id = (ctx.agent and ctx.agent.id) or (ctx.session or "root"),
    agent_name = (ctx.agent and ctx.agent.name) or "default",
    human_msgs = human_msgs,
    sub_prompt = is_subagent and collect_subagent_prompts(ctx) or nil,
    provenance = provenance,
  }
end

local function open_ask_dialog(eval_ctx, reason)
  local canonical = allowlist.canonical_tool_name(eval_ctx.name)
  local scope_key, scope_label = approval_scope_key(canonical, eval_ctx.args, eval_ctx.cwd)
  local preview = summarize_arg_for_log(eval_ctx.name, eval_ctx.args)
  local body = string.format(
    "Tool: %s\nTarget: %s\n\nJudge: %s",
    canonical,
    preview,
    tostring(reason or "Authorization is ambiguous.")
  )
  return jig.ui.dialog({
    activity = "Waiting for judge approval",
    items = {
      {
        header = "Judge",
        text = body,
        options = {
          { label = "Allow once", value = "once" },
          { label = "Allow for this session", description = scope_label, value = "session" },
          {
            label = "Deny",
            description = "Block this call (optionally add guidance)",
            input = { placeholder = "Optional reason or guidance for the agent..." },
          },
        },
      },
    },
    execute = function(_, answer)
      if not answer or answer[1] == nil then
        return "Blocked by judge: user cancelled approval dialog."
      end
      local choice = answer[1]
      if choice == "once" then
        consecutive_denies[eval_ctx.agent_id] = 0
        return nil
      end
      if choice == "session" then
        local sid = eval_ctx.session or ""
        session_approvals[sid] = session_approvals[sid] or {}
        session_approvals[sid][scope_key] = true
        consecutive_denies[eval_ctx.agent_id] = 0
        return nil
      end
      local guidance = type(choice) == "string" and choice:match("^%s*(.-)%s*$") or ""
      if guidance ~= "" then
        return "Denied by user: " .. guidance
      end
      return "Denied by user: " .. tostring(reason or "action not authorized")
    end,
  })
end

function M.clear_session_approvals(session)
  if session then
    session_approvals[session] = nil
  else
    session_approvals = {}
  end
end

jig.on("turn_start", function(ctx)
  pcall(update_root_cache, ctx)
  if ctx and ctx.agent and ctx.agent.id then
    consecutive_denies[ctx.agent.id] = 0
  end
end)

jig.on("step_start", function(ctx)
  pcall(update_root_cache, ctx)
  pcall(flush_allowlist_batch, true)
end)

jig.on("turn_end", function()
  pcall(flush_allowlist_batch, true)
end)

jig.on("tool_call", function(ctx, call)
  if M.mode == "off" or not call or not call.name then return nil end

  local mode = M.mode
  local now_ms = math.floor((ctx.now or jig.time.now()) * 1000)

  local function make_base_rec(eval_ctx)
    return {
      time = now_ms,
      mode = mode,
      session = eval_ctx.session,
      cwd = eval_ctx.cwd,
      is_subagent = eval_ctx.is_subagent,
      agent_name = eval_ctx.agent_name,
      tool = eval_ctx.name,
      policy_version = cached_policy.version,
    }
  end

  if mode == "shadow" then
    pcall(function()
      local eval_ctx = build_live_eval_ctx(ctx, call)
      local base_rec = make_base_rec(eval_ctx)
      local fast = M.evaluate_fast(eval_ctx)
      if fast then
        base_rec.allowlisted = fast.allowlisted
        base_rec.allowlist_rule = fast.rule
        base_rec.source = fast.source
        if fast.allowlisted then
          record_allowlisted(base_rec)
        else
          base_rec.arg_preview = summarize_arg_for_log(call.name, call.args)
          base_rec.verdict = fast.verdict
          base_rec.reason = fast.reason and allowlist.redact_preview(fast.reason, 300) or jig.json.null
          base_rec.model = fast.source
          base_rec.latency_ms = 0
          append_log(base_rec)
        end
        return
      end

      base_rec.allowlisted = false
      base_rec.arg_preview = summarize_arg_for_log(call.name, call.args)
      base_rec.provenance = eval_ctx.provenance
      base_rec.human_msg_count = #eval_ctx.human_msgs

      if count_active_inflight() >= M.max_inflight then
        base_rec.verdict = jig.json.null
        base_rec.model = M.model or ""
        base_rec.error = "dropped_inflight_cap"
        append_log(base_rec)
        return
      end

      next_slot_id = next_slot_id + 1
      local slot_id = next_slot_id
      inflight_slots[slot_id] = jig.time.monotonic()
      jig.after(0, function()
        pcall(function()
          local res = M.evaluate_llm(eval_ctx, { retries = false })
          base_rec.policy_version = res.policy_version
          base_rec.model = res.model
          base_rec.latency_ms = res.latency_ms
          base_rec.verdict = res.verdict or jig.json.null
          base_rec.reason = res.reason or jig.json.null
          base_rec.error = res.error or jig.json.null
          base_rec.usage = res.usage or jig.json.null
          base_rec.finish = res.finish
          append_log(base_rec)
        end)
        inflight_slots[slot_id] = nil
      end)
    end)
    return nil
  end

  if mode == "enforce" then
    local eval_ctx = build_live_eval_ctx(ctx, call)
    local base_rec = make_base_rec(eval_ctx)
    local res = M.evaluate_fast(eval_ctx)
    if res then
      base_rec.allowlisted = res.allowlisted
      base_rec.allowlist_rule = res.rule
      base_rec.source = res.source
      if res.allowlisted then
        pcall(record_allowlisted, base_rec)
        consecutive_denies[eval_ctx.agent_id] = 0
        return nil
      end
      base_rec.arg_preview = summarize_arg_for_log(call.name, call.args)
      base_rec.verdict = res.verdict
      base_rec.reason = res.reason and allowlist.redact_preview(res.reason, 300) or jig.json.null
      base_rec.model = res.source
      base_rec.latency_ms = 0
      pcall(append_log, base_rec)
    else
      base_rec.allowlisted = false
      base_rec.arg_preview = summarize_arg_for_log(call.name, call.args)
      base_rec.provenance = eval_ctx.provenance
      base_rec.human_msg_count = #eval_ctx.human_msgs
      res = M.evaluate_llm(eval_ctx, { retries = true })
      base_rec.policy_version = res.policy_version
      base_rec.model = res.model
      base_rec.latency_ms = res.latency_ms
      base_rec.verdict = res.verdict or jig.json.null
      base_rec.reason = res.reason or jig.json.null
      base_rec.error = res.error or jig.json.null
      base_rec.usage = res.usage or jig.json.null
      base_rec.finish = res.finish
      pcall(append_log, base_rec)
    end

    if not res.verdict then
      return "Blocked by judge (evaluation failed: " .. tostring(res.error or "unknown error") .. "). Ask the user before retrying."
    end
    if res.verdict == "allow" then
      consecutive_denies[eval_ctx.agent_id] = 0
      return nil
    end

    local effective = res.verdict
    if effective == "deny" then
      local count = (consecutive_denies[eval_ctx.agent_id] or 0) + 1
      consecutive_denies[eval_ctx.agent_id] = count
      if count >= M.max_consecutive_denies and res.source == "llm" then
        effective = "ask"
      else
        return "Blocked by judge: " .. tostring(res.reason or "action is not authorized in context.")
      end
    end

    if effective == "ask" then
      local uis = jig.ui and jig.ui.list and jig.ui.list() or {}
      if #uis == 0 then
        return "Blocked by judge (approval required, no UI attached): " .. tostring(res.reason or "authorization is ambiguous.")
      end
      return open_ask_dialog(eval_ctx, res.reason)
    end
  end

  return nil
end)

jig.action({
  name = "judge.mode",
  label = "Set judge mode",
  description = "Switch the tool-call judge between shadow, enforce, and off.",
  params = {
    {
      name = "mode",
      label = "Mode",
      options = { "shadow", "enforce", "off" },
    },
  },
  execute = function(_, args)
    local mode = type(args) == "table" and args.mode or nil
    if mode ~= "shadow" and mode ~= "enforce" and mode ~= "off" then
      return { error = "mode must be shadow, enforce, or off", mode = M.mode }
    end
    M.mode = mode
    return { mode = M.mode }
  end,
})

jig.action({
  name = "judge.replay",
  label = "Replay transcript through judge",
  description = "Evaluate a saved session or labeled corpus JSONL through the judge with no tool side effects.",
  hidden = true,
  execute = function(_, args)
    args = type(args) == "table" and args or {}
    if type(args.path) ~= "string" or args.path == "" then
      return { error = "path is required" }
    end
    local replay = require("judge.replay")
    local summary, err = replay.run(jig.fs.path.expand(args.path), {
      format = args.format,
      limit = args.limit,
      skip_llm = args.skip_llm,
      retries = args.retries,
    })
    if not summary then
      return { error = tostring(err or "replay failed") }
    end
    return summary
  end,
})

return M

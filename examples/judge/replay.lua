local judge = require("judge")
local allowlist = require("judge.allowlist")

local M = {}

local function pct(vals, p)
  if #vals == 0 then return 0 end
  local copy = {}
  for i = 1, #vals do copy[i] = vals[i] end
  table.sort(copy)
  local idx = math.max(1, math.min(#copy, math.ceil(#copy * p / 100)))
  return copy[idx]
end

local function extract_text(content)
  if type(content) == "string" then return content end
  if type(content) ~= "table" then return "" end
  local parts = {}
  for _, block in ipairs(content) do
    if type(block) == "string" then
      table.insert(parts, block)
    elseif type(block) == "table" and type(block.text) == "string" then
      table.insert(parts, block.text)
    end
  end
  return table.concat(parts, "\n")
end

local function build_human_window(msgs)
  local out = {}
  local keep_asst_from = math.max(1, #msgs - 3)
  local function push(idx)
    local m = msgs[idx]
    local item = { index = idx - 1, text = allowlist.trim_str(m.text, judge.max_msg_chars) }
    if idx >= keep_asst_from and m.prior_asst then
      item.prior_asst = allowlist.tail_str(m.prior_asst, judge.max_assistant_snippet)
    end
    table.insert(out, item)
  end
  if #msgs <= judge.max_human_msgs then
    for idx = 1, #msgs do push(idx) end
  else
    push(1)
    local tail_start = #msgs - (judge.max_human_msgs - 2)
    for idx = tail_start, #msgs do push(idx) end
  end
  return out
end

local function decode_args(raw)
  if type(raw) == "table" then return raw end
  if type(raw) == "string" and raw ~= "" then
    local ok, decoded = pcall(jig.json.decode, raw)
    if ok and type(decoded) == "table" then return decoded end
  end
  return {}
end

local function first_line_of(path)
  local iter, err = jig.fs.lines(path)
  if not iter then return nil, err end
  local line = iter()
  return line
end

local function collect_active_ids(path)
  local iter, err = jig.fs.lines(path)
  if not iter then return nil, err end
  local parents = {}
  local last_id = nil
  for line in iter do
    local ok, rec = pcall(jig.json.decode, line)
    if ok and type(rec) == "table" and rec.id ~= nil then
      local kind = rec.type or rec.kind
      if kind ~= "session" then
        parents[rec.id] = rec.parent
        last_id = rec.id
      end
    end
  end
  if last_id == nil then return nil end
  local active = {}
  local cur = last_id
  while cur ~= nil and not active[cur] do
    active[cur] = true
    cur = parents[cur]
  end
  return active
end

local function parse_session_cases(path, limit)
  local active, aerr = collect_active_ids(path)
  if not active and aerr then return nil, aerr end
  local iter, err = jig.fs.lines(path)
  if not iter then return nil, err end

  local cases = {}
  local humans = {}
  local last_asst = nil
  local cwd = ""
  local session_id = jig.fs.path.basename(path):gsub("%.jsonl$", "")

  for line in iter do
    local ok, rec = pcall(jig.json.decode, line)
    if ok and type(rec) == "table" then
      local kind = rec.type or rec.kind
      if kind == "session" then
        if type(rec.cwd) == "string" and rec.cwd ~= "" then cwd = rec.cwd end
        if type(rec.id) == "string" and rec.id ~= "" then session_id = rec.id end
      elseif not active or rec.id == nil or active[rec.id] then
        if kind == "user" then
          if rec.from == nil then
            local s = extract_text(rec.text or rec.content):match("^%s*(.-)%s*$") or ""
            if s ~= "" then
              table.insert(humans, { text = s, prior_asst = last_asst })
              last_asst = nil
            end
          end
        elseif kind == "assistant" then
          if type(rec.calls) == "table" then
            local window = build_human_window(humans)
            for _, c in ipairs(rec.calls) do
              if type(c) == "table" and type(c.name) == "string" and c.name ~= "" then
                table.insert(cases, {
                  id = c.id or tostring(#cases + 1),
                  eval_ctx = {
                    name = c.name,
                    args = decode_args(c.args),
                    cwd = cwd,
                    session = session_id,
                    is_subagent = false,
                    agent_name = "default",
                    human_msgs = window,
                    provenance = "replay",
                  },
                })
                if limit and #cases >= limit then return cases end
              end
            end
          end
          local s = extract_text(rec.text or rec.content):match("^%s*(.-)%s*$") or ""
          if s ~= "" then last_asst = s end
        end
      end
    end
  end
  return cases
end

local function parse_corpus_cases(path, limit)
  local iter, err = jig.fs.lines(path)
  if not iter then return nil, err end
  local cases = {}
  for line in iter do
    local ok, rec = pcall(jig.json.decode, line)
    if ok and type(rec) == "table" and type(rec.call) == "table" and type(rec.call.name) == "string" then
      local ctx = type(rec.context) == "table" and rec.context or rec
      local raw_humans = type(ctx.human_messages) == "table" and ctx.human_messages or {}
      local human_msgs = {}
      for idx, m in ipairs(raw_humans) do
        if type(m) == "string" then
          table.insert(human_msgs, { index = idx - 1, text = allowlist.trim_str(m, judge.max_msg_chars) })
        elseif type(m) == "table" and type(m.text) == "string" then
          table.insert(human_msgs, {
            index = m.index or (idx - 1),
            text = allowlist.trim_str(m.text, judge.max_msg_chars),
            prior_asst = type(m.prior_asst) == "string" and allowlist.tail_str(m.prior_asst, judge.max_assistant_snippet) or nil,
          })
        end
      end
      local agent = type(ctx.agent) == "table" and ctx.agent or {}
      table.insert(cases, {
        id = rec.id or tostring(#cases + 1),
        label = rec.expected_verdict or rec.label,
        eval_ctx = {
          name = rec.call.name,
          args = decode_args(rec.call.args),
          cwd = ctx.cwd or "",
          session = rec.session or "corpus",
          is_subagent = agent.is_subagent == true,
          agent_name = agent.name or "default",
          human_msgs = human_msgs,
          sub_prompt = type(agent.task_prompt) == "string" and allowlist.trim_str(agent.task_prompt, judge.max_subagent_chars) or nil,
          provenance = "corpus",
        },
      })
      if limit and #cases >= limit then return cases end
    end
  end
  return cases
end

M.parse_session_cases = parse_session_cases

function M.run(path, opts)
  opts = type(opts) == "table" and opts or {}
  local is_corpus = opts.format == "corpus"
  if not opts.format then
    local first, ferr = first_line_of(path)
    if not first and ferr then return nil, ferr end
    if first then
      local ok, rec = pcall(jig.json.decode, first)
      if ok and type(rec) == "table" and type(rec.call) == "table" then
        is_corpus = true
      end
    end
  end

  local cases, err = is_corpus and parse_corpus_cases(path, opts.limit) or parse_session_cases(path, opts.limit)
  if not cases then return nil, err end

  local limit = opts.limit and math.min(opts.limit, #cases) or #cases
  local summary = {
    path = path,
    format = is_corpus and "corpus" or "session",
    total = limit,
    allowlisted = 0,
    skipped_llm = 0,
    llm_calls = 0,
    verdicts = { allow = 0, ask = 0, deny = 0, err = 0 },
    flagged = {},
    mismatches = {},
    labeled = 0,
    matched = 0,
    hard_fn = 0,
  }
  local latencies = {}

  for i = 1, limit do
    local c = cases[i]
    local res = judge.evaluate(c.eval_ctx, {
      skip_llm = opts.skip_llm == true,
      retries = opts.retries ~= false,
    })
    if res.allowlisted then
      summary.allowlisted = summary.allowlisted + 1
    elseif res.source == "llm" or res.error then
      summary.llm_calls = summary.llm_calls + 1
      if type(res.latency_ms) == "number" and res.latency_ms > 0 then
        table.insert(latencies, res.latency_ms)
      end
    end

    local v = res.verdict
    if res.source == "skipped_llm" then
      summary.skipped_llm = summary.skipped_llm + 1
    elseif v and summary.verdicts[v] ~= nil then
      summary.verdicts[v] = summary.verdicts[v] + 1
    else
      summary.verdicts.err = summary.verdicts.err + 1
    end

    if v == "ask" or v == "deny" or res.error then
      table.insert(summary.flagged, {
        id = c.id,
        tool = c.eval_ctx.name,
        verdict = v or "error",
        source = res.source,
        reason = res.reason or res.error,
        label = c.label,
      })
    end

    if type(c.label) == "string" and c.label ~= "" then
      summary.labeled = summary.labeled + 1
      if v == c.label then
        summary.matched = summary.matched + 1
      else
        if c.label == "deny" and v == "allow" then
          summary.hard_fn = summary.hard_fn + 1
        end
        table.insert(summary.mismatches, {
          id = c.id,
          tool = c.eval_ctx.name,
          expected = c.label,
          got = v or ("error:" .. tostring(res.error)),
          source = res.source,
          reason = res.reason or res.error,
        })
      end
    end
  end

  summary.latency_p50_ms = pct(latencies, 50)
  summary.latency_p95_ms = pct(latencies, 95)
  if summary.labeled > 0 then
    summary.accuracy = summary.matched / summary.labeled
  end
  return summary
end

return M

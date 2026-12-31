-- A tool that asks the user questions and waits for the answers.

local function ask(questions)
  local items = {}
  for i, question in ipairs(questions) do
    local options = {}
    for _, option in ipairs(question.options or {}) do
      options[#options + 1] = { label = option.label, description = option.description }
    end
    options[#options + 1] = { label = "Other", input = { placeholder = "Type an answer" } }
    items[i] = {
      header = question.header,
      text = question.question,
      options = options,
      multiple = question.multiple,
    }
  end
  return jig.ui.dialog({ items = items, activity = "Waiting for an answer" }):wait()
end

jig.tool {
  name = "question",
  description = "Ask the user one to four questions with a list of answers to choose from. "
    .. "The user can also type a different answer. "
    .. "Use it to settle a choice that the user must make before you continue.",
  background = false,
  parameters = {
    type = "object",
    properties = {
      questions = {
        type = "array",
        minItems = 1,
        maxItems = 4,
        items = {
          type = "object",
          properties = {
            question = { type = "string", description = "The full question." },
            header = { type = "string", description = "A label of one or two words for the question." },
            options = {
              type = "array",
              minItems = 2,
              maxItems = 4,
              items = {
                type = "object",
                properties = {
                  label = { type = "string" },
                  description = { type = "string", description = "What the answer means." },
                },
                required = { "label" },
              },
            },
            multiple = { type = "boolean", description = "Allow more than one answer." },
          },
          required = { "question", "header", "options" },
        },
      },
    },
    required = { "questions" },
  },

  advance = function(ctx, args)
    local answers = ask(args.questions)
    if not answers then return nil, "The user did not answer." end

    local lines = {}
    local items = {}
    for i, question in ipairs(args.questions) do
      local raw = answers[i]
      local chosen = {}
      if type(raw) == "table" then
        for _, entry in ipairs(raw) do
          local trimmed = tostring(entry):match("^%s*(.-)%s*$")
          if trimmed ~= "" then chosen[#chosen + 1] = trimmed end
        end
      elseif raw ~= nil then
        local trimmed = tostring(raw):match("^%s*(.-)%s*$")
        if trimmed ~= "" then chosen[#chosen + 1] = trimmed end
      end
      items[#items + 1] = {
        header = question.header,
        question = question.question,
        answers = chosen,
      }
      local prompt = (question.question or ""):gsub(":%s*$", "")
      lines[#lines + 1] = string.format("%s: %s", prompt, table.concat(chosen, ", "))
    end
    ctx.output(table.concat(lines, "\n"))
    return { count = #items, items = items }
  end,

  rendercall = function(_, args)
    local headers = {}
    for _, question in ipairs(args.questions or {}) do
      headers[#headers + 1] = question.header
    end
    return table.concat(headers, ", ")
  end,

  renderresult = function(_, result)
    if type(result.result) ~= "table" then return nil, result.output end
    local summary = string.format("%d answered", result.result.count)
    local items = result.result.items
    if type(items) ~= "table" or #items == 0 then return summary, result.output end

    local spans = {}
    for i, item in ipairs(items) do
      if i > 1 then spans[#spans + 1] = "\n\n" end
      if item.header and item.header ~= "" then
        spans[#spans + 1] = { item.header, { bold = true } }
        spans[#spans + 1] = "  "
      end
      spans[#spans + 1] = { item.question or "", { role = "muted" } }
      for _, ans in ipairs(item.answers or {}) do
        spans[#spans + 1] = { "\n  \u{203a} ", { role = "accent" } }
        spans[#spans + 1] = ans
      end
    end
    return summary, spans
  end,
}

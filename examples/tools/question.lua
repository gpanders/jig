-- A tool that asks the user questions and waits for the answers.

local function ask(questions)
  local dialog = {}
  for i, question in ipairs(questions) do
    local options = {}
    for _, option in ipairs(question.options or {}) do
      options[#options + 1] = { label = option.label, detail = option.description }
    end
    options[#options + 1] = { label = "Other", input = { placeholder = "Type an answer" } }
    dialog[i] = {
      header = question.header,
      text = question.question,
      options = options,
      multiple = question.multiple,
    }
  end
  return jig.ui.dialog(dialog):wait()
end

jig.tool {
  name = "question",
  description = "Ask the user one to four questions with a list of answers to choose from. "
    .. "The user can also type a different answer. "
    .. "Use it to settle a choice that the user must make before you continue.",
  background = "never",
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

  execute = function(_, args)
    local answers = ask(args.questions)
    if not answers then return nil, "The user did not answer." end

    local lines = {}
    for i, question in ipairs(args.questions) do
      local answer = answers[i]
      if type(answer) == "table" then answer = table.concat(answer, ", ") end
      lines[#lines + 1] = string.format("%s: %s", question.question, answer)
    end
    return table.concat(lines, "\n"), nil, { count = #lines }
  end,

  rendercall = function(_, args)
    local headers = {}
    for _, question in ipairs(args.questions or {}) do
      headers[#headers + 1] = question.header
    end
    return table.concat(headers, ", ")
  end,

  renderresult = function(_, result)
    if not result.details then return nil, result.text end
    return string.format("%d answered", result.details.count), result.text
  end,
}

local resolves = 0

jig.attachment {
  name = "task",
  prefix = "#",
  description = "Tasks",
  icon = "file",
  complete = function(_, query)
    if query:match("^jig%-ui/") then
      return {
        items = {
          { value = "jig-ui/T-210", label = "T-210", description = "Spec", icon = "file" },
          { value = "jig-ui/T-217", label = "T-217", description = "Lua providers" },
        },
        separators = { "/" },
      }
    end
    if query:match("^many/") then
      return {
        items = { "many/1", "many/2" },
        separators = { "/" },
        incomplete = true,
      }
    end
    return {
      items = {
        "jig-ui/",
        { value = "notes/", label = "notes/", description = "Notes" },
      },
      separators = { "/" },
    }
  end,
  resolve = function(_, value)
    resolves = resolves + 1
    return {
      content = "Task " .. value,
      presentation = {
      summary = "Summary " .. value,
      body = { { bundle = { ["text/plain"] = "Body " .. value } } },
      },
    }
  end,
}

jig.attachment {
  name = "completion_only",
  prefix = "!",
  description = "Completion only",
  complete = function(_, query)
    return { query == "" and "item" or query }
  end,
}

jig.attachment {
  name = "resolve_only",
  prefix = "~",
  description = "Resolve only",
  resolve = function(_, value)
    resolves = resolves + 1
    return { content = "Resolved " .. value }
  end,
}

jig.action {
  name = "fixture.task_stats",
  label = "Task stats",
  execute = function()
    return { resolves = resolves }
  end,
}

jig.action {
  name = "fixture.ping",
  label = "Ping",
  execute = function()
    return { ok = true }
  end,
}

-- The smallest tool: no arguments, and a text for the model.

jig.tool {
  name = "now",
  description = "The local date and time, in ISO 8601.",
  execute = function()
    return os.date("%Y-%m-%dT%H:%M:%S")
  end,
}

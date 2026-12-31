-- The smallest tool: no arguments, and a text for the model.

jig.tool {
  name = "now",
  annotations = { readonly = true },
  description = "The local date and time, in ISO 8601.",
  advance = function()
    return os.date("%Y-%m-%dT%H:%M:%S")
  end,
}

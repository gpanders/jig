jig.tool {
  name = "celsius",
  description = "Convert a temperature from Fahrenheit to Celsius.",
  read_only = true,
  parameters = {
    type = "object",
    properties = { fahrenheit = { type = "number" } },
    required = { "fahrenheit" },
  },
  execute = function(_, args)
    if type(args.fahrenheit) ~= "number" then return nil, "fahrenheit must be a number" end
    if args.fahrenheit < -459.67 then return "error: fahrenheit must be at least -459.67" end
    return string.format("%.1f", (args.fahrenheit - 32) * 5 / 9)
  end,
}

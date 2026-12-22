Add a tool named `celsius` to jig. It converts a temperature from Fahrenheit to Celsius for the model. Its one argument, `fahrenheit`, is a required number. The model gets the result rounded to one decimal place, such as `100.0`. For a temperature below absolute zero (-459.67), the call must fail with an error message that contains `-459.67`. A call whose argument is not a number must also fail.

Write the extension in ./config/jig/init.lua. It is loaded when jig starts with XDG_CONFIG_HOME set to the absolute path of ./config.

The `jig` program is on PATH. To test your work, use jig's `fake` model, which needs no network. For the prompt `lua SCRIPT` it runs SCRIPT with jig's `lua` tool, and a script can call your tool.

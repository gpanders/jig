jig.tool {
  name = "question",
  description = "Ask the user for a color.",
  background = false,
  advance = function(ctx)
    local answers = jig.ui.dialog({
      items = {
        {
          header = "Color",
          text = "Which color?",
          options = { { label = "red" }, { label = "green" }, { label = "blue" } },
        },
      },
    }):wait()
    local answer = answers and tostring(answers[1]) or "canceled"
    assert(jig.fs.write(jig.fs.path.join(ctx.cwd, "answer.txt"), answer))
    return answer
  end,
}

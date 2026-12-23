-- A tool that follows a CI pipeline through the events of an MCP server.
-- It expects a server `ci` in `jig.mcp` with a tool `pipeline` and an event type `pipeline.changed`.
local finished = { success = true, failed = true, canceled = true }

jig.tool {
  name = "watch_pipeline",
  description = "Wait for a CI pipeline to finish and return its status.",
  parameters = {
    type = "object",
    properties = {
      id = { type = "integer", description = "Pipeline number." },
      background = { type = "boolean", default = true, description = "Pass false to wait for the pipeline." },
    },
    required = { "id" },
  },
  execute = function(ctx, args)
    local ci = ctx.tools.ci
    local status, err = ci.watch_pipeline_changed.execute({ id = args.id }, function(event)
      local pipeline = event.data
      if event.type == "active" then
        pipeline = assert(ci.pipeline.execute { id = args.id })
      end
      if finished[pipeline.status] then return pipeline.status end
      ctx.progress(pipeline.status)
    end)
    if not status then return nil, err end
    return ("pipeline %d: %s"):format(args.id, status)
  end,
}

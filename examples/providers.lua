-- A provider of your own, and where its credential comes from. The provider
-- holds no secret: jig.auth says how to get it, here from the macOS keychain
-- through the `security` tool. `pass show local-llm` would work the same way.
-- Run `jig auth login <provider>` instead to keep a key in jig's credential
-- file.

jig.providers["local-llm"] = {
  url = "http://localhost:8080/v1/chat/completions",
  models = {
    qwen = { id = "qwen3-coder", context_window = 131072 },
  },
}

jig.auth["local-llm"] = {
  command = "security find-generic-password -s jig -a local-llm -w",
}

-- A model that two providers have is named with its provider.
-- jig.model = "local-llm/qwen"

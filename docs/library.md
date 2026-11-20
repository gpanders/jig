# Library

Extensions get files, paths, commands and hashes from tables under `jig`. Each function works the same way on each system.

## Paths and errors

- A relative path starts at the working directory of the session.
- The library runs outside the sandbox. The sandbox limits the agent, not the extensions that you chose to run.

## Paths

`jig.fs.path` works on paths as text. Its functions do not touch the file system and do not fail.

```lua
local path = jig.fs.path
path.join("src", "main.zig")          -- "src/main.zig"
path.resolve("src", "../docs")        -- "/work/docs" in /work
path.relative("/a/b", "/a/c")         -- "../c"
path.dirname("/a/b.txt")              -- "/a", or nil for a path of one part
path.basename("/a/b.txt")             -- "b.txt"
path.extname("b.tar.gz")              -- ".gz"
path.isabsolute("/a")                 -- true
path.expand("~/notes")                -- "/Users/me/notes"
path.match("src/**.zig", "src/a/b.zig") -- true
path.home()                           -- "/Users/me", or nil
path.temp()                           -- TMPDIR or "/tmp"
```

- `resolve` removes `.` and `..` and does not follow links.
- `match` takes a pattern as the sandbox does: `*` and `?` match inside one part of the path, and `**` matches across parts.

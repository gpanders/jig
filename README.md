# jig

jig is a personal coding harness that emphasizes extensibility and a small resource footprint.

## Usage

Start a new session:

```
jig
```

Continue the last-used session in the current directory:

```
jig -c
```

Continue a session from its ID:

```
jig --session <id>
```

## Building

Compiling jig requires Zig 0.17.

Build in debug mode:

```
zig build
```

Run the test suite:

```
zig build test
```

Use `zig build --help` for all options.

## Design

jig's design goals are:

1. Performance and small resource footprint

   jig aims to be fast and use as few system resources (memory, CPU, etc) as possible. This saves more resources for actual work.

2. Extensible

   jig has a small core that can be extended with Lua scripts.

3. UI agnostic core

   The core works with any UI that implements the protocol. The bundled TUI is only one possible implementation.

jig has three main "big ideas":

1. Separate the core from the UI

   The jig core, along with the protocol, is the heart of jig. The bundled TUI can be thought of as a "reference implementation", but it is only one possible implementation. Multiple UIs can connect to a single core and the core and a UI can run on separate machines. This enables workflows like allowing multiple different users to "collaborate" on a single session, or allowing a single user to have multiple different views on the same session (for example, start work in the TUI then continue the session in the web UI, or switch back and forth as needed).

2. Agent trees as a first class feature

   jig's core handles one or more "agent trees" (sessions). Each tree has a root agent, which is usually the agent that user interacts with. The root agent can spawn child agents, and those in turn can spawn child agents, creating an agent tree. UIs can subscribe to events to any agent node in any agent tree, allowing UIs to view multiple sessions concurrently. This also means multiple sessions can run at the same time in a single jig instance, allowing users to jump between sessions in a single instance.

3. First class sandboxing

   jig offers OS level sandboxing as a first class feature. This is implemented using Seatbelt on macOS (other platforms are not implemented yet). The sandbox is optional and user-configurable.

<script lang="ts">
  import facts from "$facts";
  import ProtocolExplorer from "#lib/ProtocolExplorer.svelte";
  import * as notes from "#lib/protocol-notes.ts";

  const grouped = notes.groups.map((group) => ({
    group,
    messages: facts.protocol.messages.filter((m) => notes.messages[m.name]?.group === group),
  }));
</script>

<svelte:head>
  <title>Protocol · jig</title>
</svelte:head>

<article class="prose">
  <h1>Protocol</h1>
  <p>
    jig runs in two parts. The <strong>core</strong> holds the session: the agents, their conversations with the model
    and their tool calls. A <strong>UI</strong>, such as the terminal UI or the web UI, draws the session and sends what
    the user types. The two talk over one connection, usually a Unix socket, and several UIs can connect to the same
    core at once.
  </p>
  <p>Each line on the connection is one JSON object. There are three kinds of line:</p>
  <ul>
    <li>
      A <strong>request</strong> goes from a UI to the core. It has an <code>id</code>, a <code>method</code> and
      <code>params</code>.
    </li>
    <li>
      A <strong>response</strong> goes back to the UI that sent the request. It has the same <code>id</code> and either a
      <code>result</code> or an <code>error</code>. Every request gets exactly one response.
    </li>
    <li>
      A <strong>message</strong> goes from the core to the UIs without a request, when something happens: the model
      streams text, a tool starts, a run ends. It has a <code>method</code> and <code>params</code>, and usually the
      <code>agent</code> it concerns.
    </li>
  </ul>
  <p>
    A UI first <code>attach</code>es to join the session. Then it <code>subscribe</code>s to the agents it shows, and
    receives their messages from then on. The scenarios below are real traffic, recorded from a jig core that runs
    on a fake model. Step through one, and select a line to read what it means.
  </p>
</article>

<ProtocolExplorer />

<article class="prose reference">
  <h2>Requests</h2>
  <dl>
    {#each facts.protocol.requests as request (request.name)}
      <dt><code>{request.name}</code></dt>
      <dd>{notes.requests[request.name]}</dd>
    {/each}
  </dl>

  <h2>Messages</h2>
  {#each grouped as { group, messages } (group)}
    <h3>{group}</h3>
    <dl>
      {#each messages as message (message.name)}
        <dt><code>{message.name}</code></dt>
        <dd>{notes.messages[message.name].text}</dd>
      {/each}
    </dl>
  {/each}

  <h2>Errors</h2>
  <p>A response with an <code>error</code> holds one of these codes and a message for the user.</p>
  <dl>
    {#each facts.protocol.errors as error (error.name)}
      <dt><code>{error.name}</code></dt>
      <dd>{notes.errors[error.name]}</dd>
    {/each}
  </dl>
</article>

<style>
  .reference {
    margin-top: 3rem;
  }

  dt {
    margin-top: 0.6rem;
  }

  dd {
    margin: 0.1rem 0 0 1rem;
  }
</style>

<script lang="ts">
  import Block from "../Block.svelte";
  import type { Connection } from "../connection.svelte.ts";
  import type { Answer, Choice, Dialog, Option, Question } from "$protocol";

  let { dialog, connection, from = "" }: { dialog: Dialog; connection: Connection; from?: string } = $props();

  const reply = (id: number, answer: Answer) => connection.request("dialog_reply", { id, answer });

  const isField = (question: Question) => question.options.length === 1 && question.options[0].input != null;

  // A single choice without typed input answers on click.
  const instant = $derived(
    dialog.questions.length === 1 &&
      !dialog.questions[0].multiple &&
      !dialog.questions[0].options.some((option) => option.input),
  );

  const start = () =>
    dialog.questions.map((question) => ({
      chosen: [...question.selected],
      texts: question.options.map((option) => option.input?.value ?? ""),
    }));
  let answers = $state(start());
  let filter = $state("");
  let sections: HTMLElement[] = $state([]);

  function matches(option: Option) {
    return `${option.label} ${option.detail}`.toLowerCase().includes(filter.toLowerCase());
  }

  function choose(at: number, index: number, on: boolean) {
    const answer = answers[at];
    if (!dialog.questions[at].multiple) {
      answer.chosen = on ? [index] : [];
    } else if (on) {
      if (!answer.chosen.includes(index)) answer.chosen.push(index);
    } else {
      answer.chosen = answer.chosen.filter((chosen) => chosen !== index);
    }
  }

  function type(at: number, index: number, text: string) {
    answers[at].texts[index] = text;
    if (text) choose(at, index, true);
  }

  function complete(at: number) {
    const question = dialog.questions[at];
    const answer = answers[at];
    if (isField(question)) return true;
    if (answer.chosen.length === 0) return question.multiple;
    return answer.chosen.every((index) => !question.options[index].input || answer.texts[index] !== "");
  }

  function choices(at: number): Choice[] {
    const question = dialog.questions[at];
    const answer = answers[at];
    if (isField(question)) return [{ index: 0, text: answer.texts[0] }];
    return [...answer.chosen]
      .sort((a, b) => a - b)
      .map((index) => (question.options[index].input ? { index, text: answer.texts[index] } : { index }));
  }

  function submit() {
    const missing = dialog.questions.findIndex((_, at) => !complete(at));
    if (missing >= 0) {
      sections[missing]?.querySelector("input")?.focus();
      return;
    }
    reply(dialog.id, { chosen: dialog.questions.map((_, at) => choices(at)) });
  }

  function enter(event: KeyboardEvent) {
    if (event.key === "Enter") submit();
  }
</script>

<div class="dialog">
  {#if from}<div class="from">{from}</div>{/if}
  {#each dialog.questions as question, at (at)}
    {@const answer = answers[at]}
    <div class="question" bind:this={sections[at]}>
      {#if question.header}<strong>{question.header}</strong>{/if}
      {#if question.text.text}<Block block={question.text} />{/if}
      {#if isField(question)}
        <input
          value={answer.texts[0]}
          placeholder={question.options[0].input?.placeholder || question.options[0].label}
          oninput={(event) => type(at, 0, event.currentTarget.value)}
          onkeydown={enter}
        />
      {:else if instant}
        {#if !question.text.text}<input placeholder="Filter" bind:value={filter} />{/if}
        <div class="items">
          {#each question.options as option, index (index)}
            {#if matches(option)}
              <button class:bold={answer.chosen.includes(index)} onclick={() => reply(dialog.id, { chosen: [[{ index }]] })}>
                {option.label}{#if option.detail}<span class="muted">&nbsp; {option.detail}</span>{/if}
              </button>
            {/if}
          {/each}
        </div>
      {:else}
        <div class="items">
          {#each question.options as option, index (index)}
            <label class="row">
              <input
                type={question.multiple ? "checkbox" : "radio"}
                name="dialog-{connection.root}-{dialog.id}-{at}"
                checked={answer.chosen.includes(index)}
                onchange={(event) => choose(at, index, event.currentTarget.checked)}
              />
              <span>{option.label}</span>
              {#if option.detail}<span class="muted">{option.detail}</span>{/if}
              {#if option.input}
                <input
                  value={answer.texts[index]}
                  placeholder={option.input.placeholder}
                  oninput={(event) => type(at, index, event.currentTarget.value)}
                  onkeydown={enter}
                />
              {/if}
            </label>
          {/each}
        </div>
      {/if}
    </div>
  {/each}
  <div class="row buttons">
    {#if !instant}<button class="submit" onclick={submit}>Submit</button>{/if}
    <button onclick={() => reply(dialog.id, { cancel: {} })}>Cancel</button>
  </div>
</div>

<style>
  .from { color: var(--muted); font-size: var(--smaller); }
  .dialog {
    flex-shrink: 0;
    border: 1px solid var(--warning-dot, var(--warning)); border-radius: 10px; padding: 10px 12px;
    background: color-mix(in srgb, var(--warning-dot, var(--warning)) 6%, var(--bg));
    display: flex; flex-direction: column; gap: 8px;
  }
  .question { display: flex; flex-direction: column; gap: 6px; }
  .items { display: flex; flex-direction: column; max-height: 40vh; overflow-y: auto; gap: 2px; }
  .items button { text-align: left; border: 0; }
  .row { display: flex; gap: 6px; align-items: center; flex-wrap: wrap; }
  label.row input:not([type]) { flex: 1; }
  @media (max-width: 760px) {
    .dialog { border: 0; border-radius: 0; padding: 0; background: transparent; gap: 14px; }
    strong { font-size: 1.125rem; }
    .items { max-height: none; gap: 8px; }
    .items button, label.row {
      min-height: 50px; padding: 10px 14px; border: 1px solid var(--line); border-radius: 12px;
    }
    label.row:has(input:checked) { border-color: var(--accent); background: color-mix(in srgb, var(--accent) 8%, transparent); }
    input:not([type]) { min-height: 44px; }
    .buttons { flex-direction: column; align-items: stretch; }
    .buttons button { min-height: 48px; border: 0; border-radius: 12px; color: var(--muted); }
    .buttons .submit { background: var(--fg); color: var(--bg); font-weight: 600; }
  }
</style>

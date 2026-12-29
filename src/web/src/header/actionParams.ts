import type { OptionsResult, Param, ParamOption } from "$protocol";

export type LoadOptions = (param: string, args: Record<string, unknown>) => Promise<OptionsResult>;

export interface ParamPromptStep {
  done: false;
  param: Param;
  kind: "text" | "choice";
  label: string;
  description: string;
  options: ParamOption[];
  selected: number[];
  value: string;
  placeholder: string;
  multiple: boolean;
  custom: boolean;
}

export interface ParamFlowDone {
  done: true;
  args: Record<string, unknown>;
}

export type ParamFlowStep = ParamPromptStep | ParamFlowDone;

export function needsParamPrompt(
  params: readonly Param[] | undefined,
  interactive = true,
  initialArgs: Record<string, unknown> = {},
): boolean {
  if (!params || params.length === 0) return false;
  return params.some((p) => !(p.name in initialArgs) && (p.required || (interactive && p.prompt)));
}

export function optionValue(option: ParamOption): unknown {
  return option.value !== undefined && option.value !== null ? option.value : option.label;
}

/** The values of the options at `indices`, in the order of the list. */
function pickedValues(step: ParamPromptStep, indices: readonly number[]): unknown[] {
  return step.options.filter((_, index) => indices.includes(index)).map(optionValue);
}

export class ActionParamFlow {
  readonly #params: readonly Param[];
  readonly #args: Record<string, unknown>;
  readonly #interactive: boolean;
  #index = 0;
  #active: ParamPromptStep | null = null;

  constructor(
    params: readonly Param[],
    initialArgs: Record<string, unknown> = {},
    interactive = true,
  ) {
    this.#params = params;
    this.#args = { ...initialArgs };
    this.#interactive = interactive;
  }

  get args(): Record<string, unknown> {
    return this.#args;
  }

  async next(load: LoadOptions): Promise<ParamFlowStep> {
    while (this.#index < this.#params.length) {
      const param = this.#params[this.#index];
      if (param.name in this.#args || (!param.required && !(this.#interactive && param.prompt))) {
        this.#index += 1;
        continue;
      }
      let options = param.options;
      let selected = param.selected;
      let value = param.value;
      let placeholder = param.placeholder;
      if (param.dynamic) {
        const loaded = await load(param.name, { ...this.#args });
        options = loaded.options ?? [];
        selected = loaded.selected ?? [];
        if (loaded.value) value = loaded.value;
        if (loaded.placeholder) placeholder = loaded.placeholder;
      }
      if (param.kind === "choice" && param.skip_single && !param.custom && options.length === 1) {
        this.#args[param.name] = optionValue(options[0]);
        this.#index += 1;
        continue;
      }
      const kind: "text" | "choice" = param.kind === "text" || (options.length === 0 && param.custom) ? "text" : "choice";
      const step: ParamPromptStep = {
        done: false,
        param,
        kind,
        label: param.label || param.name,
        description: param.description,
        options,
        selected,
        value,
        placeholder,
        multiple: param.multiple,
        custom: param.custom,
      };
      this.#active = step;
      return step;
    }
    this.#active = null;
    return { done: true, args: { ...this.#args } };
  }

  submitText(raw: string): boolean {
    const step = this.#active;
    if (!step) return false;
    const trimmed = raw.trim();
    if (trimmed.length === 0) {
      if (step.param.required) return false;
    } else {
      this.#args[step.param.name] = trimmed;
    }
    this.#active = null;
    this.#index += 1;
    return true;
  }

  submitChoice(optionIndex: number): boolean {
    const step = this.#active;
    if (!step || optionIndex < 0 || optionIndex >= step.options.length) return false;
    this.#args[step.param.name] = optionValue(step.options[optionIndex]);
    this.#active = null;
    this.#index += 1;
    return true;
  }

  /** Submits typed text. A parameter with `multiple` keeps the `picked` options before it. */
  submitCustom(raw: string, picked: readonly number[] = []): boolean {
    const step = this.#active;
    if (!step || !step.custom) return false;
    const trimmed = raw.trim();
    if (trimmed.length === 0 && step.param.required) return false;
    if (trimmed.length > 0) {
      this.#args[step.param.name] = step.multiple ? [...pickedValues(step, picked), trimmed] : trimmed;
    }
    this.#active = null;
    this.#index += 1;
    return true;
  }

  submitMultiple(indices: readonly number[]): boolean {
    const step = this.#active;
    if (!step || !step.multiple) return false;
    const values = pickedValues(step, indices);
    if (values.length === 0 && step.param.required) return false;
    this.#args[step.param.name] = values;
    this.#active = null;
    this.#index += 1;
    return true;
  }
}

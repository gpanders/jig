// Loads the UI's TypeScript and Svelte modules in Node for tests.
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { compileModule } from "svelte/compiler";
import ts from "typescript";

const compilerOptions = { target: ts.ScriptTarget.ES2023, module: ts.ModuleKind.ESNext, verbatimModuleSyntax: true };

registerHooks({
  load(url, context, nextLoad) {
    if (!url.startsWith("file:") || !url.endsWith(".ts")) return nextLoad(url, context);
    const path = fileURLToPath(url);
    let source = ts.transpileModule(readFileSync(path, "utf8"), { compilerOptions, fileName: path }).outputText;
    if (path.endsWith(".svelte.ts")) source = compileModule(source, { filename: path, generate: "client" }).js.code;
    return { format: "module", source, shortCircuit: true };
  },
});

await import("./setup.mjs");

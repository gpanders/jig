import assert from "node:assert/strict";
import { test } from "node:test";
import { changed, defaults, luaFor, parseDevice, readOptions, resolve, valueAt } from "../src/options.ts";

test("a value from the device wins over init.lua, which wins over the default", () => {
  const { given } = readOptions({ tools: "expanded", font: { reply: "Charter" } });
  const options = resolve(given, { tools: "collapsed", "font.size": 20 });
  assert.equal(options.tools, "collapsed");
  assert.equal(options.font.reply, "Charter");
  assert.equal(options.font.size, 20);
  assert.equal(options.font.code, "system");
  assert.equal(options.theme, "neutral");
});

test("invalid options keep their defaults and are reported", () => {
  const { given, invalid } = readOptions({
    theme: "blue", font: { size: 400, reply: "Charter" }, width: 3, footer: { left: ["nope"] }, unknown: 1,
  });
  assert.deepEqual(given, { "font.reply": "Charter" });
  assert.equal(invalid.length, 5);
});

test("a font name cannot carry other CSS", () => {
  assert.deepEqual(readOptions({ font: { reply: "a; color: red" } }).given, {});
  assert.deepEqual(readOptions({ font: { reply: "Iosevka Term SS08" } }).invalid, []);
});

test("the footer takes known parts, script variables, text, and a context style", () => {
  const footer = {
    left: ["cwd", "var.branch", { text: "·" }],
    right: ["model", "thinking", "usage.cost", { part: "context", as: "ring" }],
  };
  const { given, invalid } = readOptions({ footer });
  assert.deepEqual(invalid, []);
  assert.deepEqual(resolve(given, {}).footer, footer);
  assert.equal(readOptions({ footer: { right: [{ part: "context", as: "cube" }] } }).invalid.length, 1);
  assert.deepEqual(resolve(readOptions({ footer: { left: ["cwd"] } }).given, {}).footer, { left: ["cwd"], right: [] });
});

test("saved device values that no longer fit are dropped", () => {
  assert.deepEqual(parseDevice(`{"tools":"expanded","tool_presentation":"compact","font.size":"big","x":1}`), { tools: "expanded" });
  assert.deepEqual(parseDevice("nonsense"), {});
  assert.deepEqual(parseDevice(null), {});
});

test("a change back to the inherited value is no longer a change", () => {
  const { given } = readOptions({ tools: "expanded" });
  let device = changed(given, {}, "tools", "collapsed");
  assert.deepEqual(device, { tools: "collapsed" });
  device = changed(given, device, "tools", "expanded");
  assert.deepEqual(device, {});
  assert.deepEqual(changed(given, {}, "footer", valueAt(resolve(given, {}), "footer")), {});
});

test("the device's values copy as a Lua hook", () => {
  const lua = luaFor({
    tools: "expanded",
    timestamps: true,
    "font.reply": 'A "b"',
    "font.size": 18,
    footer: { left: ["cwd"], right: [{ part: "context", as: "ring" }, { text: "\\" }] },
  });
  assert.equal(lua, `jig.on("ui_attach", function(_, event)
  if event.name ~= "web" then return end
  event.options.tools = "expanded"
  event.options.timestamps = true
  event.options.font = { reply = "A \\"b\\"", size = 18 }
  event.options.footer = {
    left = { "cwd" },
    right = { { part = "context", as = "ring" }, { text = "\\\\" } },
  }
end)
`);
});

test("a key that is not a Lua name is quoted", () => {
  const lua = luaFor({ icons: { "chevron-right": "M1 1", read: false } });
  assert.ok(lua.includes('icons = { ["chevron-right"] = "M1 1", read = false }'), lua);
});

test("a default that init.lua returns unchanged does not count as set", () => {
  const { given, invalid } = readOptions({ ...structuredClone(defaults), timestamps: true });
  assert.deepEqual(given, { timestamps: true });
  assert.deepEqual(invalid, []);
});

test("an empty Lua table is an empty footer side", () => {
  const { given, invalid } = readOptions({ footer: { left: {}, right: ["model"] } });
  assert.deepEqual(given, { footer: { left: [], right: ["model"] } });
  assert.deepEqual(invalid, []);
});

test("the default footer leaves out the directory on a phone", () => {
  assert.deepEqual(resolve({}, {}, true).footer.left, []);
  assert.deepEqual(resolve({}, {}, false).footer.left, ["cwd"]);
  assert.deepEqual(resolve({ footer: { left: ["title"], right: [] } }, {}, true).footer.left, ["title"]);
});

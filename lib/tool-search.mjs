/**
 * Client-side tool search (Claude Code ToolSearch) through the openai translator.
 *
 * The harness keeps rarely used tools "deferred": it announces their names in a message, and
 * ToolSearch answers with `tool_reference` pointers while appending the found tools to
 * `body.tools` with `defer_loading: true`. Anthropic's server expands each pointer into the
 * tool's definition inline; Corti does not, so the translator has to.
 */
import { harnessTexts } from "./harness-text.mjs";

/** The function line ToolSearch's own description promises, one per matched tool. */
function functionLine(tool) {
  return `<function>${JSON.stringify({
    description: typeof tool.description === "string" ? tool.description : "",
    name: tool.name,
    parameters: tool.input_schema ?? { type: "object" },
  })}</function>`;
}

/**
 * Text for a tool_result's `tool_reference` blocks, or "" when there are none. Rendered from the
 * request's own tools. `memo` (name → line, per session) pins each tool's first rendering, so a
 * past result keeps its bytes when the harness later drops or edits the tool (an MCP disconnect);
 * without it, the rendering still matches across turns while the tool is unchanged.
 * `forwarderFor` (see planDeferredTools) adds one line per forwarder naming the tools it calls.
 */
export function renderToolReferences(content, toolsByName, memo, forwarderFor) {
  if (!Array.isArray(content)) return "";
  const lines = [];
  const viaForwarder = new Map();
  for (const b of content) {
    if (b?.type !== "tool_reference" || typeof b.tool_name !== "string") continue;
    let line = memo?.get(b.tool_name);
    if (!line) {
      const tool = toolsByName?.get(b.tool_name);
      line = tool ? functionLine(tool) : `<function>${JSON.stringify({ name: b.tool_name })}</function>`;
      if (tool) memo?.set(b.tool_name, line);
    }
    lines.push(line);
    const fw = forwarderFor?.(b.tool_name);
    if (fw) viaForwarder.set(fw, [...(viaForwarder.get(fw) ?? []), b.tool_name]);
  }
  if (!lines.length) return "";
  const notes = [...viaForwarder].map(
    ([fw, names]) => `To call ${names.join(", ")}, call ${fw} with name set to the tool's name and input set to its arguments.`,
  );
  return [`<functions>\n${lines.join("\n")}\n</functions>`, ...notes].join("\n");
}

/** Name → tool definition for the request's own tools. */
export function toolsByName(tools) {
  const map = new Map();
  for (const t of Array.isArray(tools) ? tools : []) if (t && typeof t.name === "string" && !map.has(t.name)) map.set(t.name, t);
  return map;
}

/** The MCP server a tool name belongs to (`mcp__<server>__<tool>`), as Claude Code groups them. */
function serverOf(name) {
  return typeof name === "string" && name.startsWith("mcp__") ? name.split("__")[1] || null : null;
}

const forwarderName = (server) => `mcp__${server}__CallDeferredTool`;

/** The server a forwarder name stands for, or null when the name is not a forwarder's. */
export function forwarderServer(name) {
  return typeof name === "string" && name.endsWith("__CallDeferredTool") ? serverOf(name) : null;
}

export function forwarderTool(server) {
  return {
    name: forwarderName(server),
    description: `Calls a deferred ${server} tool (its name starts with mcp__${server}__) that this tool list does not declare. Load it with ToolSearch first, and its definition appears in the ToolSearch result; then call it through this tool.`,
    input_schema: {
      type: "object",
      properties: {
        name: { type: "string", description: "The deferred tool's exact name, as in its definition." },
        input: { type: "object", description: "The tool's arguments, as its definition's parameters describe." },
      },
      required: ["name", "input"],
    },
  };
}

/**
 * The loaded deferred call a forwarder call stands for, as `{ name, input }`, or null when its
 * arguments name no loaded tool (the call then reaches the harness as is, which rejects it).
 * A bare name is tried with the forwarder's server prefix first. Input keys other than the name
 * count as the input when there is no `input`; JSON text is parsed and typed back (coerceStubInput).
 */
export function unwrapForwarded(rawArgs, schemas, server) {
  const args = forwarderArgs(rawArgs);
  const name = [`mcp__${server}__${args?.name}`, args?.name].find((n) => schemas?.has?.(n));
  if (!name) return null;
  let input = args.input;
  if (typeof input === "string") {
    try {
      input = JSON.parse(input);
    } catch {
      return null;
    }
  }
  if (!input || typeof input !== "object" || Array.isArray(input)) return null;
  return { name, input: coerceStubInput(input, schemas.get(name)) };
}

/**
 * `{ name, input }` from a forwarder call's arguments, or null. Smaller models drift from the
 * declared keys: `toolName`/`toolArgs`, flat arguments beside `name`, or the call as JSON text under one key.
 */
function forwarderArgs(args) {
  if (!args || typeof args !== "object" || Array.isArray(args)) return null;
  const nameKey = ["name", "toolName"].find((k) => typeof args[k] === "string" && args[k]);
  if (nameKey) {
    const inputKey = ["input", "toolArgs"].find((k) => k in args);
    const { [nameKey]: name, ...rest } = args;
    return { name, input: inputKey ? args[inputKey] : rest };
  }
  const values = Object.values(args);
  if (values.length !== 1 || typeof values[0] !== "string") return null;
  try {
    return forwarderArgs(JSON.parse(values[0]));
  } catch {
    return null;
  }
}

const FULL_HEADER = "to load tool schemas before calling them:";
// The shortened announcement: one line that opens with SHORT_OPENING and ends with SHORT_HEADER.
const SHORT_OPENING = "The following deferred tools are available via";
const SHORT_HEADER = "Load a tool's schema before you call it. The tools are:";
const WILDCARD_ROW = /^mcp__(.+)__\* \(\d+\)$/;
// Sent deferred from the first request so tool search stays on; never to be called.
const PLACEHOLDER_NAME = "DeferredToolPlaceholder";
const NAME_LINE = /^[A-Za-z0-9_.:-]+$/;

/** A fixed definition, so loading the real tool later never changes the upstream tools array. */
export const DEFERRED_STUB_DESCRIPTION =
  "Deferred tool. Load it with ToolSearch before you call it: its full definition appears in the ToolSearch result.";

export function deferredStub(name) {
  return { name, description: DEFERRED_STUB_DESCRIPTION, input_schema: { type: "object" } };
}

/**
 * The deferred tools the harness announced, or null when there is no announcement:
 * `{ names, hiddenServers }`, each in order of first appearance. Reads the full list and the
 * shortened one (whose `mcp__<server>__* (N)` rows hide a server's names); a `Name: description`
 * row counts as its name. A list ends at its first blank line.
 *
 * Only harness-authored text counts: `body.system`, `role: "system"` messages (where Claude Code
 * puts it) and `mid_conv_system` blocks. Removal notices are ignored: dropping a name would change
 * the upstream tools array, and the harness itself rejects a call to a tool it no longer has.
 * Compaction does not shrink the list, because the harness re-announces.
 */
function announcedDeferredTools(body) {
  const names = [];
  const hiddenServers = [];
  const readList = (text, from) => {
    for (const raw of text.slice(from).split("\n").slice(1)) {
      const line = raw.trim();
      if (!line) break;
      const row = line.match(WILDCARD_ROW);
      if (row) {
        if (!hiddenServers.includes(row[1])) hiddenServers.push(row[1]);
        continue;
      }
      const name = line.split(": ")[0];
      if (!NAME_LINE.test(name)) break;
      if (!names.includes(name)) names.push(name);
    }
  };
  for (const text of harnessTexts(body)) {
    for (let at = text.indexOf(FULL_HEADER); at >= 0; at = text.indexOf(FULL_HEADER, at + 1)) readList(text, at + FULL_HEADER.length);
    for (let at = text.indexOf(SHORT_HEADER); at >= 0; at = text.indexOf(SHORT_HEADER, at + 1)) {
      const lineStart = text.lastIndexOf("\n", at) + 1;
      if (text.startsWith(SHORT_OPENING, lineStart)) readList(text, at + SHORT_HEADER.length);
    }
  }
  return names.length || hiddenServers.length ? { names, hiddenServers } : null;
}

/** Every announced deferred tool name, or null when there is no announcement. */
export function announcedDeferredNames(body) {
  const a = announcedDeferredTools(body);
  return a?.names.length ? a.names : null;
}

function referencedNames(messages) {
  const names = [];
  for (const m of Array.isArray(messages) ? messages : []) {
    if (!Array.isArray(m?.content)) continue;
    for (const b of m.content) {
      if (b?.type !== "tool_result" || !Array.isArray(b.content)) continue;
      for (const c of b.content)
        if (c?.type === "tool_reference" && typeof c.tool_name === "string" && !names.includes(c.tool_name))
          names.push(c.tool_name);
    }
  }
  return names;
}

/**
 * How deferred tools go upstream, or null when the request has none.
 *
 * Corti renders `tools` at the front of the prompt, so appending each loaded tool there re-bills
 * the whole prompt. Instead every announced deferred name goes upstream as a fixed stub from the
 * first request: the array then changes only when the harness announces a new tool. A real
 * definition reaches the model inline, through the rendered tool_reference. The name must still
 * be declared, because the glm47 parser drops (or grammar-constrains to a declared name) any call
 * to a name that is not. glm47 forces such a call onto the declared name sharing its longest prefix,
 * so a server whose names the harness hid (a `mcp__<server>__* (N)` row) gets no stubs at all, only
 * `mcp__<server>__CallDeferredTool`: a by-name call then lands on its own server's forwarder.
 *
 * - `{ stubbed: true, names, forwarderServers, schemas, forwarderFor }`: `names` are the stubs;
 *   `forwarderServers` get a forwarder each (every MCP server, once any is hidden); `schemas` maps
 *   each loaded deferred tool to its real input_schema (for coerceStubInput); `forwarderFor(name)`
 *   is the forwarder a call to a hidden tool goes through, or null when `name` is declared itself.
 * - `{ stubbed: false }`: deferred tools but no announcement to name them; the caller forwards
 *   them as real tools, as before.
 */
export function planDeferredTools(body) {
  const tools = Array.isArray(body?.tools) ? body.tools : [];
  const deferred = tools.filter((t) => t && t.defer_loading === true && typeof t.name === "string");
  if (!deferred.length) return null;
  const announced = announcedDeferredTools(body);
  if (!announced) return { stubbed: false };
  const hidden = new Set(announced.hiddenServers);
  const forwarded = (n) => hidden.has(serverOf(n));
  // A name that is already a real tool would be declared twice upstream.
  const real = new Set(tools.filter((t) => t && t.defer_loading !== true).map((t) => t?.name));
  const names = announced.names.filter((n) => !real.has(n) && !forwarded(n));
  // A deferred tool no announcement named still has to be callable: loaded ones first, in load
  // order, then any other the harness sent. Undeclared, glm47 would drop or reroute its calls.
  for (const n of referencedNames(body.messages))
    if (!names.includes(n) && !forwarded(n) && deferred.some((t) => t.name === n)) names.push(n);
  for (const t of deferred) if (!names.includes(t.name) && !forwarded(t.name) && t.name !== PLACEHOLDER_NAME) names.push(t.name);
  const schemas = new Map();
  for (const t of deferred) if (t.input_schema && (names.includes(t.name) || forwarded(t.name))) schemas.set(t.name, t.input_schema);
  // A model that has seen one forwarder calls the next server's too; undeclared, that lands on a stub.
  const forwarderServers = [];
  if (hidden.size)
    for (const s of [...announced.hiddenServers, ...[...announced.names, ...deferred.map((t) => t.name)].map(serverOf)])
      if (s && !forwarderServers.includes(s)) forwarderServers.push(s);
  return {
    stubbed: true,
    names,
    forwarderServers,
    schemas,
    forwarderFor: (name) =>
      forwarded(name) && !real.has(name) && !forwarderServer(name) ? forwarderName(serverOf(name)) : null,
  };
}

function allowedTypes(prop) {
  if (!prop || typeof prop !== "object") return null;
  const types = new Set();
  const add = (t) => {
    if (typeof t === "string") types.add(t);
    else if (Array.isArray(t)) t.forEach(add);
  };
  add(prop.type);
  for (const k of ["anyOf", "oneOf"]) if (Array.isArray(prop[k])) for (const s of prop[k]) add(s?.type);
  if (Array.isArray(prop.enum)) for (const v of prop.enum) types.add(v === null ? "null" : typeof v);
  return types.size ? types : null;
}

/**
 * Types a stub call's arguments back from the real schema. The glm47 parser types a top-level
 * argument only from the declared schema, and a stub declares none, so every value arrives as a
 * string: a non-string property holds JSON text. A value that does not parse into an allowed type
 * stays as it is, for the harness's own input validation to report.
 */
export function coerceStubInput(input, schema) {
  const props = schema?.properties;
  if (!input || typeof input !== "object" || Array.isArray(input) || !props || typeof props !== "object") return input;
  let out = input;
  for (const [k, v] of Object.entries(input)) {
    if (typeof v !== "string") continue;
    const types = allowedTypes(props[k]);
    if (!types || types.has("string")) continue;
    let parsed;
    try {
      parsed = JSON.parse(v);
    } catch {
      continue;
    }
    const kind = parsed === null ? "null" : Array.isArray(parsed) ? "array" : typeof parsed;
    const fits = types.has(kind) || (kind === "number" && types.has("integer") && Number.isInteger(parsed));
    if (!fits) continue;
    if (out === input) out = { ...input };
    out[k] = parsed;
  }
  return out;
}

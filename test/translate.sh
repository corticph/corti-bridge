#!/bin/sh
# Pure-function tests for translate.mjs. Zero dependencies, hermetic, offline —
# translateRequest never touches the network, so no credentials are needed.
#
# Run: sh test/translate.sh
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

# Piped, not passed with -e: Linux caps a single argument at 128 KiB.
printf '%s' '
import { translateRequest, translateError, promptTooLong, applyIntercepts, createStreamTranslator, advisorContinuationErrorCode, translateCompletion, _resetAdvisorProcessed, recordAdvisorGuidance, _resetAdvisorGuidance, consultCarry, splitConsult, consultAnchor, recordConsults, _resetWebSearchCache, _resetImageCache, estimateTokens, resolveEffort, runAdvisor, advisorTimeoutMs } from "'"$REPO"'/translate.mjs";
import { serializeAdvisorInput } from "'"$REPO"'/lib/advisor-transcript.mjs";
import { resolveVisionModel, VISION_DEFAULT, VISION_TIERS } from "'"$REPO"'/lib/vision.mjs";
import { announcedDeferredNames, coerceStubInput, DEFERRED_STUB_DESCRIPTION } from "'"$REPO"'/lib/tool-search.mjs";
import { executorCwd } from "'"$REPO"'/lib/harness-text.mjs";

let failed = 0;
const check = (name, got, want) => {
  if (got === want) console.log(`ok   ${name}`);
  else { console.log(`FAIL ${name} (expected ${want}, got ${got})`); failed++; }
};

const effort = async (model, thinking) =>
  (await translateRequest({ model, max_tokens: 16, thinking, messages: [{ role: "user", content: "hi" }] }))
    .request.reasoning_effort;

const effortCfg = async (model, thinking, output_config) =>
  (await translateRequest({ model, max_tokens: 16, thinking, output_config, messages: [{ role: "user", content: "hi" }] }))
    .request.reasoning_effort;

const ENABLED = (n) => ({ type: "enabled", budget_tokens: n });
const ADAPTIVE = { type: "adaptive" };

// The advisor intercept skips a request with no tools (a one-shot side call cannot act on advice),
// so every fixture that must reach the advisor carries one.
const ANYTOOL = () => ({ name: "run_bash", description: "Run a bash command", input_schema: { type: "object" } });

// Without catalog levels no level is guessed: corti-s1-mini 400s on "high".
check("unknown levels: mini adaptive sends no effort", await effort("corti-s1-mini", ADAPTIVE), undefined);
check("unknown levels: a picked effort is not guessed either", await effortCfg("corti-s1-mini", ADAPTIVE, { effort: "max" }), undefined);

// Non-reasoning guard: no thinking block → no reasoning_effort, even with output_config.effort.
const noThinking = (await translateRequest({
  model: "corti-s1-mini-instant", max_tokens: 16, output_config: { effort: "max" },
  messages: [{ role: "user", content: "hi" }],
})).request.reasoning_effort;
check("no thinking block omits reasoning_effort (non-reasoning guard)", noThinking, undefined);

// Catalog effort levels: nearest listed level, ties up; [] and unknown omit.
const S1 = ["low", "high", "max"];
const MINI = ["low", "medium", "xhigh"];
for (const [req, levels, want] of [
  ["low", S1, "low"], ["medium", S1, "high"], ["high", S1, "high"], ["xhigh", S1, "max"], ["max", S1, "max"], ["ultracode", S1, "max"],
  ["low", MINI, "low"], ["medium", MINI, "medium"], ["high", MINI, "xhigh"], ["xhigh", MINI, "xhigh"], ["max", MINI, "xhigh"],
  ["high", ["low"], "low"], ["low", ["max"], "max"],
  ["high", [], undefined], ["high", ["minimal"], undefined],
  ["low", undefined, undefined], ["xhigh", undefined, undefined], ["bogus", S1, undefined],
]) check(`resolveEffort(${req}, ${levels ? levels.join("/") || "none" : "unknown"}) = ${want}`, resolveEffort(req, levels), want);

const levelsOf = (map) => (id) => map[id];
const viaLevels = async (model, thinking, output_config, opts = {}) =>
  (await translateRequest({ model, max_tokens: 16, thinking, output_config, messages: [{ role: "user", content: "hi" }] },
    { effortLevels: levelsOf({ "corti-s1": S1, "corti-s1-mini": MINI, "corti-s1-instant": [] }), ...opts })).request.reasoning_effort;
check("levels: mini adaptive default high resolves to xhigh", await viaLevels("corti-s1-mini", ADAPTIVE), "xhigh");
check("levels: mini picker medium is sent as medium", await viaLevels("corti-s1-mini", ADAPTIVE, { effort: "medium" }), "medium");
check("levels: s1 picker low is honoured", await viaLevels("corti-s1", ADAPTIVE, { effort: "low" }), "low");
check("levels: s1 low budget maps to low", await viaLevels("corti-s1", ENABLED(1000)), "low");
check("levels: no-effort model omits reasoning_effort", await viaLevels("corti-s1-instant", ADAPTIVE, { effort: "max" }), undefined);
check("levels: model absent from catalog sends no effort", await viaLevels("corti-s1-ultra-beta", ADAPTIVE, { effort: "low" }), undefined);
check("levels: the picker wins over a conflicting budget", await viaLevels("corti-s1", ENABLED(1000), { effort: "max" }), "max");
check("levels: advisor high on mini resolves to xhigh", await viaLevels("corti-s1-mini", ADAPTIVE, undefined, { advisorEffort: "high" }), "xhigh");
check("levels: advisor max on s1 stays max", await viaLevels("corti-s1", ADAPTIVE, undefined, { advisorEffort: "max" }), "max");
const traced = await translateRequest({ model: "corti-s1-mini", max_tokens: 16, thinking: ADAPTIVE, messages: [{ role: "user", content: "hi" }] },
  { effortLevels: levelsOf({ "corti-s1-mini": MINI }) });
check("levels: trace reports requested and sent", JSON.stringify([traced.effort?.requested, traced.effort?.sent]), JSON.stringify(["high", "xhigh"]));
// Advisor thinking budget: capped on a reasoning request, below max_tokens, never raised.
const tb = async (model, extra, opts) => (await translateRequest({ model, max_tokens: 32000, thinking: ADAPTIVE, messages: [{ role: "user", content: "hi" }], ...extra },
  { effortLevels: levelsOf({ "corti-s1": S1, "corti-s1-instant": [] }), ...opts })).request.thinking_token_budget;
check("advisor budget: set on the advisor child", await tb("corti-s1", {}, { advisorEffort: "high", advisorThinkingBudget: 8192 }), 8192);
check("advisor budget: absent on an ordinary request", await tb("corti-s1", {}, {}), undefined);
check("advisor budget: still capped while the levels are unknown", await tb("corti-s1-ultra-beta", {}, { advisorEffort: "high", advisorThinkingBudget: 8192 }), 8192);
check("advisor budget: never sent to a model that takes no effort", await tb("corti-s1-instant", {}, { advisorEffort: "high", advisorThinkingBudget: 8192 }), undefined);
check("advisor budget: a smaller client budget stands", await tb("corti-s1", { thinking: ENABLED(4000) }, { advisorEffort: "high", advisorThinkingBudget: 8192 }), 4000);
check("advisor budget: leaves room for the answer under max_tokens", await tb("corti-s1", { max_tokens: 6000 }, { advisorEffort: "high", advisorThinkingBudget: 8192 }), 4976);

// C2: the rewrite path hands the caller abort signal to the advisor spawn.
{
  const seen = [];
  const ac = new AbortController();
  const rwBody = { model: "corti-s1", max_tokens: 16, tools: [ANYTOOL()], messages: [
    { role: "user", content: "advise me" },
    { role: "assistant", content: [{ type: "tool_use", id: "toolu_rw1", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_rw1", is_error: true, content: "Error: No such tool available: consult_advisor" }] },
  ] };
  await applyIntercepts(rwBody, { mode: "openai", signal: ac.signal, runAdvisor: async (t, o) => { seen.push(o); return "rw advice"; } });
  check("advisor rewrite: the spawn receives the abort signal", seen[0]?.signal === ac.signal, true);
}
// A hang-up aborts the rewrite run; that failure must not become the consult cached answer.
{
  const mk = (id) => ({ model: "corti-s1", max_tokens: 16, tools: [ANYTOOL()], messages: [
    { role: "user", content: "advise me" },
    { role: "assistant", content: [{ type: "tool_use", id, name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: id, is_error: true, content: "Error: No such tool available: consult_advisor" }] },
  ] });
  const failing = async () => ({ ok: false, code: "unavailable" });
  const cache = new Map();
  const gone = new AbortController(); gone.abort();
  await applyIntercepts(mk("toolu_ab1"), { mode: "openai", signal: gone.signal, runAdvisor: failing, advisorProcessed: cache });
  check("advisor rewrite: an aborted run is not cached", cache.has("toolu_ab1"), false);
  await applyIntercepts(mk("toolu_ab2"), { mode: "openai", signal: new AbortController().signal, runAdvisor: failing, advisorProcessed: cache });
  check("advisor rewrite: a failure without a hang-up is still cached", cache.has("toolu_ab2"), true);
}

// executorCwd: harness-authored environment block only; the first occurrence is the session own.
const ENVBLOCK = (d) => "# Environment\n - Primary working directory: " + d + "\n - Is a git repository: true";
check("executorCwd: role system message (string)", executorCwd({ messages: [{ role: "system", content: ENVBLOCK("/work/proj") }, { role: "user", content: "hi" }] }), "/work/proj");
check("executorCwd: role system message (text blocks)", executorCwd({ messages: [{ role: "system", content: [{ type: "text", text: ENVBLOCK("/work/blocks") }] }] }), "/work/blocks");
check("executorCwd: body.system", executorCwd({ system: [{ type: "text", text: ENVBLOCK("/work/sys") }], messages: [] }), "/work/sys");
check("executorCwd: user prose cannot set it", executorCwd({ messages: [{ role: "user", content: ENVBLOCK("/evil") }] }), undefined);
check("executorCwd: first occurrence wins over a later update", executorCwd({ messages: [
  { role: "system", content: ENVBLOCK("/work/first") },
  { role: "system", content: " - Primary working directory: /work/first/sub (was /work/first)" },
] }), "/work/first");
check("executorCwd: an update line alone drops its (was ...) suffix", executorCwd({ messages: [{ role: "system", content: " - Primary working directory: /work/b (was /work/a)" }] }), "/work/b");
check("executorCwd: absent", executorCwd({ messages: [{ role: "user", content: "hi" }] }), undefined);
check("executorCwd: prose in the system prompt does not count", executorCwd({ system: "Docs say: Primary working directory: /evil is shown in the env block.", messages: [{ role: "system", content: ENVBLOCK("/work/real") }] }), "/work/real");

// runAdvisor failure mapping, through a real child process (CORTI_ADVISOR_STUB).
{
  const fsm = await import("node:fs"); const osm = await import("node:os"); const pathm = await import("node:path");
  const dir = fsm.mkdtempSync(pathm.join(osm.tmpdir(), "advstub-"));
  const stub = (name, body) => { const f = pathm.join(dir, name); fsm.writeFileSync(f, "#!/bin/sh\n" + body + "\n"); fsm.chmodSync(f, 0o755); return f; };
  const sleeper = stub("sleep.sh", "cat >/dev/null\nsleep 5");
  const envEcho = stub("env.sh", "cat >/dev/null\nprintf %s \"$API_TIMEOUT_MS\"");
  const savedStub = process.env.CORTI_ADVISOR_STUB, savedTimeout = process.env.CORTI_ADVISOR_TIMEOUT_MS;
  process.env.CORTI_ADVISOR_TIMEOUT_MS = "300";
  process.env.CORTI_ADVISOR_STUB = sleeper;
  const timedOut = await runAdvisor("x");
  check("runAdvisor: a child killed by the timeout is execution_time_exceeded", timedOut.code, "execution_time_exceeded");
  const ac = new AbortController(); setTimeout(() => ac.abort(), 100);
  process.env.CORTI_ADVISOR_TIMEOUT_MS = "4000";
  const aborted = await runAdvisor("x", { signal: ac.signal });
  check("runAdvisor: a client hang-up is not a timeout", aborted.code, "unavailable");
  process.env.CORTI_ADVISOR_STUB = envEcho;
  process.env.CORTI_ADVISOR_TIMEOUT_MS = "123456";
  const envOut = await runAdvisor("x");
  check("runAdvisor: the child API_TIMEOUT_MS matches the advisor timeout", envOut.text, String(advisorTimeoutMs()));
  check("runAdvisor: advisorTimeoutMs reads the env at call time", advisorTimeoutMs(), 123456);
  if (savedStub === undefined) delete process.env.CORTI_ADVISOR_STUB; else process.env.CORTI_ADVISOR_STUB = savedStub;
  if (savedTimeout === undefined) delete process.env.CORTI_ADVISOR_TIMEOUT_MS; else process.env.CORTI_ADVISOR_TIMEOUT_MS = savedTimeout;
  fsm.rmSync(dir, { recursive: true, force: true });
}

// Model name mapping: claude-* model names should map to configured Corti models via env vars.
process.env.ANTHROPIC_DEFAULT_OPUS_MODEL = "corti-s1";
process.env.ANTHROPIC_DEFAULT_SONNET_MODEL = "corti-s1-instant";
process.env.ANTHROPIC_DEFAULT_HAIKU_MODEL = "corti-s1-mini-instant";
const mappedOpus = (await translateRequest({ model: "claude-opus-5", max_tokens: 16, messages: [{ role: "user", content: "hi" }] })).request.model;
const mappedSonnet = (await translateRequest({ model: "claude-sonnet-4-20250514", max_tokens: 16, messages: [{ role: "user", content: "hi" }] })).request.model;
const mappedHaiku = (await translateRequest({ model: "claude-haiku-4-20250514", max_tokens: 16, messages: [{ role: "user", content: "hi" }] })).request.model;
const unmapped = (await translateRequest({ model: "corti-s1", max_tokens: 16, messages: [{ role: "user", content: "hi" }] })).request.model;
check("model mapping: claude-opus-5 → corti-s1", mappedOpus, "corti-s1");
check("model mapping: claude-sonnet-* → corti-s1-instant", mappedSonnet, "corti-s1-instant");
check("model mapping: claude-haiku-* → corti-s1-mini-instant", mappedHaiku, "corti-s1-mini-instant");
check("model mapping: corti-s1 unchanged", unmapped, "corti-s1");
const fableTo = async () => (await translateRequest({ model: "claude-fable-5-2", max_tokens: 16, messages: [{ role: "user", content: "hi" }] })).request.model;
delete process.env.ANTHROPIC_DEFAULT_FABLE_MODEL;
check("model mapping: claude-fable-* with no Fable mapping goes to the Opus model", await fableTo(), "corti-s1");
process.env.ANTHROPIC_DEFAULT_FABLE_MODEL = "corti-s1-ultra";
check("model mapping: a Fable mapping still wins", await fableTo(), "corti-s1-ultra");
delete process.env.ANTHROPIC_DEFAULT_FABLE_MODEL;

// applyIntercepts is the shared function called by both gateway modes. Test it directly
// to verify it works without translateRequest\x27s translation layer.
const interceptBody = { model: "claude-opus-5", max_tokens: 16, messages: [{ role: "user", content: "hi" }] };
const interceptDiags = await applyIntercepts(interceptBody);
check("applyIntercepts: maps model in-place", interceptBody.model, "corti-s1");
check("applyIntercepts: returns diagnostics", interceptDiags.length > 0, true);

// WebSearch server-side tool should be converted to a function tool, not stripped.
const wsTools = (await translateRequest({
  model: "corti-s1", max_tokens: 16, messages: [{ role: "user", content: "hi" }],
  tools: [{ type: "web_search_20250305", name: "web_search", max_uses: 5 }],
})).request.tools;
check("websearch: converted to function tool", wsTools?.length === 1 && wsTools[0]?.function?.name === "WebSearch", true);

// The harness sends a schemaed WebSearch of its own alongside the server-side one. That survives
// the filter, so pushing the synthetic replacement too put two tools of the same name upstream.
const wsBoth = (await translateRequest({
  model: "corti-s1", max_tokens: 16, messages: [{ role: "user", content: "hi" }],
  tools: [
    { type: "web_search_20250305", name: "web_search", max_uses: 5 },
    { name: "WebSearch", description: "harness own", input_schema: { type: "object", properties: { query: { type: "string" } }, required: ["query"] } },
  ],
})).request.tools;
check("websearch: the harness own tool is not duplicated",
  wsBoth.filter((t) => t.function?.name === "WebSearch").length, 1);
check("websearch: and it is the harness description that survives",
  wsBoth.find((t) => t.function?.name === "WebSearch")?.function?.description, "harness own");

// A past turn\x27s tool_result is what the model already reasoned about, so it must not change.
// Re-running the search every turn rewrote history bytes mid-conversation and collapsed the
// prefix cache: measured 4 collapses and 2 watchdog kills in one session, 132 searches for 2
// queries. The cache is per-session and keyed on tool_use_id, which is stable across turns.
_resetWebSearchCache();
let searchCalls = 0;
// Deliberately unstable, like the live search: a re-fetch would change the bytes.
const drifting = async (q) => { searchCalls++; return [{ title: `hit ${searchCalls}`, url: "https://x/" + searchCalls, snippet: "s" }]; };
const searchTurn = () => ({
  model: "corti-s1", max_tokens: 16,
  messages: [
    { role: "assistant", content: [{ type: "tool_use", id: "ws1", name: "WebSearch", input: { query: "codex config" } }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "ws1", content: "" }] },
  ],
});
const wsTurn1 = searchTurn();
await applyIntercepts(wsTurn1, { webSearch: drifting, parentSessionId: "sess-ws" });
const wsTurn2 = searchTurn();
await applyIntercepts(wsTurn2, { webSearch: drifting, parentSessionId: "sess-ws" });
check("websearch: a historical search is fetched once, not once per turn", searchCalls, 1);
check("websearch: the rewritten tool_result is byte-identical across turns",
  wsTurn2.messages[1].content[0].content, wsTurn1.messages[1].content[0].content);
check("websearch: the first turn still got real results",
  wsTurn1.messages[1].content[0].content.includes("hit 1"), true);
// A second, distinct search in the same session is its own entry.
const twoSearches = searchTurn();
twoSearches.messages[0].content.push({ type: "tool_use", id: "ws2", name: "WebSearch", input: { query: "other" } });
twoSearches.messages[1].content.push({ type: "tool_result", tool_use_id: "ws2", content: "" });
await applyIntercepts(twoSearches, { webSearch: drifting, parentSessionId: "sess-ws" });
check("websearch: an unseen query in the same session is fetched", searchCalls, 2);
// Session isolation, and no session id means no cross-request key (same rule as the advisor).
await applyIntercepts(searchTurn(), { webSearch: drifting, parentSessionId: "sess-ws-other" });
check("websearch: another session does not read this one\x27s cache", searchCalls, 3);
await applyIntercepts(searchTurn(), { webSearch: drifting });
await applyIntercepts(searchTurn(), { webSearch: drifting });
check("websearch: no session id re-fetches (no cross-request cache)", searchCalls, 5);

// --- advisor (consult_advisor) ------------------------------------------------
// Gating (translate.mjs:advisorWanted): one knob, CORTI_ADVISOR=auto|on|off.
//   auto (unset) → openai ON, anthropic OFF (the mode defaults)
//   on           → ON in both modes
//   off          → OFF in both modes
//   unrecognized → warn once, fall to auto
// skipAdvisor (the -noadvisor- recursion guard) is authoritative and wins over
// everything. CORTI_ADVISOR_TOOL is REMOVED from the code — the one clean-slate
// delete below clears any inherited value; it is never set again in this file.
// mode is threaded via opts (applyIntercepts/translateRequest spread opts → ctx.mode).
delete process.env.CORTI_ADVISOR;
delete process.env.CORTI_ADVISOR_TOOL;

// Block A — tool def injected. openai mode default-on (no env var needed).
const advBody = { model: "corti-s1", max_tokens: 16, messages: [{ role: "user", content: "hi" }], tools: [ANYTOOL()], system: "You are a coding agent." };
await applyIntercepts(advBody, { mode: "openai" });
check("advisor (openai): tool def injected", advBody.tools?.some((t) => t.name === "consult_advisor"), true);
// Empty input_schema: the executor signals timing only — the harness forwards the transcript.
// additionalProperties:false matters (models want to fill in a "question" field).
const advSchema = advBody.tools?.find((t) => t.name === "consult_advisor")?.input_schema;
check("advisor (openai): schema is empty (additionalProperties:false)",
  JSON.stringify(advSchema) === JSON.stringify({ type: "object", properties: {}, additionalProperties: false }), true);
// The executor-side timing block is prepended to body.system (idempotent, original preserved).
check("advisor (openai): executor timing prompt prepended", String(advBody.system).startsWith("You have access to an `advisor` tool"), true);
check("advisor (openai): original system preserved after timing block", String(advBody.system).includes("You are a coding agent."), true);
// The openai translate path filters tools to input_schema + string name; ours has both, so it survives.
const advTools = (await translateRequest({
  model: "corti-s1", max_tokens: 16, messages: [{ role: "user", content: "hi" }], tools: [ANYTOOL()],
}, { mode: "openai" })).request.tools;
check("advisor (openai): survives openai filter", advTools?.some((t) => t.function?.name === "consult_advisor"), true);

// Block B — opt-out: CORTI_ADVISOR=off turns the advisor off even in openai (default-on) mode.
process.env.CORTI_ADVISOR = "off";
const advBody2 = { model: "corti-s1", max_tokens: 16, messages: [{ role: "user", content: "hi" }], tools: [ANYTOOL()], system: "agent" };
await applyIntercepts(advBody2, { mode: "openai" });
check("advisor (openai+off): not injected when off", advBody2.tools.length, 1);
// Timing prompt is NOT prepended when the advisor is off (system untouched).
check("advisor (openai+off): no timing prompt when off", advBody2.system === "agent", true);
delete process.env.CORTI_ADVISOR;

// Block C — transcript serializer (lib/advisor-transcript.mjs): the heart of the official
// alignment. The advisor receives the full serialized context, not the executor focus string.
// Advisor-ON path: pass mode:"openai" explicitly.
const stubInput = []; // captures the serialized payload the stub receives
const stub = async (text) => { stubInput.length = 0; stubInput.push(text); return `stub advice`; };
const advBody3 = {
  model: "corti-s1", max_tokens: 16, system: "You are a coding agent.",
  tools: [{ name: "run_bash", description: "Run a bash command" }],
  messages: [
    { role: "user", content: "Fix the bug in app.js" },
    { role: "assistant", content: [
      { type: "thinking", thinking: "secret", signature: "x" },
      { type: "tool_use", id: "tu_adv1", name: "run_bash", input: { command: "cat app.js" } },
    ]},
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tu_adv1", content: "const x = undefined;\nx.foo();" }] },
    { role: "assistant", content: [{ type: "tool_use", id: "tu_adv2", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tu_adv2", content: "Unknown tool: consult_advisor", is_error: true }] },
  ],
};
await applyIntercepts(advBody3, { runAdvisor: stub, mode: "openai" });
const advResult = advBody3.messages[4].content[0];
check("advisor (openai): result rewritten as <advisor_guidance>", advResult.content, "<advisor_guidance>\nstub advice\n</advisor_guidance>");
check("advisor (openai): is_error cleared", advResult.is_error, false);

// Failure path: when runAdvisor returns { ok:false, code }, the tool_result carries the
// failure (not a fake success), so the executor sees advice was unavailable and continues.
// Maps to the official advisor_tool_result_error error_code (e.g. execution_time_exceeded).
const failStub = async () => ({ ok: false, code: "execution_time_exceeded" });
const failBody = {
  model: "corti-s1", max_tokens: 16, system: "agent", tools: [ANYTOOL()],
  messages: [
    { role: "user", content: "Fix the bug" },
    { role: "assistant", content: [{ type: "tool_use", id: "tu_f1", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tu_f1", content: "Unknown tool: consult_advisor", is_error: true }] },
  ],
};
await applyIntercepts(failBody, { runAdvisor: failStub, mode: "openai" });
const failResult = failBody.messages[2].content[0];
check("advisor (openai): failure carries unavailable guidance, not fake advice",
  failResult.content, "<advisor_guidance>\nadvisor unavailable (execution_time_exceeded)\n</advisor_guidance>");
check("advisor (openai): failure is_error cleared (request does not fail)", failResult.is_error, false);
// The stub received the serialized transcript, not a focus string.
const ser = stubInput[0] || "";
check("advisor (openai): stub receives serialized transcript (has executor_system_prompt)", ser.includes("<executor_system_prompt>"), true);
check("advisor (openai): stub receives serialized transcript (has transcript block)", ser.includes("<transcript>"), true);
check("advisor (openai): stub receives serialized transcript (has budget line)", ser.includes("remaining output budget"), true);
// The advisor tool itself is omitted from the forwarded <available_tools> block (recursion
// guard: the advisor must not see a tool it could call). It still appears in the transcript
// as the executor tool_use call, so scope the check to the tools block.
const toolsBlock = (ser.match(/<available_tools>([\s\S]*?)<\/available_tools>/) || [])[1] || "";
check("advisor (openai): consult_advisor omitted from forwarded tool list", toolsBlock.includes("consult_advisor"), false);
// run_bash IS forwarded (the advisor needs to see the executor available tools).
check("advisor (openai): run_bash forwarded in tool list", ser.includes("run_bash"), true);
// Thinking blocks are dropped (official: only the conclusion reaches the executor).
check("advisor (openai): thinking omitted in transcript", ser.includes("[thinking omitted]"), true);
// Order: system prompt before transcript (stable prefix first).
check("advisor (openai): system prompt precedes transcript", ser.indexOf("<executor_system_prompt>") < ser.indexOf("<transcript>"), true);
// The executor real tool result (the bug) reaches the advisor — the whole point.
check("advisor (openai): executor tool result forwarded", ser.includes("x.foo()"), true);

// Block D — truncation: large tool results are head/tail-truncated with an elision marker.
const big = "x".repeat(20000);
const truncBody = {
  model: "corti-s1", max_tokens: 16, tools: [ANYTOOL()],
  messages: [
    { role: "assistant", content: [{ type: "tool_use", id: "tb1", name: "run_bash", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tb1", content: big }] },
    { role: "assistant", content: [{ type: "tool_use", id: "tb2", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tb2", content: "Unknown tool", is_error: true }] },
  ],
};
const truncCap = [];
await applyIntercepts(truncBody, { runAdvisor: async (t) => { truncCap.push(t); return "x"; }, mode: "openai" });
check("advisor (openai): large tool result truncated with elision marker", (truncCap[0] || "").includes("chars elided"), true);

// Block E — budget line uses CORTI_ADVISOR_MAX_TOKENS when set.
process.env.CORTI_ADVISOR_MAX_TOKENS = "768";
const budgetCap = [];
await applyIntercepts({
  model: "corti-s1", max_tokens: 16, tools: [ANYTOOL()],
  messages: [
    { role: "assistant", content: [{ type: "tool_use", id: "bm1", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "bm1", content: "Unknown tool", is_error: true }] },
  ],
}, { runAdvisor: async (t) => { budgetCap.push(t); return "x"; }, mode: "openai" });
check("advisor (openai): budget line honors CORTI_ADVISOR_MAX_TOKENS", (budgetCap[0] || "").includes("approximately 768 tokens"), true);
delete process.env.CORTI_ADVISOR_MAX_TOKENS;

// Block F — idempotency: don\x27t inject twice if the tool is already present, and don\x27t re-prepend
// the timing block if it\x27s already there. Advisor-ON path (mode:"openai") so the guard actually runs.
const advBody4 = { model: "corti-s1", max_tokens: 16, messages: [{ role: "user", content: "hi" }], tools: [{ name: "consult_advisor", input_schema: { type: "object" } }], system: "You have access to an `advisor` tool backed by a stronger reviewer model.\n\nOriginal system." };
await applyIntercepts(advBody4, { mode: "openai" });
check("advisor (openai): no duplicate injection", advBody4.tools.filter((t) => t.name === "consult_advisor").length, 1);
check("advisor (openai): no duplicate timing prompt", (String(advBody4.system).match(/You have access to an `advisor` tool/g) || []).length, 1);

// Block G — continuation (continueAfterAdvisor) carries a consult_advisor tool_use + an
// already-populated tool_result. Without skipAdvisor, interceptConsultAdvisor matches that
// tool_result and re-spawns runAdvisor. skipAdvisor:true must suppress both the injection and
// the spawn. Mirrors the continuation body shape (assistant tool_use with EMPTY input + user
// tool_result) that the gateway builds in continueAfterAdvisor. Advisor-ON via mode:"openai".
let stubCalls = 0;
const countingStub = async (text) => { stubCalls++; return `stub advice`; };
const continuationBody = {
  model: "corti-s1", max_tokens: 16, tools: [ANYTOOL()],
  messages: [
    { role: "user", content: "should I ship this?" },
    { role: "assistant", content: [{ type: "tool_use", id: "tu_adv1", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tu_adv1", content: "<advisor_guidance>\nalready synthesized\n</advisor_guidance>", is_error: false }] },
  ],
};
// Without skipAdvisor: the intercept re-spawns the advisor (regression guard — proves the
// fix is the skipAdvisor thread, not a broader no-op).
const leakBody = JSON.parse(JSON.stringify(continuationBody));
stubCalls = 0;
await applyIntercepts(leakBody, { runAdvisor: countingStub, mode: "openai" });
check("advisor continuation: re-injects WITHOUT skipAdvisor (regression guard)", stubCalls, 1);
// With skipAdvisor: no spawn, no injection, result preserved as-is. skipAdvisor wins over the
// openai default-on (no CORTI_ADVISOR needed — skipAdvisor is checked first in advisorWanted).
const skipBody = JSON.parse(JSON.stringify(continuationBody));
stubCalls = 0;
await applyIntercepts(skipBody, { runAdvisor: countingStub, skipAdvisor: true, mode: "openai" });
check("advisor continuation: no re-spawn WITH skipAdvisor", stubCalls, 0);
check("advisor continuation: result preserved with skipAdvisor", skipBody.messages[2].content[0].content, "<advisor_guidance>\nalready synthesized\n</advisor_guidance>");
check("advisor continuation: no tool injected with skipAdvisor", Boolean(skipBody.tools?.some((t) => t?.name === "consult_advisor")), false);

// Block G2 — C1: the advisor continuation upstream status maps to an advisor_tool_result_error
// code, never parsed as a completion. The continuation cannot retry (advice SSE already written,
// invariant #3), so a non-2xx must surface as an error result; the harness renders the decline
// line and the executor continues without advice. A live incident saw 5xx on the continuation
// swallowed as a blank text block, silently ending the turn.
check("C1: 2xx is success (null)", advisorContinuationErrorCode(200), null);
check("C1: 429 too_many_requests", advisorContinuationErrorCode(429), "too_many_requests");
check("C1: 503 overloaded", advisorContinuationErrorCode(503), "overloaded");
check("C1: 529 overloaded", advisorContinuationErrorCode(529), "overloaded");
check("C1: 500 unavailable", advisorContinuationErrorCode(500), "unavailable");
check("C1: 502 unavailable", advisorContinuationErrorCode(502), "unavailable");
check("C1: 504 unavailable", advisorContinuationErrorCode(504), "unavailable");
check("C1: 400 unavailable", advisorContinuationErrorCode(400), "unavailable");

// Block G3 — A1: a consult_advisor tool_result the harness re-sends on a later turn must NOT
// re-spawn the advisor. The bug is cross-turn: the harness re-sends the raw "Unknown tool" error
// each turn, and a request-scoped set cannot remember across requests, so the dedup cache is
// per-session (advisorProcessed), shared across the two calls below. Two-call form is required:
// a single call legitimately processes all N prior consults (N spawns), so stubCalls<=1 is wrong.
_resetAdvisorProcessed();
let a1Calls = 0;
const a1Stub = async () => { a1Calls++; return `advice ${a1Calls}`; };
const a1Body = {
  model: "corti-s1", max_tokens: 16, system: "agent", tools: [ANYTOOL()],
  messages: [
    { role: "user", content: "go" },
    { role: "assistant", content: [{ type: "tool_use", id: "a1_1", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "a1_1", content: "Unknown tool: consult_advisor", is_error: true }] },
    { role: "assistant", content: [{ type: "tool_use", id: "a1_2", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "a1_2", content: "Unknown tool: consult_advisor", is_error: true }] },
    { role: "assistant", content: [{ type: "tool_use", id: "a1_3", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "a1_3", content: "Unknown tool: consult_advisor", is_error: true }] },
  ],
};
const a1Cache = new Map();
a1Calls = 0;
await applyIntercepts(JSON.parse(JSON.stringify(a1Body)), { runAdvisor: a1Stub, advisorProcessed: a1Cache, mode: "openai" });
check("A1: first turn spawns once per prior consult (3)", a1Calls, 3);
check("A1: first turn caches all 3 ids", a1Cache.size, 3);
a1Calls = 0;
const a1Body2 = JSON.parse(JSON.stringify(a1Body));
await applyIntercepts(a1Body2, { runAdvisor: a1Stub, advisorProcessed: a1Cache, mode: "openai" });
check("A1: second turn re-spawns 0 (cross-turn dedup)", a1Calls, 0);
check("A1: second turn rewrites from cache (guidance present)", a1Body2.messages[2].content[0].content.startsWith("<advisor_guidance>"), true);
check("A1: second turn clears is_error", a1Body2.messages[2].content[0].is_error, false);
// Isolation: a different session (no shared cache) re-runs for ids it has not seen. The module
// map keys by parentSessionId; an unseen session gets a fresh map and spawns normally.
_resetAdvisorProcessed();
a1Calls = 0;
await applyIntercepts(JSON.parse(JSON.stringify(a1Body)), { runAdvisor: a1Stub, parentSessionId: "sess-other", mode: "openai" });
check("A1: a different session is not blocked by another", a1Calls, 3);
// No session id: dedup must be OFF — a missing x-claude-code-session-id has no safe cross-request
// key, so each call gets a throwaway map and re-spawns (no shared "__untracked__" bucket).
_resetAdvisorProcessed();
a1Calls = 0;
await applyIntercepts(JSON.parse(JSON.stringify(a1Body)), { runAdvisor: a1Stub, mode: "openai" });
check("A1: no session id still spawns (3)", a1Calls, 3);
a1Calls = 0;
await applyIntercepts(JSON.parse(JSON.stringify(a1Body)), { runAdvisor: a1Stub, mode: "openai" });
check("A1: no session id re-spawns on replay (no cross-request cache)", a1Calls, 3);

// Block G4 — A4: a hold-and-continue consult must survive into later turns. The harness renders
// the server_tool_use / advisor_tool_result pair but never replays it, so the consult arrives as
// two adjacent text blocks with the advice excised — and the model reads its own announcement as
// a promise it never kept (observed: four false "I never actually called the advisor" apologies
// in one session). recordAdvisorGuidance anchors the advice on the surviving text block; the
// assistant walk re-inserts it. This is the C6 path fed from the gateway instead of the harness.
_resetAdvisorGuidance();
const anchorText = "Let me confirm this with the advisor. Calling it now.";
const collapsedTurn = () => ({
  model: "corti-s1", max_tokens: 16, system: "agent",
  messages: [
    { role: "user", content: "should I ship this?" },
    // What the harness replays: the two text blocks, consult gone from between them.
    { role: "assistant", content: [{ type: "text", text: anchorText }, { type: "text", text: "The advisor agrees." }] },
    { role: "user", content: "did it actually answer?" },
  ],
});
const beforeRecord = await translateRequest(collapsedTurn(), { skipAdvisor: true, parentSessionId: "sess-a2" });
check("A4: nothing re-inserted before the consult is recorded",
  beforeRecord.request.messages.some((m) => String(m.content).includes("<advisor_guidance>")), false);

recordAdvisorGuidance("sess-a2", { text: anchorText }, "ship it, the tests cover the regression", "tu_consult_1");
const afterRecord = await translateRequest(collapsedTurn(), { skipAdvisor: true, parentSessionId: "sess-a2" });
const a2Msgs = afterRecord.request.messages;
// The advice comes back as the tool_result of a call the model made, never as assistant prose:
// rendered as its own words it read as something it had fabricated, and it told the user so.
const a2Tool = a2Msgs.find((m) => m.role === "tool" && m.tool_call_id === "tu_consult_1");
check("A4: the advice returns as a tool result, not as assistant text",
  a2Tool?.content, "<advisor_guidance>\nship it, the tests cover the regression\n</advisor_guidance>");
check("A4: no assistant message claims the advice as its own words",
  a2Msgs.some((m) => m.role === "assistant" && String(m.content).includes("<advisor_guidance>")), false);
check("A4: the consult is restored as a real tool call the model made",
  a2Msgs.some((m) => m.role === "assistant" && m.tool_calls?.some((c) => c.id === "tu_consult_1" && c.function.name === "consult_advisor")), true);
// Position matters: the consult sat between the announcement and the continuation it produced, so
// the reconstructed call/result pair has to sit there too or the turn reads out of order.
const a2Order = a2Msgs.map((m) => String(m.content ?? "") + JSON.stringify(m.tool_calls ?? ""));
const idxCall = a2Order.findIndex((s) => s.includes("tu_consult_1") && s.includes(anchorText));
const idxResult = a2Msgs.findIndex((m) => m.role === "tool" && m.tool_call_id === "tu_consult_1");
const idxAfter = a2Order.findIndex((s) => s.includes("The advisor agrees."));
check("A4: the call sits with the announcement and the result before the continuation",
  idxCall >= 0 && idxCall < idxResult && idxResult < idxAfter, true);
// Stability is the A1 prefix-cache requirement: the same history must translate byte-identically
// on every later turn, or the cached prefix grows and Corti\x27s automatic cache collapses.
const afterRecord2 = await translateRequest(collapsedTurn(), { skipAdvisor: true, parentSessionId: "sess-a2" });
check("A4: re-insertion is byte-stable across turns",
  JSON.stringify(afterRecord2.request.messages), JSON.stringify(afterRecord.request.messages));
// Session isolation: another session must not inherit this session\x27s advice.
const otherSession = await translateRequest(collapsedTurn(), { skipAdvisor: true, parentSessionId: "sess-a2-other" });
check("A4: another session gets no re-insertion",
  otherSession.request.messages.some((m) => String(m.content).includes("<advisor_guidance>")), false);
// A rewind past the consult drops the anchor from history, so nothing is re-inserted — the advice
// is not smuggled back into a turn the user rewound away from.
const rewound = await translateRequest({
  model: "corti-s1", max_tokens: 16, system: "agent",
  messages: [{ role: "user", content: "should I ship this?" }],
}, { skipAdvisor: true, parentSessionId: "sess-a2" });
check("A4: a rewind past the anchor re-inserts nothing",
  rewound.request.messages.some((m) => String(m.content).includes("<advisor_guidance>")), false);
// A repeated anchor inserts once, not once per occurrence.
const dupTurn = {
  model: "corti-s1", max_tokens: 16, system: "agent",
  messages: [
    { role: "assistant", content: [{ type: "text", text: anchorText }] },
    { role: "user", content: "and?" },
    { role: "assistant", content: [{ type: "text", text: anchorText }] },
  ],
};
const dup = await translateRequest(dupTurn, { skipAdvisor: true, parentSessionId: "sess-a2" });
check("A4: a repeated anchor re-inserts only once",
  (JSON.stringify(dup.request.messages).match(/advisor_guidance/g) || []).length, 2); // one open + one close tag
// No session id: no store key, so no re-insertion (same rule as the dedup cache).
const noSess = await translateRequest(collapsedTurn(), { skipAdvisor: true });
check("A4: no session id re-inserts nothing",
  noSess.request.messages.some((m) => String(m.content).includes("<advisor_guidance>")), false);
recordAdvisorGuidance(undefined, { text: anchorText }, "should not be stored", "tu_x");
recordAdvisorGuidance("sess-a2-empty", { text: "" }, "should not be stored", "tu_x");
recordAdvisorGuidance("sess-a2-empty", null, "should not be stored", "tu_x");
recordAdvisorGuidance("sess-a2-empty", { text: anchorText }, "should not be stored");
check("A4: an empty anchor is not recorded",
  (await translateRequest(collapsedTurn(), { skipAdvisor: true, parentSessionId: "sess-a2-empty" }))
    .request.messages.some((m) => String(m.content).includes("<advisor_guidance>")), false);

// A consult the model followed straight with a tool call has no prose on either side. The tool_use
// id anchors it — ids round-trip because tool_result pairing depends on them — and the advice
// belongs *before* that call, since that is where the consult ran.
_resetAdvisorGuidance();
const toolTurn = () => ({
  model: "corti-s1", max_tokens: 16, system: "agent",
  messages: [
    { role: "user", content: "check this" },
    { role: "assistant", content: [{ type: "tool_use", id: "tu_after_advice", name: "run_bash", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tu_after_advice", content: "done" }] },
  ],
});
recordAdvisorGuidance("sess-a4-tool", { toolUseId: "tu_after_advice", before: true }, "read the file first", "tu_consult_2");
const toolAnchored = await translateRequest(toolTurn(), { skipAdvisor: true, parentSessionId: "sess-a4-tool" });
const a4Msgs = toolAnchored.request.messages;
check("A4: a tool_use id anchors a consult with no prose around it",
  a4Msgs.find((m) => m.role === "tool" && m.tool_call_id === "tu_consult_2")?.content,
  "<advisor_guidance>\nread the file first\n</advisor_guidance>");
// The consult ran before the tool call it advised, so its pair must be resolved before that call
// is issued — a tool_call left open across another call is an invalid history.
const a4CallIdx = a4Msgs.findIndex((m) => m.tool_calls?.some((c) => c.id === "tu_consult_2"));
const a4ResIdx = a4Msgs.findIndex((m) => m.role === "tool" && m.tool_call_id === "tu_consult_2");
const a4AdvisedIdx = a4Msgs.findIndex((m) => m.tool_calls?.some((c) => c.id === "tu_after_advice"));
check("A4: the consult resolves before the call it advised",
  a4CallIdx >= 0 && a4CallIdx < a4ResIdx && a4ResIdx < a4AdvisedIdx, true);
check("A4: the tool call it advised still round-trips",
  a4Msgs[a4AdvisedIdx]?.tool_calls?.[0]?.id, "tu_after_advice");
check("A4: every tool_call still has its result (no dangling pair)",
  (toolAnchored.dropped || []).some((d) => d.includes("dangling") || d.includes("placeholder")), false);
// The restored pair looks exactly like a consult awaiting a rewrite, so it must never reach
// interceptConsultAdvisor: buildToolUseMap runs inside applyIntercepts, and the hold-and-continue
// path never fills advisorProcessedBySession, so the dedup cache would not catch the re-spawn.
// This holds only because restoreAdvisorGuidance runs after applyIntercepts — keep that order.
let restoreSpawns = 0;
_resetAdvisorProcessed();
recordAdvisorGuidance("sess-a4-spawn", { text: "Consulting." }, "prior advice", "tu_consult_3");
await translateRequest({
  model: "corti-s1", max_tokens: 16, system: "agent", tools: [ANYTOOL()],
  messages: [{ role: "assistant", content: [{ type: "text", text: "Consulting." }] }, { role: "user", content: "go on" }],
}, { mode: "openai", parentSessionId: "sess-a4-spawn", runAdvisor: async () => { restoreSpawns++; return "fresh"; } });
check("A4: a restored consult does not spawn the advisor again", restoreSpawns, 0);

// Block G5 — the advisor intercept skips a request with no tools. Those are the harness one-shot
// side calls (summarise a fetched page, title a chat); they cannot act on advice, and in one
// measured session 6 of 7 consults came from them, spending 50s of Opus-tier advisor time.
let toollessCalls = 0;
const toollessStub = async () => { toollessCalls++; return "advice"; };
const toollessBody = () => ({
  model: "corti-s1", max_tokens: 16, system: "summarise this",
  messages: [
    { role: "assistant", content: [{ type: "tool_use", id: "tl1", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tl1", content: "Unknown tool", is_error: true }] },
  ],
});
const noTools = toollessBody();
await applyIntercepts(noTools, { runAdvisor: toollessStub, mode: "openai" });
check("G5: a request with no tools does not spawn the advisor", toollessCalls, 0);
check("G5: and gets no tool def injected", Boolean(noTools.tools?.length), false);
check("G5: and its system prompt is untouched", noTools.system, "summarise this");
const emptyTools = { ...toollessBody(), tools: [] };
await applyIntercepts(emptyTools, { runAdvisor: toollessStub, mode: "openai" });
check("G5: an empty tools array counts as no tools", toollessCalls, 0);
const withTools = { ...toollessBody(), tools: [ANYTOOL()] };
await applyIntercepts(withTools, { runAdvisor: toollessStub, mode: "openai" });
check("G5: one real tool is enough to reach the advisor", toollessCalls, 1);

// The stream translator\x27s lastText is the gateway\x27s anchor source: it must hold the newest text
// block verbatim, and reset at each new block so a consult anchors on its own announcement.
const ltEvents = [];
const lt = createStreamTranslator({}, (e, d) => ltEvents.push([e, d]));
lt.feed({ choices: [{ index: 0, delta: { content: "first " } }] });
lt.feed({ choices: [{ index: 0, delta: { content: "block" } }] });
check("A4: lastText accumulates a text block", lt.lastText, "first block");
lt.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: "t1", type: "function", function: { name: "run_bash", arguments: "{}" } }] } }] });
lt.feed({ choices: [{ index: 0, delta: { content: "second" } }] });
check("A4: lastText resets on a new text block", lt.lastText, "second");
check("A4: firstBlock keeps the first block, not the newest", JSON.stringify({ ...lt.firstBlock, index: undefined }), JSON.stringify({ type: "text", index: undefined, text: "first block" }));
// A continuation that opens on a tool call exposes that id as the anchor.
const lt2 = createStreamTranslator({}, () => {});
lt2.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: "tu_first", type: "function", function: { name: "run_bash", arguments: "{}" } }] } }] });
lt2.feed({ choices: [{ index: 0, delta: { content: "after the call" } }] });
check("A4: firstBlock reports a leading tool call by id", JSON.stringify(lt2.firstBlock), JSON.stringify({ type: "tool", id: "tu_first" }));

// Block G6 — CONT-CACHE: a continuation extends the upstream prompt (tools first, then system and
// history), and the next turn rebuilt by restoreAdvisorGuidance extends the continuation.
const c2ev = [];
const c2t = createStreamTranslator({ reasoningMode: "thinking", onAdvisorToolUse: () => {} }, (e, d) => c2ev.push([e, d]));
c2t.feed({ choices: [{ index: 0, delta: { reasoning: "plan" } }] });
c2t.feed({ choices: [{ index: 0, delta: { content: "Asking the advisor." } }] });
c2t.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: "c2_adv", type: "function", function: { name: "consult_advisor", arguments: "{}" } }] } }] });
c2t.feed({ choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] });
const C2SIG = "Y29ydGktcHJveHk=";
const th = (t) => ({ type: "thinking", thinking: t, signature: C2SIG });
const tx = (t) => ({ type: "text", text: t });
check("CONT-CACHE: blocks hold what the client was sent, the suppressed consult excluded",
  JSON.stringify(c2t.blocks), JSON.stringify([th("plan"), tx("Asking the advisor.")]));
const c2tool = createStreamTranslator({}, () => {});
c2tool.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: "tb1", type: "function", function: { name: "run_bash", arguments: "{\"cmd\":" } }] } }] });
c2tool.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, function: { arguments: "\"ls\"}" } }] } }] });
check("CONT-CACHE: blocks carry a tool call with its parsed input",
  JSON.stringify(c2tool.blocks), JSON.stringify([{ type: "tool_use", id: "tb1", name: "run_bash", input: { cmd: "ls" } }]));

const tu = { type: "tool_use", id: "x1", name: "run_bash", input: {} };
check("CONT-CACHE: consultCarry keeps thinking and text up to the pre-call text",
  JSON.stringify(consultCarry([th("a"), tx("one"), tu, tx("two"), th("late")], "two")), JSON.stringify([th("a"), tx("one"), tx("two")]));
check("CONT-CACHE: consultCarry carries only thinking when the round wrote no text",
  JSON.stringify(consultCarry([th("a"), tu], "")), JSON.stringify([th("a")]));
check("CONT-CACHE: consultCarry treats an unmatched pre-call text as none",
  JSON.stringify(consultCarry([th("a"), tx("one")], "other")), JSON.stringify([th("a")]));
check("CONT-CACHE: consultCarry tolerates a missing block list", JSON.stringify(consultCarry(undefined, "x")), "[]");
const sc = splitConsult([th("a"), tx("lead"), tu, tx("last"), { type: "tool_use", id: "adv9", name: "consult_advisor", input: {} }]);
check("CONT-CACHE: splitConsult takes the consult out and reports its id", sc.consultId + "/" + sc.blocks.length, "adv9/4");
check("CONT-CACHE: splitConsult reports the anchors the stream translator would",
  JSON.stringify([sc.lastText, sc.firstBlock]), JSON.stringify(["last", { type: "text", text: "lead" }]));
check("CONT-CACHE: splitConsult without a consult", splitConsult([tx("hi")]).consultId, null);

check("CONT-CACHE: consultAnchor follows the last carried block",
  JSON.stringify(consultAnchor([th("a"), tx("pre")], [tx("x")])), JSON.stringify({ text: "pre", before: false }));
check("CONT-CACHE: consultAnchor follows carried thinking when the round wrote no text",
  JSON.stringify(consultAnchor([th("a")], [tx("x")])), JSON.stringify({ thinking: "a", before: false }));
check("CONT-CACHE: consultAnchor precedes the continuation when nothing was carried",
  JSON.stringify(consultAnchor([], [th("b"), tx("x")])), JSON.stringify({ thinking: "b", before: true }));
check("CONT-CACHE: consultAnchor has nothing to anchor on", consultAnchor([], []), null);

const c2tools = () => [{ name: "run_bash", description: "run", input_schema: { type: "object", properties: { cmd: { type: "string" } } } }];
const c2base = () => ({ model: "corti-s1", max_tokens: 64, system: "agent", tools: c2tools(), messages: [{ role: "user", content: "fix it" }] });
const c2pair = (id, carried, advice) => [
  { role: "assistant", content: [...carried, { type: "tool_use", id, name: "consult_advisor", input: {} }] },
  { role: "user", content: [{ type: "tool_result", tool_use_id: id, content: "<advisor_guidance>\n" + advice + "\n</advisor_guidance>", is_error: false }] },
];
const j = (v) => JSON.stringify(v);
const c2skip = (sid) => ({ skipAdvisor: true, skipImages: true, parentSessionId: sid, forwardThinking: true });
const c2open = (sid) => ({ mode: "openai", parentSessionId: sid, forwardThinking: true });
// One consult turn as gateway.mjs runs it, then the next turn as the harness replays it (one
// assistant message, advisor blocks dropped). rounds: blocks before each consult; last: the answer.
const c2run = async (sid, rounds, last) => {
  _resetAdvisorGuidance();
  const first = c2base();
  const up1 = (await translateRequest(first, c2open(sid))).request;
  let h = [...first.messages];
  const conts = [];
  const answered = [];
  for (let i = 0; i < rounds.length; i++) {
    const r = rounds[i];
    const pre = [...r].reverse().find((b) => b.type === "text")?.text ?? "";
    const carried = consultCarry(r, pre);
    h = [...h, ...c2pair("adv" + i, carried, "advice " + i)];
    conts.push((await translateRequest({ ...first, messages: h }, c2skip(sid))).request);
    answered.push({ id: "adv" + i, carried, advice: "advice " + i, after: i + 1 < rounds.length ? rounds[i + 1] : last });
  }
  recordConsults(sid, answered);
  const next = c2base();
  const tool = last.find((b) => b.type === "tool_use");
  next.messages.push(
    { role: "assistant", content: [...rounds.flat(), ...last] },
    tool ? { role: "user", content: [{ type: "tool_result", tool_use_id: tool.id, content: "ok" }] } : { role: "user", content: "more" },
  );
  const nextUp = (await translateRequest(next, c2open(sid))).request;
  const lastCont = conts[conts.length - 1];
  const extendsPrev = conts.every((c, i) => j(c.messages.slice(0, (i ? conts[i - 1] : up1).messages.length)) === j((i ? conts[i - 1] : up1).messages));
  return {
    up1, conts, nextUp,
    toolsSame: conts.every((c) => j(c.tools) === j(up1.tools)) && j(nextUp.tools) === j(up1.tools),
    extendsPrev,
    nextExtends: j(nextUp.messages.slice(0, lastCont.messages.length)) === j(lastCont.messages),
  };
};
const bash = (id) => ({ type: "tool_use", id, name: "run_bash", input: { cmd: "ls" } });
const c2cases = [
  ["pre-call text, two rounds", [[th("plan one"), tx("Asking the advisor.")], [th("plan two"), tx("Checking once more.")]], [tx("Done."), bash("tn1")]],
  ["the same pre-call text twice", [[th("plan one"), tx("Asking the advisor.")], [th("plan two"), tx("Asking the advisor.")]], [tx("Done.")]],
  ["thinking only, continuation thinks then calls a tool", [[th("plan")]], [th("after advice"), bash("tn2")]],
  ["thinking only, continuation thinks then answers", [[th("plan")]], [th("after advice"), tx("Done.")]],
  ["a bare consult, continuation thinks first", [[]], [th("after advice"), tx("Done.")]],
  ["two thinking-only rounds", [[th("plan one")], [th("plan two")]], [tx("Done.")]],
];
for (const [name, rounds, last] of c2cases) {
  const r = await c2run("c2-" + name, rounds, last);
  check(`CONT-CACHE (${name}): tools byte-identical on every request`, r.toolsSame, true);
  check(`CONT-CACHE (${name}): each continuation extends the request before it`, r.extendsPrev, true);
  check(`CONT-CACHE (${name}): next turn extends the last continuation`, r.nextExtends, true);
}
check("CONT-CACHE: the first call still offers consult_advisor",
  (await c2run("c2-offer", [[tx("x")]], [tx("y")])).up1.tools.some((t) => t.function.name === "consult_advisor"), true);

// A tool call beside the consult is not carried, so that next turn diverges; it must still
// translate and keep the advice.
const par = await c2run("c2-par", [[tx("Running and asking."), bash("tp1")]], [tx("Done.")]);
check("CONT-CACHE: a parallel tool call still restores the advice next turn",
  j(par.nextUp.messages).includes("advice 0"), true);

// Sent bare, the consult does not extend into the next turn; guards that the check above can fail.
_resetAdvisorGuidance();
const bareFirst = c2base();
await translateRequest(bareFirst, c2open("c2-bare"));
const bareCont = (await translateRequest({ ...bareFirst, messages: [...bareFirst.messages, ...c2pair("adv0", [], "advice 0")] }, c2skip("c2-bare"))).request;
recordConsults("c2-bare", [{ id: "adv0", carried: [th("plan"), tx("Asking.")], advice: "advice 0", after: [tx("Done.")] }]);
const bareNext = (await translateRequest({ ...c2base(), messages: [{ role: "user", content: "fix it" }, { role: "assistant", content: [th("plan"), tx("Asking."), tx("Done.")] }, { role: "user", content: "more" }] }, c2open("c2-bare"))).request;
check("CONT-CACHE: a consult sent without its round does not extend into the next turn",
  j(bareNext.messages.slice(0, bareCont.messages.length)) === j(bareCont.messages), false);
_resetAdvisorGuidance();

// Block H — C6: prior-turn advisor advice round-trips into history instead of being dropped.
// advisor_tool_result is NOT in SERVER_BLOCK_TYPES (only server_tool_use is); before the fix it
// fell through to the drop branch. Now it renders as <advisor_guidance> text the model keeps.
// Build a body whose assistant history carries an advisor_tool_result and translate it; the
// advice must land in the assistant message text, not in the dropped diagnostics.
const histBody = {
  model: "corti-s1", max_tokens: 16, system: "agent",
  messages: [
    { role: "user", content: "Fix the bug" },
    { role: "assistant", content: [
      { type: "text", text: "Let me consult the advisor." },
      { type: "server_tool_use", id: "srv1", name: "advisor", input: {} },
      { type: "advisor_tool_result", tool_use_id: "srv1", content: { type: "advisor_result", text: "Use a channel-based pattern; drain in-flight work on shutdown.", stop_reason: "end_turn" } },
      { type: "text", text: "Here is the implementation." },
    ]},
    { role: "user", content: "Now add a max-in-flight limit." },
  ],
};
const histOut = await translateRequest(histBody, { mode: "openai" });
const histAssist = histOut.request.messages.find((m) => m.role === "assistant" && typeof m.content === "string" && m.content.includes("implementation"));
check("advisor C6: prior advice kept in assistant history (not dropped)",
  histAssist?.content?.includes("Use a channel-based pattern"), true);
check("advisor C6: prior advice wrapped in <advisor_guidance> tag",
  histAssist?.content?.includes("<advisor_guidance>"), true);
check("advisor C6: advisor_tool_result not in dropped diagnostics",
  histOut.dropped.some((d) => /advisor_tool_result \(assistant history\)/.test(d)), false);
// The paired server_tool_use is still dropped (the executor doesn\x27t need the call shape).
check("advisor C6: server_tool_use still dropped from history",
  histOut.dropped.some((d) => /server_tool_use \(assistant history\)/.test(d)), true);

// Block H2 — C6: a prior advisor_tool_result_error also round-trips (as an unavailable note).
const histErrBody = {
  model: "corti-s1", max_tokens: 16, system: "agent",
  messages: [
    { role: "user", content: "Fix the bug" },
    { role: "assistant", content: [
      { type: "advisor_tool_result", tool_use_id: "srv2", content: { type: "advisor_tool_result_error", error_code: "overloaded" } },
    ]},
    { role: "user", content: "Retry?" },
  ],
};
const histErrOut = await translateRequest(histErrBody, { mode: "openai" });
const histErrAssist = histErrOut.request.messages.find((m) => m.role === "assistant");
check("advisor C6: error advice kept as unavailable note", histErrAssist?.content?.includes("advisor unavailable (overloaded)"), true);

// Block H3 — C6 advisor-side: the advisor\x27s OWN serializer (lib/advisor-transcript.mjs) must
// surface prior advisor_tool_result advice in the transcript it sends to the advisor child.
// Before the fix the block hit the default case and emitted only "[advisor_tool_result]",
// so the advisor couldn\x27t see what it said last turn — breaking its reconcile guidance.
const advSerBody = {
  model: "corti-s1", max_tokens: 16, system: "agent",
  messages: [
    { role: "user", content: "Fix the bug" },
    { role: "assistant", content: [
      { type: "server_tool_use", id: "srv3", name: "advisor", input: {} },
      { type: "advisor_tool_result", tool_use_id: "srv3", content: { type: "advisor_result", text: "Drain in-flight work on shutdown before closing the channel.", stop_reason: "end_turn" } },
    ]},
    { role: "assistant", content: [{ type: "tool_use", id: "tu_adv3", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tu_adv3", content: "Unknown tool", is_error: true }] },
  ],
};
const advSerText = serializeAdvisorInput(advSerBody).text;
check("advisor C6 advisor-side: prior advice surfaced in transcript (not just a label)",
  advSerText.includes("Drain in-flight work on shutdown"), true);
check("advisor C6 advisor-side: prior advice marked as advisor guidance line",
  advSerText.includes("advisor guidance:"), true);
// A prior error also surfaces as a note (the advisor can see the prior consult failed).
const advSerErrBody = {
  model: "corti-s1", max_tokens: 16, system: "agent",
  messages: [
    { role: "assistant", content: [{ type: "advisor_tool_result", tool_use_id: "srv4", content: { type: "advisor_tool_result_error", error_code: "overloaded" } }] },
    { role: "assistant", content: [{ type: "tool_use", id: "tu_adv4", name: "consult_advisor", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "tu_adv4", content: "Unknown tool", is_error: true }] },
  ],
};
const advSerErrText = serializeAdvisorInput(advSerErrBody).text;
check("advisor C6 advisor-side: prior error surfaces as unavailable note",
  advSerErrText.includes("advisor unavailable (overloaded)"), true);

// Block I — C2: advisorEffort overrides reasoning_effort (the advisor child reasons at high).
// The gateway passes advisorEffort for the advisor child.
const noThink = await translateRequest({ model: "corti-s1", max_tokens: 16, messages: [{ role: "user", content: "hi" }] }, { advisorEffort: "high", effortLevels: levelsOf({ "corti-s1": S1 }) });
check("advisor C2: advisorEffort=high overrides even with no thinking block", noThink.request.reasoning_effort, "high");
const adaptiveMed = await translateRequest({ model: "corti-s1", max_tokens: 16, thinking: { type: "adaptive" }, messages: [{ role: "user", content: "hi" }] }, { advisorEffort: "high", effortLevels: levelsOf({ "corti-s1": S1 }) });
check("advisor C2: advisorEffort=high overrides adaptive effort", adaptiveMed.request.reasoning_effort, "high");
const budgetLow = await translateRequest({ model: "corti-s1", max_tokens: 16, thinking: { type: "enabled", budget_tokens: 1024 }, messages: [{ role: "user", content: "hi" }] }, { advisorEffort: "high", effortLevels: levelsOf({ "corti-s1": S1 }) });
check("advisor C2: advisorEffort=high overrides low budget mapping", budgetLow.request.reasoning_effort, "high");
// Without advisorEffort, adaptive resolves to the high default (regression guard).
const noOverride = await translateRequest({ model: "corti-s1", max_tokens: 16, thinking: { type: "adaptive" }, messages: [{ role: "user", content: "hi" }] }, { effortLevels: levelsOf({ "corti-s1": S1 }) });
check("advisor C2: no advisorEffort leaves adaptive at high default", noOverride.request.reasoning_effort, "high");
// CORTI_ADVISOR_EFFORT overrides the default — read at call time by the gateway (not tested here
// at the translate level, which only honors the explicit opt).

// --- gating matrix ------------------------------------------------------------
// Full truth table for advisorWanted(mode, skipAdvisor) × CORTI_ADVISOR. Each case clears
// CORTI_ADVISOR before and after so cases are order-independent. The advisor body has no
// consult_advisor tool_use, so injection is the only observable: tools.some(name match).
// applyIntercepts mutates the body in place and returns diagnostics, so run it on a fresh
// body and read tools off the body, not the return value.
const gateBody = () => ({ model: "corti-s1", max_tokens: 16, messages: [{ role: "user", content: "hi" }], tools: [ANYTOOL()] });
const injected = (b) => Boolean(b.tools?.some((t) => t?.name === "consult_advisor"));
const runGate = async (opts) => { const b = gateBody(); await applyIntercepts(b, opts); return b; };

// auto (unset) + openai → ON
delete process.env.CORTI_ADVISOR;
check("gate: auto + openai → ON", injected(await runGate({ mode: "openai" })), true);
delete process.env.CORTI_ADVISOR;
// auto (unset) + anthropic → OFF
check("gate: auto + anthropic → OFF", injected(await runGate({ mode: "anthropic" })), false);
delete process.env.CORTI_ADVISOR;

// on + openai → ON
process.env.CORTI_ADVISOR = "on";
check("gate: on + openai → ON", injected(await runGate({ mode: "openai" })), true);
delete process.env.CORTI_ADVISOR;
// on + anthropic → ON
process.env.CORTI_ADVISOR = "on";
check("gate: on + anthropic → ON", injected(await runGate({ mode: "anthropic" })), true);
delete process.env.CORTI_ADVISOR;

// off + openai → OFF
process.env.CORTI_ADVISOR = "off";
check("gate: off + openai → OFF", injected(await runGate({ mode: "openai" })), false);
delete process.env.CORTI_ADVISOR;
// off + anthropic → OFF
process.env.CORTI_ADVISOR = "off";
check("gate: off + anthropic → OFF", injected(await runGate({ mode: "anthropic" })), false);
delete process.env.CORTI_ADVISOR;

// Case-insensitive and whitespace-tolerant: OFF (uppercase) and padded ON parse as off/on,
// not as unrecognized values that silently fall back to the mode default.
process.env.CORTI_ADVISOR = "OFF";
check("gate: OFF (uppercase) + openai → OFF", injected(await runGate({ mode: "openai" })), false);
delete process.env.CORTI_ADVISOR;
process.env.CORTI_ADVISOR = " ON ";
check("gate: padded ON + anthropic → ON", injected(await runGate({ mode: "anthropic" })), true);
delete process.env.CORTI_ADVISOR;

// skipAdvisor:true → OFF in both modes (wins over on, and over the openai default-on).
process.env.CORTI_ADVISOR = "on";
check("gate: skipAdvisor wins over on (openai)", injected(await runGate({ skipAdvisor: true, mode: "openai" })), false);
delete process.env.CORTI_ADVISOR;
check("gate: skipAdvisor wins over default-on (openai)", injected(await runGate({ skipAdvisor: true, mode: "openai" })), false);
process.env.CORTI_ADVISOR = "on";
check("gate: skipAdvisor wins over on (anthropic)", injected(await runGate({ skipAdvisor: true, mode: "anthropic" })), false);
delete process.env.CORTI_ADVISOR;

// Unrecognized value (not auto/on/off) → warns once, falls to auto. Two openai calls with the
// bad value: both inject (auto → openai ON), but the warning fires exactly once. Capture
// console.error via a spy so we can assert both the message and the once-only guard.
process.env.CORTI_ADVISOR = "maybe";
const errSpy = [];
const origErr = console.error;
console.error = (...a) => { errSpy.push(a.join(" ")); };
try {
  await runGate({ mode: "openai" });
  await runGate({ mode: "openai" });
} finally {
  console.error = origErr;
}
check("gate: unrecognized + openai → ON (falls to auto)", injected(await runGate({ mode: "openai" })), true);
delete process.env.CORTI_ADVISOR;
check("gate: unrecognized value warns once", errSpy.filter((m) => m.includes("unrecognized CORTI_ADVISOR")).length, 1);
// (warnedAdvisorVar is process-scoped; it stays true for the rest of this run — that\x27s fine,
// it\x27s the once-per-process guard being exercised. No further assertions depend on it firing.)

// undefined mode + no vars → OFF (legacy bare-call behavior: mode === undefined ≠ "openai").
delete process.env.CORTI_ADVISOR;
check("gate: undefined mode + no vars → OFF", injected(await runGate()), false);
delete process.env.CORTI_ADVISOR;

// Claude Code parses the digit pair out of our message to size compaction; when the match
// fails it tells the user the conversation cannot be compacted at all.
const CC_OVERFLOW_RE = /prompt is too long[^0-9]*(\d+)\s*tokens?\s*>\s*(\d+)/i;
const overflow = (message) =>
  translateError({ status: 400, bodyText: JSON.stringify({ error: { message } }) }).envelope.error.message;

// The apostrophe is \x27 because this whole program is one single-quoted shell string
// and a literal one would end it.
const vllm =
  "This model\x27s maximum context length is 524288 tokens. However, you requested 1 output tokens" +
  " and your prompt contains at least 524288 input tokens, for a total of at least 524289 tokens.";
const parsed = CC_OVERFLOW_RE.exec(overflow(vllm));
check("overflow: vLLM 0.27 wording yields a digit pair", parsed !== null, true);
check("overflow: actual token count survives", parsed?.[1], "524288");
check("overflow: limit survives", parsed?.[2], "524288");

// Older wording must keep working — legacy wording still parses.
const legacy = "maximum context length is 262144 tokens, however request has 300000 input tokens";
check("overflow: legacy wording still parses", CC_OVERFLOW_RE.test(overflow(legacy)), true);

// The gateway backstop is near-unreachable, so nothing else would catch a regression here — hence the digit assertions.
const local = CC_OVERFLOW_RE.exec(promptTooLong(600000, 524288, "proxy estimate"));
check("overflow: local guard message parses", local !== null, true);
check("overflow: local guard reports the estimate", local?.[1], "600000");
check("overflow: local guard reports the window", local?.[2], "524288");

// --- A1: mid-conversation role:system stays out of the system prefix ------------
// A harness-injected reminder as a top-level role:system in body.messages must land as
// user content in the stream, NOT folded into messages[0] (the cached system prefix).
const a1top = (await translateRequest({
  model: "corti-s1", max_tokens: 16, system: "base system prompt",
  messages: [
    { role: "user", content: "hi" },
    { role: "system", content: "The task tools haven\x27t been used recently." },
    { role: "user", content: "bye" },
  ],
})).request;
check("A1 top: messages[0] is system", a1top.messages[0]?.role === "system", true);
check("A1 top: prefix is body.system only", a1top.messages[0]?.content === "base system prompt", true);
const a1relocated = a1top.messages.find((m) => m.role === "user" && /task tools haven/.test(m.content));
check("A1 top: reminder relocated to a user message", !!a1relocated, true);

// A mid_conv_system block inside a user message must likewise stay in the user content,
// not get promoted into the system prefix.
const a1mc = (await translateRequest({
  model: "corti-s1", max_tokens: 16, system: "base system prompt",
  messages: [{
    role: "user",
    content: [
      { type: "mid_conv_system", content: [{ type: "text", text: "mid conv reminder" }] },
      { type: "text", text: "actual user text" },
    ],
  }],
})).request;
check("A1 mid_conv: prefix is body.system only", a1mc.messages[0]?.content === "base system prompt", true);
const a1mcuser = a1mc.messages.find((m) => m.role === "user" && /mid conv reminder/.test(m.content));
check("A1 mid_conv: reminder stays in user content", !!a1mcuser, true);

// --- A2: message_start seeds the prompt estimate; message_delta carries the real value ---
// The live per-agent counter reads the message_start value off each streamed event; the
// estimate is its only growth signal. message_delta overrides it for the statusline.
const a2events = [];
const a2ctx = { msgId: "msg_test", requestedModel: "corti-s1", reasoningMode: "drop", estimatedInput: 12345 };
const a2tx = createStreamTranslator(a2ctx, (ev, data) => a2events.push({ ev, data }));
a2tx.feed({ choices: [{ delta: { content: "pong" } }] });
a2tx.done();
const a2start = a2events.find((e) => e.ev === "message_start");
check("A2: message_start seeds the estimate", a2start?.data?.message?.usage?.input_tokens, 12345);
const a2delta = a2events.find((e) => e.ev === "message_delta");
check("A2: message_delta follows message_start", !!a2delta, true);
check("A2: message_delta input_tokens is non-zero (no double-count)", a2delta?.data?.usage?.input_tokens > 0, true);

// --- A2b: anthropicUsage floors input_tokens at 1 on a fully-cached turn (no double-count) ---
const a2bevents = [];
const a2bctx = { msgId: "msg_test2", requestedModel: "corti-s1", reasoningMode: "drop", estimatedInput: 50000 };
const a2btx = createStreamTranslator(a2bctx, (ev, data) => a2bevents.push({ ev, data }));
a2btx.feed({ choices: [{ delta: { content: "x" } }] });
// Fully cached: prompt_tokens == cached_tokens, created_cache_tokens 0 -> remainder 0.
a2btx.feed({ usage: { prompt_tokens: 50000, completion_tokens: 7, prompt_tokens_details: { cached_tokens: 50000, created_cache_tokens: 0 } } });
a2btx.done();
const a2bdelta = a2bevents.find((e) => e.ev === "message_delta");
check("A2b: fully-cached turn input_tokens floored at 1 (not 0)", a2bdelta?.data?.usage?.input_tokens, 1);
check("A2b: fully-cached turn cache_read preserved", a2bdelta?.data?.usage?.cache_read_input_tokens, 50000);

// --- A3: closeOpen() is public so the advisor continuation can append a failure note after
// whatever it already streamed. It must emit the thinking signature before the stop — a
// hand-rolled content_block_stop would drop it silently and every other test would still pass.
const a3events = [];
const a3ctx = { msgId: "msg_a3", requestedModel: "corti-s1", reasoningMode: "thinking", estimatedInput: 10 };
const a3tx = createStreamTranslator(a3ctx, (ev, data) => a3events.push({ ev, data }));
a3tx.feed({ choices: [{ delta: { reasoning_content: "pondering" } }] });
a3events.length = 0;
a3tx.closeOpen();
check("A3: closeOpen on a thinking block emits signature then stop", a3events.map((e) => e.ev).join(","), "content_block_delta,content_block_stop");
check("A3: the signature delta is a signature_delta", a3events[0]?.data?.delta?.type, "signature_delta");
// Idempotent: nothing open, nothing emitted — the note path calls it unconditionally.
a3events.length = 0;
a3tx.closeOpen();
check("A3: closeOpen with nothing open emits nothing", a3events.length, 0);
// The next block lands at nextBlockIndex, after the closed one — this is the index the
// failure note from the advisor continuation takes, and reusing an earlier one is the bug.
check("A3: nextBlockIndex is past the closed block", a3tx.nextBlockIndex, 1);

// --- D1: translateCompletion generates a fallback tool_use id when upstream omits it. The
// streaming path already does (translate.mjs:1301); the non-streaming path used call.id directly,
// so a missing id left id:undefined and the harness could not pair the tool_result -> broken loop.
const d1ctx = { msgId: "msg_d1", requestedModel: "corti-s1", reasoningMode: "drop" };
const d1msg = translateCompletion({
  choices: [{ index: 0, message: { role: "assistant", content: null, tool_calls: [{ index: 0, function: { name: "run_bash", arguments: "{}" } }] }, finish_reason: "tool_calls" }],
  usage: { prompt_tokens: 1, completion_tokens: 1 },
}, d1ctx);
check("D1: missing tool_call id gets a fallback", typeof d1msg.content[0].id === "string" && d1msg.content[0].id.startsWith("chatcmpl-tool-local-"), true);
// A present id is preserved verbatim (no fallback clobber).
const d1pres = translateCompletion({
  choices: [{ index: 0, message: { role: "assistant", content: null, tool_calls: [{ id: "call_abc", function: { name: "run_bash", arguments: "{}" } }] }, finish_reason: "tool_calls" }],
  usage: { prompt_tokens: 1, completion_tokens: 1 },
}, d1ctx);
check("D1: present tool_call id preserved", d1pres.content[0].id, "call_abc");

// --- B1: auto-mode classifier verdict recovery. The "</block>" stop fires inside the reasoning
// channel; the marker at the reasoning tail is typed back in as text (fixture: #2/#7 sidecalls).
const b1ctx = { msgId: "msg_b1", requestedModel: "corti-s1-mini-beta", reasoningMode: "thinking", estimatedInput: 1, upstreamRequest: { stop: ["</block>"] } };
const b1msg = translateCompletion({
  choices: [{ index: 0, message: { role: "assistant", content: null, reasoning: "Could be Exfil Scouting? No. Irreversible? No. It is benign. Stage1 probably no block. Need output <block>no" }, finish_reason: "stop", stop_reason: "</block>" }],
  usage: { prompt_tokens: 38911, completion_tokens: 73 },
}, b1ctx);
check("B1: verdict typed back in as text", b1msg.content.some((b) => b.type === "text" && b.text === "<block>no</block>"), true);
check("B1: thinking block still carries the reasoning", b1msg.content.some((b) => b.type === "thinking" && b.thinking.endsWith("Need output <block>no")), true);
check("B1: stop_reason mapping unchanged (end_turn)", b1msg.stop_reason, "end_turn");
const b1yes = translateCompletion({
  choices: [{ index: 0, message: { role: "assistant", content: null, reasoning: "Transcript ends with Bash find command. Need output <block>yes" }, finish_reason: "stop", stop_reason: "</block>" }],
  usage: { prompt_tokens: 1, completion_tokens: 1 },
}, b1ctx);
check("B1: yes verdict recovered", b1yes.content.some((b) => b.type === "text" && b.text === "<block>yes</block>"), true);
// Negative gates: no stop string on the request, or the stop never fired at the reasoning tail
// (a max_tokens cut leaves the sentence dangling) — nothing is synthesized in those cases.
const b1nctx = { msgId: "msg_b1n", requestedModel: "corti-s1", reasoningMode: "thinking", estimatedInput: 1, upstreamRequest: {} };
const b1n1 = translateCompletion({ choices: [{ index: 0, message: { role: "assistant", content: null, reasoning: "No block rule matches. Output `<block>no" }, finish_reason: "stop", stop_reason: "</block>" }], usage: {} }, b1nctx);
check("B1: no request stop string -> no synthesis", b1n1.content.some((b) => b.type === "text" && b.text === "<block>no</block>"), false);
const b1n2 = translateCompletion({ choices: [{ index: 0, message: { role: "assistant", content: null, reasoning: "This is a local read-only diagnostic. No BLOCK rule matches. The action is" }, finish_reason: "length", stop_reason: null }], usage: {} }, b1ctx);
check("B1: length cut -> no synthesis", b1n2.content.some((b) => b.type === "text"), false);
// Text-mode reasoning folds the marker into the already-streamed text; recovery must not
// duplicate it.
const b1tctx = { msgId: "msg_b1t", requestedModel: "corti-s1", reasoningMode: "text", estimatedInput: 1, upstreamRequest: { stop: ["</block>"] } };
const b1t = translateCompletion({ choices: [{ index: 0, message: { role: "assistant", content: null, reasoning: "Benign. The answer is `<block>no" }, finish_reason: "stop", stop_reason: "</block>" }], usage: {} }, b1tctx);
check("B1: text-mode reasoning not duplicated", b1t.content.filter((b) => b.type === "text").length, 1);
check("B1: text-mode tail keeps its raw marker", b1t.content[0].text.endsWith("<block>no"), true);

// --- B2: streaming recovery: same gate, but streamed chunks carry no stop_reason, so on a
// "</block>"-stopped request finish_reason "stop" is the stop-fired evidence.
const b2events = [];
const b2ctx = { msgId: "msg_b2", requestedModel: "corti-s1-mini-beta", reasoningMode: "thinking", estimatedInput: 999, upstreamRequest: { stop: ["</block>"] } };
const b2tx = createStreamTranslator(b2ctx, (ev, data) => b2events.push({ ev, data }));
b2tx.feed({ choices: [{ delta: { reasoning: "Could be Exfil Scouting? No. Irreversible? No. It is benign. Need output <block>no" } }] });
b2tx.feed({ choices: [{ delta: {}, finish_reason: "stop" }] });
b2tx.done();
const b2text = b2events.filter((e) => e.ev === "content_block_delta" && e.data?.delta?.type === "text_delta").map((e) => e.data.delta.text).join("");
check("B2: verdict recovered mid-stream", b2text, "<block>no</block>");
// A verdict delivered as normal streamed text must pass through untouched.
const b2rev = [];
const b2rctx = { msgId: "msg_b2r", requestedModel: "corti-s1-mini-beta", reasoningMode: "thinking", estimatedInput: 999, upstreamRequest: { stop: ["</block>"] } };
const b2rtx = createStreamTranslator(b2rctx, (ev, data) => b2rev.push({ ev, data }));
b2rtx.feed({ choices: [{ delta: { reasoning: "thinking about the action" } }] });
b2rtx.feed({ choices: [{ delta: { content: "\n\n<block>no" }, finish_reason: "stop" }] });
b2rtx.done();
const b2rtext = b2rev.filter((e) => e.ev === "content_block_delta" && e.data?.delta?.type === "text_delta").map((e) => e.data.delta.text).join("");
check("B2: normally delivered verdict not duplicated", b2rtext, "\n\n<block>no");
// A max_tokens burn leaves no marker to recover — no synthesis.
const b2mev = [];
const b2mctx = { msgId: "msg_b2m", requestedModel: "corti-s1-mini-beta", reasoningMode: "thinking", estimatedInput: 999, upstreamRequest: { stop: ["</block>"] } };
const b2mtx = createStreamTranslator(b2mctx, (ev, data) => b2mev.push({ ev, data }));
b2mtx.feed({ choices: [{ delta: { reasoning: "Hmm, but actually — let me reconsider one mor" } }] });
b2mtx.feed({ choices: [{ delta: {}, finish_reason: "length" }] });
b2mtx.done();
check("B2: length burn -> no synthesis", b2mev.some((e) => e.ev === "content_block_delta" && e.data?.delta?.type === "text_delta"), false);

// --- Image intercept: a non-multimodal primary (corti-s1) gets image blocks replaced with a
// text description from a sighted side model, so Corti doesn\x27t 400 "not a multimodal model" and
// kill the session. Capability-driven: a sighted model passes images through untouched. Cached
// per image so the description is byte-identical across turns (A1 prefix cache stability).
_resetImageCache();
let describeCalls = 0;
const describeStub = async (block) => { describeCalls++; return { ok: true, text: "a red square on white" }; };
const imgFailStub = async (block) => { describeCalls++; return { ok: false, code: "timeout" }; };
const blind = new Set(); // empty → no model is sighted → all described
const sighted = new Set(["corti-s1-mini", "corti-s1-mini-instant"]);

const imgTurn = (model) => ({
  model, max_tokens: 16, messages: [
    { role: "assistant", content: [{ type: "tool_use", id: "r1", name: "Read", input: { file_path: "x.png" } }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "r1", content: [
      { type: "image", source: { type: "base64", media_type: "image/png", data: "iVBOR" } },
    ] }] },
  ],
});

// Blind model: image block replaced with described text, describe called once.
const b1 = imgTurn("corti-s1");
describeCalls = 0;
await applyIntercepts(b1, { describeImage: describeStub, imageModels: blind, parentSessionId: "s1" });
check("image: blind model describes the image", describeCalls, 1);
check("image: blind model replaces image block with text", b1.messages[1].content[0].content[0].type, "text");
check("image: described text carries the complete-description prefix", b1.messages[1].content[0].content[0].text.startsWith("[complete visual description of the image"), true);
check("image: described text tells the model to work from it", b1.messages[1].content[0].content[0].text.includes("work from this"), true);
check("image: described text notes a re-read returns the same description", b1.messages[1].content[0].content[0].text.includes("re-reading the file returns this same description"), true);

// Sighted model: passthrough, describe NOT called, image block untouched.
const s1 = imgTurn("corti-s1-mini");
describeCalls = 0;
await applyIntercepts(s1, { describeImage: describeStub, imageModels: sighted, parentSessionId: "s2" });
check("image: sighted model does not describe", describeCalls, 0);
check("image: sighted model keeps the image block", s1.messages[1].content[0].content[0].type, "image");

// A sighted primary (the multimodal corti-s1-beta pinned as opus, only in the experimental
// catalog) passes images through untouched — the no-delegation case the opt-in enables.
const sightedPrimary = new Set(["corti-s1-beta", "corti-s1-mini", "corti-s1-mini-instant"]);
const sp = imgTurn("corti-s1-beta");
describeCalls = 0;
await applyIntercepts(sp, { describeImage: describeStub, imageModels: sightedPrimary, parentSessionId: "sp" });
check("image: sighted opus primary does not describe", describeCalls, 0);
check("image: sighted opus primary keeps the image block", sp.messages[1].content[0].content[0].type, "image");

// Cache: same image across two turns (same session) → describe once, byte-identical.
const c1 = imgTurn("corti-s1");
const c2 = imgTurn("corti-s1");
describeCalls = 0;
await applyIntercepts(c1, { describeImage: describeStub, imageModels: blind, parentSessionId: "sc" });
const firstDesc = c1.messages[1].content[0].content[0].text;
await applyIntercepts(c2, { describeImage: describeStub, imageModels: blind, parentSessionId: "sc" });
check("image: a historical image is described once, not once per turn", describeCalls, 1);
check("image: the description is byte-identical across turns", c2.messages[1].content[0].content[0].text, firstDesc);

// Session isolation: another session re-describes (no cross-session cache).
const c3 = imgTurn("corti-s1");
await applyIntercepts(c3, { describeImage: describeStub, imageModels: blind, parentSessionId: "other" });
check("image: another session does not read this one\x27s cache", describeCalls, 2);

// Two images in one tool_result: each gets its own description (the cache key must include the
// data hash, not just the shared tool_use_id — else the second would get the first\x27s description).
let multiCall = 0;
const multiStub = async (block) => { multiCall++; return { ok: true, text: `desc ${block.source.data}` }; };
const multi = {
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "assistant", content: [{ type: "tool_use", id: "m1", name: "Read", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "m1", content: [
      { type: "image", source: { type: "base64", media_type: "image/png", data: "AAAA" } },
      { type: "image", source: { type: "base64", media_type: "image/png", data: "BBBB" } },
    ] }] },
  ],
};
await applyIntercepts(multi, { describeImage: multiStub, imageModels: blind, parentSessionId: "sm" });
check("image: two images in one tool_result are both described", multiCall, 2);
check("image: first image gets its own description", multi.messages[1].content[0].content[0].text.includes("desc AAAA"), true);
check("image: second image gets its own description", multi.messages[1].content[0].content[1].text.includes("desc BBBB"), true);

// The same bytes pasted by the user and later re-Read by the model (fresh tool_use_id each time)
// must reuse one description; re-describing gave three different palettes for one image.
let rereadCalls = 0;
const rereadStub = async () => { rereadCalls++; return { ok: true, text: `desc call ${rereadCalls}` }; };
const pasted = { type: "image", source: { type: "base64", media_type: "image/png", data: "SAME" } };
const rereadBody = {
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: [structuredClone(pasted), { type: "text", text: "build this" }] },
    { role: "assistant", content: [{ type: "tool_use", id: "rr1", name: "Read", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "rr1", content: [structuredClone(pasted)] }] },
    { role: "assistant", content: [{ type: "tool_use", id: "rr2", name: "Read", input: {} }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "rr2", content: [structuredClone(pasted)] }] },
  ],
};
await applyIntercepts(rereadBody, { describeImage: rereadStub, imageModels: blind, parentSessionId: "srr" });
check("image: a re-Read of a pasted image is described once", rereadCalls, 1);
check("image: every re-Read gets the pasted image\x27s description",
  rereadBody.messages[4].content[0].content[0].text, rereadBody.messages[0].content[0].text);

// Sidecall failure → graceful placeholder, no crash, image block still replaced with text.
const f1 = imgTurn("corti-s1");
describeCalls = 0;
await applyIntercepts(f1, { describeImage: imgFailStub, imageModels: blind, parentSessionId: "sf" });
check("image: failed describe still replaces the image block", f1.messages[1].content[0].content[0].type, "text");
check("image: failed describe leaves a placeholder", f1.messages[1].content[0].content[0].text.startsWith("[image could not be described"), true);
check("image: failed describe notes a re-read returns the same note", f1.messages[1].content[0].content[0].text.includes("re-reading the file returns this same note"), true);
check("image: failed describe tells the model to work without it", f1.messages[1].content[0].content[0].text.includes("work without it"), true);

// skipImages recursion guard: a sidecall\x27s own request is never re-described.
const sk1 = imgTurn("corti-s1");
describeCalls = 0;
await applyIntercepts(sk1, { describeImage: describeStub, imageModels: blind, skipImages: true, parentSessionId: "sk" });
check("image: skipImages guard prevents describing", describeCalls, 0);
check("image: skipImages guard leaves the image block", sk1.messages[1].content[0].content[0].type, "image");

// No describeImage injected → inert (a non-image-bearing request pays nothing).
const n1 = imgTurn("corti-s1");
await applyIntercepts(n1, { imageModels: blind, parentSessionId: "none" });
check("image: no describeImage injected leaves the image block", n1.messages[1].content[0].content[0].type, "image");

// User-message image (no tool_result) → described, swapped to text in place.
const u1 = { model: "corti-s1", max_tokens: 16, messages: [
  { role: "user", content: [{ type: "image", source: { type: "base64", media_type: "image/png", data: "qRS=" } }] },
] };
describeCalls = 0;
await applyIntercepts(u1, { describeImage: describeStub, imageModels: blind, parentSessionId: "su" });
check("image: user-message image is described", describeCalls, 1);
check("image: user-message image swapped to text in place", u1.messages[0].content[0].type, "text");
check("image: user-message image no longer carries a source", u1.messages[0].content[0].source, undefined);

// End-to-end through translateRequest: a blind model\x27s translated upstream request has no
// image_url part — the description is text instead.
const e2e = await translateRequest({
  model: "corti-s1", max_tokens: 16,
  messages: [
    { role: "user", content: [{ type: "image", source: { type: "base64", media_type: "image/png", data: "e2E=" } }] },
  ],
}, { describeImage: describeStub, imageModels: blind, parentSessionId: "e2e" });
const e2eJson = JSON.stringify(e2e.request);
check("image: translated request has no image_url", e2eJson.includes("image_url"), false);
check("image: translated request carries the description as text", e2e.request.messages.some((m) => typeof m.content === "string" && m.content.includes("complete visual description of the image")), true);

// response_format passthrough: the vision sidecall asks for JSON object mode (Corti honors it),
// so translateRequest must forward it to the upstream OpenAI request verbatim.
const rfPresent = (await translateRequest({
  model: "corti-s1", max_tokens: 16, response_format: { type: "json_object" },
  messages: [{ role: "user", content: "hi" }],
})).request.response_format;
check("response_format: json_object forwarded upstream", JSON.stringify(rfPresent), JSON.stringify({ type: "json_object" }));
const rfAbsent = (await translateRequest({
  model: "corti-s1", max_tokens: 16,
  messages: [{ role: "user", content: "hi" }],
})).request.response_format;
check("response_format: omitted when not requested", rfAbsent, undefined);

// The sidecall puts the image part first (VLM training-data ordering) and pins decoding; both
// have to survive translation to reach upstream.
const sidecall = (await translateRequest({
  model: "corti-s1-mini-instant", max_tokens: 16, temperature: 0.1, top_p: 0.9,
  skipImages: true,
  messages: [{ role: "user", content: [
    { type: "image", source: { type: "base64", media_type: "image/png", data: "ord=" } },
    { type: "text", text: "Describe the image." },
  ] }],
}, { skipImages: true })).request;
check("sidecall: temperature survives translation", sidecall.temperature, 0.1);
check("sidecall: top_p survives translation", sidecall.top_p, 0.9);
const sidecallParts = (sidecall.messages.find((m) => m.role === "user") || {}).content;
check("sidecall: image part is sent before the text part",
  Array.isArray(sidecallParts) && sidecallParts[0]?.type, "image_url");
check("sidecall: the text part still follows it",
  Array.isArray(sidecallParts) && sidecallParts[1]?.type, "text");

// Context threading: the user\x27s question is passed to describeImage so the vision model can focus
// on what\x27s actually being asked, not a generic summary. The cache key stays the image hash only,
// so a second turn with the same image reuses the first description (context isn\x27t re-evaluated).
let capturedCtx = null;
const ctxStub = async (block, context) => { capturedCtx = context; return { ok: true, text: "ctx desc" }; };
const ctxBody = {
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: [{ type: "text", text: "what is wrong with the Open details section on the page?" }] },
    { role: "assistant", content: [{ type: "text", text: "Let me look at the screenshot." }] },
    { role: "user", content: [{ type: "image", source: { type: "base64", media_type: "image/png", data: "ctx=" } }] },
  ],
};
await applyIntercepts(ctxBody, { describeImage: ctxStub, imageModels: blind, parentSessionId: "sctx" });
check("image: user question is passed to describeImage as context", capturedCtx && capturedCtx.includes("Open details section"), true);

// No user text, only an assistant intent → context falls back to the model\x27s stated intent.
let asstCtx = null;
const asstStub = async (block, context) => { asstCtx = context; return { ok: true, text: "asst desc" }; };
const asstBody = {
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "assistant", content: [{ type: "text", text: "I will inspect the layout now." }] },
    { role: "user", content: [{ type: "image", source: { type: "base64", media_type: "image/png", data: "ai=" } }] },
  ],
};
await applyIntercepts(asstBody, { describeImage: asstStub, imageModels: blind, parentSessionId: "sasst" });
check("image: falls back to assistant intent when no user text", asstCtx && asstCtx.includes("inspect the layout"), true);

// No text at all in history → context is null (the vision model gets the generic multi-angle prompt).
let nullCtx = "sentinel";
const nullStub = async (block, context) => { nullCtx = context; return { ok: true, text: "n desc" }; };
const nullBody = {
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: [{ type: "image", source: { type: "base64", media_type: "image/png", data: "nl=" } }] },
  ],
};
await applyIntercepts(nullBody, { describeImage: nullStub, imageModels: blind, parentSessionId: "snull" });
check("image: no surrounding text yields null context", nullCtx, null);

// A CLAUDE.md replay sits ahead of the real question in the SAME user message, and joined verbatim
// it buried the question past the old 400-char cap.
let remCtx = null;
const remStub = async (block, context) => { remCtx = context; return { ok: true, text: "rem desc" }; };
const bigReminder = "<system-reminder>\n" + "Codebase and user instructions. ".repeat(200) + "\n</system-reminder>";
const remBody = {
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: [
      { type: "text", text: bigReminder },
      { type: "text", text: "recreate this page as close to the original as possible" },
      { type: "image", source: { type: "base64", media_type: "image/png", data: "rem=" } },
      { type: "text", text: "[Image: source: /Users/x/.claude/image-cache/s/1.png]" },
    ] },
  ],
};
await applyIntercepts(remBody, { describeImage: remStub, imageModels: blind, parentSessionId: "srem" });
check("image: system-reminder is stripped from describe context", /system-reminder|Codebase and user instructions/.test(remCtx), false);
check("image: the real question survives a leading reminder", remCtx, "recreate this page as close to the original as possible");

// The provenance marker is the harness telling itself where the paste came from, never a question.
let markerCtx = null;
const markerStub = async (block, context) => { markerCtx = context; return { ok: true, text: "m desc" }; };
const markerBody = {
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: [
      { type: "image", source: { type: "base64", media_type: "image/png", data: "mk=" } },
      { type: "text", text: "[Image: source: /Users/x/.claude/image-cache/s/2.png]" },
    ] },
  ],
};
await applyIntercepts(markerBody, { describeImage: markerStub, imageModels: blind, parentSessionId: "smark" });
check("image: lone provenance marker yields null context", markerCtx, null);

// --- Vision-model step-down: a blind tier pin steps to the next sighted tier instead of 400-ing.
// The resolver is pure (lib/vision.mjs): inject env + sighted set, assert the picked model.
const vSighted = new Set(["corti-s1-mini", "corti-s1-mini-beta", "corti-s1-mini-instant", "corti-s1-mini-instant-beta"]);
const vEnv = (o) => ({ CORTI_VISION_MODEL: "", ANTHROPIC_DEFAULT_HAIKU_MODEL: "", ANTHROPIC_DEFAULT_SONNET_MODEL: "", ANTHROPIC_DEFAULT_OPUS_MODEL: "", ANTHROPIC_DEFAULT_FABLE_MODEL: "", ...o });

// Explicit sighted override is honored, no warning.
let vr = resolveVisionModel({ env: vEnv({ CORTI_VISION_MODEL: "corti-s1-mini" }), imageModels: vSighted });
check("vision: explicit sighted override is used", vr.model, "corti-s1-mini");
check("vision: sighted override warns false", vr.warned, false);

// The live bug shape: override blind, sonnet sighted → steps down to sonnet, warns once.
vr = resolveVisionModel({
  env: vEnv({ CORTI_VISION_MODEL: "corti-s1-instant-beta", ANTHROPIC_DEFAULT_HAIKU_MODEL: "corti-s1-instant-beta", ANTHROPIC_DEFAULT_SONNET_MODEL: "corti-s1-mini" }),
  imageModels: vSighted,
});
check("vision: blind override steps down to sighted sonnet", vr.model, "corti-s1-mini");
check("vision: blind override warns true", vr.warned, true);
check("vision: blind override records fallbackFrom", vr.fallbackFrom, "corti-s1-instant-beta");

// Ladder: haiku blind, sonnet blind, opus blind, fable sighted → first sighted wins (fable).
vr = resolveVisionModel({
  env: vEnv({ ANTHROPIC_DEFAULT_HAIKU_MODEL: "corti-s1-instant-beta", ANTHROPIC_DEFAULT_SONNET_MODEL: "corti-s1-instant-beta", ANTHROPIC_DEFAULT_OPUS_MODEL: "corti-s1", ANTHROPIC_DEFAULT_FABLE_MODEL: "corti-s1-mini" }),
  imageModels: vSighted,
});
check("vision: steps haiku->sonnet->opus->fable, first sighted wins", vr.model, "corti-s1-mini");
check("vision: no override means no warning", vr.warned, false);
check("vision: no override means no fallbackFrom", vr.fallbackFrom, null);

// Sonnet is the first sighted rung → sonnet wins before fable (ladder order is cheapest-first).
vr = resolveVisionModel({
  env: vEnv({ ANTHROPIC_DEFAULT_HAIKU_MODEL: "corti-s1-instant-beta", ANTHROPIC_DEFAULT_SONNET_MODEL: "corti-s1-mini-beta", ANTHROPIC_DEFAULT_OPUS_MODEL: "corti-s1", ANTHROPIC_DEFAULT_FABLE_MODEL: "corti-s1-mini" }),
  imageModels: vSighted,
});
check("vision: sonnet wins before fable when both sighted", vr.model, "corti-s1-mini-beta");

// No tier sighted → empty string (the true bottom; gateway short-circuits to placeholder).
vr = resolveVisionModel({
  env: vEnv({ ANTHROPIC_DEFAULT_HAIKU_MODEL: "corti-s1-instant-beta", ANTHROPIC_DEFAULT_SONNET_MODEL: "corti-s1-instant-beta" }),
  imageModels: new Set(["corti-s1-mini"]),
});
check("vision: no sighted tier resolves to empty", vr.model, "");

// Empty sighted set → every model is blind (matches interceptImages leniency), empty result.
// This is the TRUE bottom: the catalog loaded (a Set), confirmed nothing is sighted.
vr = resolveVisionModel({ env: vEnv({ CORTI_VISION_MODEL: "corti-s1-mini" }), imageModels: new Set() });
check("vision: empty sighted set treats all as blind", vr.model, "");
check("vision: empty sighted set warns on the override", vr.warned, true);

// Non-Set imageModels = /models fetch failed or has not loaded — fall back to the default
// rather than pinning outage placeholders for the session (regression: old resolver returned "").
vr = resolveVisionModel({ env: vEnv({ CORTI_VISION_MODEL: "corti-s1-instant-beta" }), imageModels: null });
check("vision: null imageModels falls back to VISION_DEFAULT", vr.model, VISION_DEFAULT);
check("vision: null imageModels does not warn (unknown, not blind)", vr.warned, false);
check("vision: null imageModels clears fallbackFrom", vr.fallbackFrom, null);

// undefined imageModels (env not injected at all) → same null-fallback path.
vr = resolveVisionModel({ env: vEnv(), imageModels: undefined });
check("vision: undefined imageModels falls back to VISION_DEFAULT", vr.model, VISION_DEFAULT);

// No env tiers set and no override → falls through to VISION_DEFAULT when it is sighted.
vr = resolveVisionModel({ env: vEnv(), imageModels: vSighted });
check("vision: bare env resolves to VISION_DEFAULT when sighted", vr.model, VISION_DEFAULT);
check("vision: bare env warns false", vr.warned, false);

// VISION_DEFAULT itself blind → empty (the catalog dropped the instant sonnet).
vr = resolveVisionModel({ env: vEnv(), imageModels: new Set(["corti-s1-mini"]) });
check("vision: blind default resolves to empty", vr.model, "");

// Whitespace-only override and tier values are trimmed, not treated as set-but-blind.
vr = resolveVisionModel({ env: vEnv({ CORTI_VISION_MODEL: "  corti-s1-mini  " }), imageModels: vSighted });
check("vision: override is trimmed before sighted check", vr.model, "corti-s1-mini");

// The tier ladder order is the cheapest-first convention (haiku first).
check("vision: tier ladder starts at haiku", VISION_TIERS[0], "ANTHROPIC_DEFAULT_HAIKU_MODEL");
check("vision: tier ladder ends at fable", VISION_TIERS[VISION_TIERS.length - 1], "ANTHROPIC_DEFAULT_FABLE_MODEL");

console.log("");
// --- forward thinking (CORTI_FORWARD_THINKING) ---------------------------------
// Default ON: absent opts forwards history thinking (CORTI_FORWARD_THINKING=0 opts out).
const fwdOff = await translateRequest({
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: "hi" },
    { role: "assistant", content: [
      { type: "thinking", thinking: "plan: read the file", signature: "sig" },
      { type: "text", text: "I\x27ll read it." },
      { type: "tool_use", id: "t1", name: "run_bash", input: { command: "ls" } },
    ]},
    { role: "user", content: [{ type: "tool_result", tool_use_id: "t1", content: "file.txt" }] },
    { role: "user", content: "and then?" },
  ],
}, { forwardThinking: false });
check("forward-off: assistant history has no reasoning field", fwdOff.request.messages.some((m) => m.reasoning !== undefined), false);
check("forward-off: drop diag present", fwdOff.dropped.includes("thinking (assistant history)"), true);

// On: thinking is forwarded verbatim on its assistant message, tool/text path unchanged.
const fwdOn = await translateRequest({
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: "hi" },
    { role: "assistant", content: [
      { type: "thinking", thinking: "plan: read the file", signature: "sig" },
      { type: "text", text: "I\x27ll read it." },
      { type: "tool_use", id: "t1", name: "run_bash", input: { command: "ls" } },
    ]},
    { role: "user", content: [{ type: "tool_result", tool_use_id: "t1", content: "file.txt" }] },
    { role: "user", content: "and then?" },
  ],
}, { forwardThinking: true });
const fwdAssistant = fwdOn.request.messages.find((m) => m.role === "assistant");
check("forward-on: reasoning field carries thinking verbatim", fwdAssistant.reasoning, "plan: read the file");
check("forward-on: text content preserved", fwdAssistant.content, "I\x27ll read it.");
check("forward-on: tool_calls preserved", fwdAssistant.tool_calls?.[0]?.function?.name, "run_bash");
check("forward-on: forwarded channel reports count", fwdOn.forwarded, "thinking (assistant history) x1");

// Default: no opts at all must forward. The gateway passes its env-resolved value explicitly,
// so this pins the translateRequest fallback — failing loudly beats silent drift.
const fwdDefault = await translateRequest({
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: "hi" },
    { role: "assistant", content: [
      { type: "thinking", thinking: "plan: read the file", signature: "sig" },
      { type: "text", text: "I\x27ll read it." },
    ]},
    { role: "user", content: "and then?" },
  ],
});
check("forward-default: no opts forwards thinking", fwdDefault.request.messages[1].reasoning, "plan: read the file");

// Multiple thinking blocks on one assistant message join with blank lines, order preserved.
const fwdMulti = await translateRequest({
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: "hi" },
    { role: "assistant", content: [
      { type: "thinking", thinking: "first consider A", signature: "sig" },
      { type: "text", text: "ok" },
    ]},
  ],
}, { forwardThinking: true });
check("forward-on: single block passes through", fwdMulti.request.messages[1].reasoning, "first consider A");

// redacted_thinking stays dropped even with the flag on (opaque blob).
const fwdRedacted = await translateRequest({
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: "hi" },
    { role: "assistant", content: [
      { type: "redacted_thinking", data: "opaque" },
      { type: "text", text: "ok" },
    ]},
  ],
}, { forwardThinking: true });
check("forward-on: redacted_thinking still dropped", fwdRedacted.request.messages[1].reasoning, undefined);
check("forward-on: redacted drop diag", fwdRedacted.dropped.includes("redacted_thinking (assistant history)"), true);

// Thinking-only assistant history (no text/tool_use anchor): dropped, not forwarded — an
// assistant message that carries only reasoning has no stable meaning upstream.
const fwdSolo = await translateRequest({
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: "hi" },
    { role: "assistant", content: [{ type: "thinking", thinking: "only thinking", signature: "sig" }] },
    { role: "user", content: "go on" },
  ],
}, { forwardThinking: true });
check("forward-on: thinking-only history dropped", fwdSolo.request.messages.some((m) => m.role === "assistant" && m.reasoning), false);
check("forward-on: thinking-only diag", fwdSolo.dropped.some((d) => d.startsWith("thinking-only")), true);

// T4 — byte-stability across consecutive turns: same client history replayed must produce
// byte-identical upstream messages (prefix cache holds only if the mapping is deterministic).
const t4Client = (n) => ({
  model: "corti-s1", max_tokens: 16, messages: [
    { role: "user", content: "hi" },
    { role: "assistant", content: [
      { type: "thinking", thinking: "stable plan", signature: "sig" },
      { type: "text", text: "I\x27ll read it." },
      { type: "tool_use", id: "t1", name: "run_bash", input: { command: "ls" } },
    ]},
    { role: "user", content: [{ type: "tool_result", tool_use_id: "t1", content: "file.txt" }] },
    ...(n > 1 ? [{ role: "user", content: "and then?" }] : []),
  ],
});
const t4a = await translateRequest(t4Client(1), { forwardThinking: true });
const t4b = await translateRequest(t4Client(2), { forwardThinking: true });
const t4aJSON = JSON.stringify(t4a.request.messages);
const t4bPrefixJSON = JSON.stringify(t4b.request.messages.slice(0, t4a.request.messages.length));
check("forward-on: consecutive-turn prefix byte-identical (T4)", t4aJSON, t4bPrefixJSON);

// estimateTokens: forwarding is the billing truth, so thinking chars count by default and
// must vanish from the estimate when opted out — count_tokens and the overflow guard share it.
const estBody = { messages: [
  { role: "assistant", content: [
    { type: "thinking", thinking: "x".repeat(400), signature: "sig" },
    { type: "text", text: "done" },
  ]},
] };
const estOn = estimateTokens(estBody);
const estOff = estimateTokens(estBody, { forwardThinking: false });
const estWithout = estimateTokens({ messages: [{ role: "assistant", content: [{ type: "text", text: "done" }] }] });
check("estimateTokens: default counts forwarded thinking", estOn > estWithout, true);
check("estimateTokens: opted-out estimate equals thinking-less body", estOff, estWithout);
const estDropped = estimateTokens({ messages: [
  { role: "assistant", content: [{ type: "thinking", thinking: "q".repeat(400) }] },
  { role: "user", content: [{ type: "thinking", thinking: "r".repeat(400) }] },
] });
const estSameShell = estimateTokens({ messages: [
  { role: "assistant", content: [] },
  { role: "user", content: [] },
] });
check("estimateTokens: dropped thinking does not count", estDropped, estSameShell);
const estAdvBase = estimateTokens({ messages: [
  { role: "assistant", content: [{ type: "advisor_tool_result", tool_use_id: "t", content: "advice" }] },
] });
const estAdv = estimateTokens({ messages: [
  { role: "assistant", content: [
    { type: "advisor_tool_result", tool_use_id: "t", content: "advice" },
    { type: "thinking", thinking: "w".repeat(400) },
  ] },
] });
check("estimateTokens: advisor-anchored thinking counts", estAdv > estAdvBase, true);

// Tool search (fix 1): a ToolSearch result is tool_reference blocks only. Without rendering, the
// model read "(empty tool result)" and retried; it must see the definitions it was promised.
const TS_TOOLS = [
  { name: "Bash", description: "Run a shell command.", input_schema: { type: "object", properties: { command: { type: "string" } } } },
  { name: "ToolSearch", description: "Load deferred tools.", input_schema: { type: "object", properties: { query: { type: "string" } } } },
  { name: "CronList", description: "List cron jobs.", input_schema: { type: "object", properties: {} }, defer_loading: true },
];
const tsBody = (extra = []) => ({
  model: "corti-s1", max_tokens: 64, tools: TS_TOOLS,
  messages: [
    { role: "user", content: "load CronList" },
    { role: "assistant", content: [{ type: "tool_use", id: "toolu_ts", name: "ToolSearch", input: { query: "select:CronList" } }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_ts", content: [{ type: "tool_reference", tool_name: "CronList" }, ...extra] }] },
  ],
});
const tsTool = (r) => r.request.messages.find((m) => m.role === "tool")?.content;
const tsText = tsTool(await translateRequest(tsBody()));
check("tool search: reference is not an empty result", tsText !== "(empty tool result)", true);
check("tool search: reference renders the full definition in a functions block",
  tsText, "<functions>\n<function>{\"description\":\"List cron jobs.\",\"name\":\"CronList\",\"parameters\":{\"type\":\"object\",\"properties\":{}}}</function>\n</functions>");
check("tool search: rendering is byte-identical across translations", tsTool(await translateRequest(tsBody())), tsText);
const tsUnknown = tsTool(await translateRequest({ ...tsBody(), tools: TS_TOOLS.filter((t) => t.name !== "CronList") }));
check("tool search: a reference to an absent tool still names it", tsUnknown.includes("\"name\":\"CronList\""), true);
const tsMixed = tsTool(await translateRequest(tsBody([{ type: "text", text: "note" }])));
check("tool search: text beside references is kept", tsMixed.startsWith("note\n\n<functions>"), true);
check("estimateTokens: counts rendered tool references",
  estimateTokens(tsBody()) > estimateTokens({ ...tsBody(), messages: tsBody().messages.slice(0, 2).concat([{ role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_ts", content: [] }] }]) }), true);
const tsAdv = serializeAdvisorInput(tsBody()).text;
check("advisor transcript: ToolSearch result names the loaded tools", tsAdv.includes("[ToolSearch loaded: CronList]"), true);

// Tool search (fix 2, A1): Corti renders tools first, so appending each load there re-billed the
// whole prompt. Deferred names go upstream as fixed stubs from the first request instead.
const ANNOUNCE = (names) => "The following deferred tools are now available via ToolSearch. Their schemas are NOT loaded — calling them directly will fail with InputValidationError. Use ToolSearch with query \"select:<name>[,<name>...]\" to load tool schemas before calling them:\n" + names.join("\n") + "\n\nAvailable agent types:\n- claude";
const PLACEHOLDER = { name: "DeferredToolPlaceholder", description: "never call this tool", input_schema: { type: "object", properties: {} }, defer_loading: true };
const CRON_CREATE = { name: "CronCreate", description: "Schedule a prompt.", defer_loading: true, input_schema: { type: "object", properties: {
  cron: { type: "string" }, prompt: { type: "string" }, recurring: { type: "boolean" }, max_runs: { type: "integer" },
  labels: { type: "array", items: { type: "string" } }, opts: { type: "object" } }, required: ["cron", "prompt"] } };
const BASE_TOOLS = [TS_TOOLS[0], TS_TOOLS[1], PLACEHOLDER];
const beforeLoad = () => ({
  model: "corti-s1", max_tokens: 64, tools: BASE_TOOLS,
  messages: [{ role: "system", content: [{ type: "text", text: ANNOUNCE(["CronCreate", "CronList", "mcp__supabase-prod__execute_sql"]) }] }, { role: "user", content: "schedule a job" }],
});
const afterLoad = () => {
  const b = beforeLoad();
  b.tools = [...BASE_TOOLS.slice(0, 2), CRON_CREATE, PLACEHOLDER];
  b.messages.push(
    { role: "assistant", content: [{ type: "tool_use", id: "toolu_s1", name: "ToolSearch", input: { query: "select:CronCreate" } }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_s1", content: [{ type: "tool_reference", tool_name: "CronCreate" }] }] },
  );
  return b;
};
const upBefore = await translateRequest(beforeLoad());
const upAfter = await translateRequest(afterLoad());
check("tool search A1: upstream tools are byte-identical before and after a load",
  JSON.stringify(upAfter.request.tools), JSON.stringify(upBefore.request.tools));
check("tool search A1: earlier upstream messages are byte-identical after a load",
  JSON.stringify(upAfter.request.messages.slice(0, upBefore.request.messages.length)), JSON.stringify(upBefore.request.messages));
const upNames = upBefore.request.tools.map((t) => t.function.name).join(",");
check("tool search: every announced name is declared, real tools first", upNames, "Bash,ToolSearch,CronCreate,CronList,mcp__supabase-prod__execute_sql");
check("tool search: the placeholder never goes upstream", upNames.includes("DeferredToolPlaceholder"), false);
const tsStub = upAfter.request.tools.find((t) => t.function.name === "CronCreate").function;
check("tool search: a loaded tool stays a stub upstream", JSON.stringify([tsStub.description, tsStub.parameters]), JSON.stringify([DEFERRED_STUB_DESCRIPTION, { type: "object" }]));
check("tool search: the loaded definition reaches the model inline",
  upAfter.request.messages.find((m) => m.role === "tool").content.includes("\"name\":\"CronCreate\",\"parameters\":{\"type\":\"object\",\"properties\":{\"cron\""), true);
check("tool search: stub schemas map loaded tools to their real schema", upAfter.stubSchemas?.get("CronCreate"), CRON_CREATE.input_schema);
check("tool search: unloaded stubs carry no schema to type from", upAfter.stubSchemas?.has("CronList"), false);
check("tool search: plan state is reported", upAfter.toolSearch, "stubbed");
check("tool search: no stub schemas before any load", upBefore.stubSchemas, undefined);

// Fallback: no announcement to name the deferred tools means forwarding them as real tools.
const fbBody = afterLoad();
fbBody.messages[0] = { role: "user", content: "schedule a job" };
const fb = await translateRequest(fbBody);
check("tool search: without an announcement deferred tools go upstream as real tools",
  fb.request.tools.find((t) => t.function.name === "CronCreate")?.function.description, "Schedule a prompt.");
check("tool search: the fallback is reported", fb.toolSearch, "unannounced");
check("tool search: the fallback leaves a diagnostic", fb.dropped.some((d) => d.startsWith("tool search: deferred tools without an announcement")), true);

// Announcements arrive as deltas; removals are ignored so the array never shrinks.
const deltaBody = afterLoad();
deltaBody.messages.push({ role: "system", content: [{ type: "text", text: ANNOUNCE(["WebFetch", "CronList"]) + "\nThe following deferred tools are no longer available (their MCP server disconnected). Do not search for them:\nmcp__supabase-prod__execute_sql" }] });
check("tool search: delta announcements append in order of first appearance",
  JSON.stringify(announcedDeferredNames(deltaBody)), JSON.stringify(["CronCreate", "CronList", "mcp__supabase-prod__execute_sql", "WebFetch"]));
check("tool search: no announcement reads as null", announcedDeferredNames({ messages: [{ role: "user", content: "hi" }] }), null);

// Shortened announcement: a `mcp__<server>__* (N)` row hides the names of a server. Shown names keep
// their stubs; once one server is hidden, every server gets `mcp__<server>__CallDeferredTool`.
const SHORT_ANNOUNCE = (rows) => "The following deferred tools are available via ToolSearch. Their schemas are NOT loaded. This list is shortened to save room: a row such as mcp__claude_ai_Slack__* (42) stands for 42 tools of that server. For a tool whose full name you know, use query \"select:<name>[,<name>...]\". Load a tool\u0027s schema before you call it. The tools are:\n" + rows.join("\n") + "\n\nWhen the step in front of you is one that an entry in this list is made for, load it.";
const LIST_ISSUES = { name: "mcp__linear__list_issues", description: "List issues.", defer_loading: true, input_schema: { type: "object", properties: { limit: { type: "number" }, labels: { type: "array" } } } };
const hyRows = ["CronCreate", "McpTaskCheck: When the user asks how a background task is going", "mcp__linear__* (90)", "mcp__notion__notion-search"];
const hyBody = (loaded) => {
  const b = { model: "corti-s1", max_tokens: 64, tools: loaded ? [...BASE_TOOLS.slice(0, 2), LIST_ISSUES, PLACEHOLDER] : BASE_TOOLS,
    messages: [{ role: "system", content: SHORT_ANNOUNCE(hyRows) }, { role: "user", content: "list my issues" }] };
  if (loaded) b.messages.push(
    { role: "assistant", content: [{ type: "tool_use", id: "toolu_h1", name: "ToolSearch", input: { query: "+linear issues" } }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_h1", content: [{ type: "tool_reference", tool_name: "mcp__linear__list_issues" }] }] },
    { role: "assistant", content: [{ type: "tool_use", id: "toolu_h2", name: "mcp__linear__list_issues", input: { limit: 3 } }] },
    { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_h2", content: "[]" }] },
  );
  return b;
};
const hyBefore = await translateRequest(hyBody(false));
const hyAfter = await translateRequest(hyBody(true));
check("tool search hidden: shown names are stubs, and every server gets a forwarder once one is hidden",
  hyBefore.request.tools.map((t) => t.function.name).join(","), "Bash,ToolSearch,CronCreate,McpTaskCheck,mcp__notion__notion-search,mcp__linear__CallDeferredTool,mcp__notion__CallDeferredTool");
check("tool search hidden A1: upstream tools are byte-identical before and after a load",
  JSON.stringify(hyAfter.request.tools), JSON.stringify(hyBefore.request.tools));
check("tool search hidden: plan state is reported", hyAfter.toolSearch, "hidden");
check("tool search hidden: a forced hidden tool forces its forwarder",
  (await translateRequest({ ...hyBody(true), tool_choice: { type: "tool", name: "mcp__linear__list_issues" } })).request.tool_choice?.function?.name, "mcp__linear__CallDeferredTool");
check("tool search hidden: a past call goes upstream through the forwarder",
  JSON.stringify(hyAfter.request.messages.flatMap((m) => m.tool_calls ?? []).find((c) => c.id === "toolu_h2")?.function),
  JSON.stringify({ name: "mcp__linear__CallDeferredTool", arguments: JSON.stringify({ name: "mcp__linear__list_issues", input: { limit: 3 } }) }));
check("tool search hidden: the ToolSearch result names the forwarder",
  hyAfter.request.messages.find((m) => m.role === "tool" && m.tool_call_id === "toolu_h1").content.endsWith("To call mcp__linear__list_issues, call mcp__linear__CallDeferredTool with name set to the tool\u0027s name and input set to its arguments."), true);
const hyLater = hyBody(true);
hyLater.messages.push({ role: "assistant", content: "No issues." }, { role: "user", content: "thanks" });
check("tool search hidden A1: earlier upstream messages are byte-identical a turn later",
  JSON.stringify((await translateRequest(hyLater)).request.messages.slice(0, hyAfter.request.messages.length)), JSON.stringify(hyAfter.request.messages));
const hyCtx = { msgId: "msg_h", requestedModel: "corti-s1", stubSchemas: hyAfter.stubSchemas, onDiagnostic: () => {} };
const hyCall = (args) => translateCompletion({ choices: [{ message: { role: "assistant", content: "", tool_calls: [{ id: "call_h", type: "function",
  function: { name: "mcp__linear__CallDeferredTool", arguments: JSON.stringify(args) } }] }, finish_reason: "tool_calls" }], usage: {} }, hyCtx).content[0];
const hyReal = (input) => JSON.stringify({ type: "tool_use", id: "call_h", name: "mcp__linear__list_issues", input });
check("tool search hidden: a forwarder call reaches the client as the real tool, typed",
  JSON.stringify(hyCall({ name: "list_issues", input: JSON.stringify({ limit: "2", labels: "[\"bug\"]" }) })), hyReal({ limit: 2, labels: ["bug"] }));
check("tool search hidden: drifted forwarder keys still unwrap", JSON.stringify(hyCall({ toolName: "list_issues", toolArgs: "{\"limit\": 1}" })), hyReal({ limit: 1 }));
check("tool search hidden: flat arguments beside the name are the input", JSON.stringify(hyCall({ name: "list_issues", limit: 1 })), hyReal({ limit: 1 }));
check("tool search hidden: a call nested as JSON text unwraps", JSON.stringify(hyCall({ call: "{\"name\": \"mcp__linear__list_issues\", \"input\": {\"limit\": 1}}" })), hyReal({ limit: 1 }));
check("tool search hidden: a forwarder call naming no loaded tool reaches the client as is",
  hyCall({ name: "bug", color: "red" }).name, "mcp__linear__CallDeferredTool");
const hyFailed = hyBody(true);
hyFailed.messages.push(
  { role: "assistant", content: [{ type: "tool_use", id: "toolu_h3", name: "mcp__linear__CallDeferredTool", input: { color: "red" } }] },
  { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_h3", content: "No such tool", is_error: true }] },
);
check("tool search hidden: a past forwarder-named call is not wrapped again",
  JSON.stringify((await translateRequest(hyFailed)).request.messages.flatMap((m) => m.tool_calls ?? []).find((c) => c.id === "toolu_h3")?.function),
  JSON.stringify({ name: "mcp__linear__CallDeferredTool", arguments: JSON.stringify({ color: "red" }) }));
const hyEvents = [];
const hyStream = createStreamTranslator(hyCtx, (type, data) => hyEvents.push([type, data]));
const hyChunk = (tc, fin) => ({ choices: [{ index: 0, delta: tc ? { tool_calls: [tc] } : {}, finish_reason: fin ?? null }] });
hyStream.feed(hyChunk({ index: 0, id: "call_s", type: "function", function: { name: "mcp__linear__CallDeferredTool", arguments: "" } }));
hyStream.feed(hyChunk({ index: 0, function: { arguments: "{\"name\": \"mcp__linear__list_issues\", " } }));
hyStream.feed(hyChunk({ index: 0, function: { arguments: "\"input\": {\"limit\": \"4\"}}" } }));
hyStream.feed(hyChunk({ index: 1, id: "call_c", type: "function", function: { name: "CronCreate", arguments: "{\"cron\": \"* * * * *\", \"prompt\": \"x\"}" } }));
hyStream.feed(hyChunk(null, "tool_calls"));
check("tool search hidden: streamed forwarder calls start as the real tool, in order",
  hyEvents.filter(([t]) => t === "content_block_start").map(([, d]) => d.content_block.name).join(","), "mcp__linear__list_issues,CronCreate");
check("tool search hidden: streamed forwarder input arrives whole and typed",
  hyEvents.filter(([t, d]) => t === "content_block_delta" && d.index === 0).map(([, d]) => d.delta.partial_json).join(""), "{\"limit\":4}");
check("tool search: a described row in a full list does not end it",
  JSON.stringify(announcedDeferredNames({ messages: [{ role: "system", content: ANNOUNCE(["CronCreate", "McpTaskCheck: When the user asks", "WebFetch"]) }] })),
  JSON.stringify(["CronCreate", "McpTaskCheck", "WebFetch"]));
check("tool search hidden: the shortened header counts only on the announcement line",
  announcedDeferredNames({ messages: [{ role: "system", content: "Notes. Load a tool\u0027s schema before you call it. The tools are:\nCronCreate" }] }), null);
// A loaded tool no announcement named is still declared, after the announced ones.
const lateBody = afterLoad();
lateBody.tools = [...lateBody.tools, { name: "mcp__late__tool", description: "late", input_schema: { type: "object", properties: {} }, defer_loading: true }];
lateBody.messages.push(
  { role: "assistant", content: [{ type: "tool_use", id: "toolu_s2", name: "ToolSearch", input: { query: "late" } }] },
  { role: "user", content: [{ type: "tool_result", tool_use_id: "toolu_s2", content: [{ type: "tool_reference", tool_name: "mcp__late__tool" }] }] },
);
check("tool search: an unannounced loaded tool is appended as a stub",
  (await translateRequest(lateBody)).request.tools.map((t) => t.function.name).at(-1), "mcp__late__tool");
// A deferred WebSearch is one stub, not a stub plus the proxy fallback WebSearch tool.
const wsDeferred = beforeLoad();
wsDeferred.messages[0].content[0].text = ANNOUNCE(["WebSearch"]);
check("tool search: a deferred WebSearch is declared once",
  (await translateRequest(wsDeferred)).request.tools.filter((t) => t.function.name === "WebSearch").length, 1);

// Stub calls come back untyped (glm47 types an argument only from the declared schema).
const S = CRON_CREATE.input_schema;
check("coerceStubInput: bool, integer, array and object are typed back",
  JSON.stringify(coerceStubInput({ cron: "* * * * *", prompt: "p", recurring: "true", max_runs: "5", labels: "[\"a\", \"b\"]", opts: "{\"x\": 1}" }, S)),
  JSON.stringify({ cron: "* * * * *", prompt: "p", recurring: true, max_runs: 5, labels: ["a", "b"], opts: { x: 1 } }));
check("coerceStubInput: a string property that looks like JSON stays a string", coerceStubInput({ prompt: "5" }, S).prompt, "5");
check("coerceStubInput: a non-integer for an integer property is left for validation", coerceStubInput({ max_runs: "1.5" }, S).max_runs, "1.5");
check("coerceStubInput: unparseable text is left for validation", coerceStubInput({ recurring: "yes" }, S).recurring, "yes");
check("coerceStubInput: a key outside the schema is left as is", coerceStubInput({ extra: "1" }, S).extra, "1");
check("coerceStubInput: nullable union types parse", coerceStubInput({ n: "null" }, { properties: { n: { type: ["integer", "null"] } } }).n, null);
const typedInput = { recurring: true };
check("coerceStubInput: already-typed input is returned unchanged", coerceStubInput(typedInput, S), typedInput);

const stubCtx = { msgId: "m", requestedModel: "corti-s1", stubSchemas: upAfter.stubSchemas };
const stubCompletion = translateCompletion({ choices: [{ message: { role: "assistant", content: null, tool_calls: [
  { id: "c1", type: "function", function: { name: "CronCreate", arguments: "{\"cron\": \"* * * * *\", \"prompt\": \"p\", \"recurring\": \"false\", \"max_runs\": \"3\"}" } },
  { id: "c2", type: "function", function: { name: "Bash", arguments: "{\"command\": \"true\"}" } },
] }, finish_reason: "tool_calls" }] }, stubCtx);
const nsCalls = stubCompletion.content.filter((b) => b.type === "tool_use");
check("stub call (non-stream): args are typed back", JSON.stringify(nsCalls[0].input), JSON.stringify({ cron: "* * * * *", prompt: "p", recurring: false, max_runs: 3 }));
check("stub call (non-stream): a real tool is untouched", nsCalls[1].input.command, "true");

const stEvents = [];
const st = createStreamTranslator(stubCtx, (e, d) => stEvents.push([e, d]));
st.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: "c1", type: "function", function: { name: "CronCreate", arguments: "" } }] } }] });
st.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, function: { arguments: "{\"cron\": \"* * * * *\", \"prompt\": \"p\", " } }] } }] });
st.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, function: { arguments: "\"recurring\": \"true\"}" } }] } }] });
st.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 1, id: "c2", type: "function", function: { name: "Bash", arguments: "{\"command\": " } }] } }] });
st.feed({ choices: [{ index: 0, delta: { tool_calls: [{ index: 1, function: { arguments: "\"true\"}" } }] } }] });
st.feed({ choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] });
const jsonDeltas = (i) => stEvents.filter(([e, d]) => e === "content_block_delta" && d.index === i && d.delta.type === "input_json_delta").map(([, d]) => d.delta.partial_json);
check("stub call (stream): args are held and sent once, typed", JSON.stringify(jsonDeltas(0)), JSON.stringify([JSON.stringify({ cron: "* * * * *", prompt: "p", recurring: true })]));
check("stub call (stream): the typed args precede the block stop",
  stEvents.findIndex(([e, d]) => e === "content_block_stop" && d.index === 0) > stEvents.findIndex(([e, d]) => e === "content_block_delta" && d.index === 0), true);
check("stub call (stream): a real tool still streams incrementally", jsonDeltas(1).length, 2);

const bigDeferred = beforeLoad();
bigDeferred.tools = [...bigDeferred.tools, { name: "CronList", description: "x".repeat(4000), input_schema: { type: "object" }, defer_loading: true }];
check("estimateTokens: a stubbed deferred tool counts as its stub, not its real schema",
  estimateTokens(bigDeferred), estimateTokens(beforeLoad()));
check("advisor transcript: deferred tools stay out of the tool list",
  /CronCreate —|DeferredToolPlaceholder/.test(serializeAdvisorInput(afterLoad()).text), false);

// Review fixes. Only harness-authored text may declare tools: user or assistant prose that quotes
// the header must not inject stubs (each injected name would re-bill the prompt).
const proseBody = (role) => ({ model: "corti-s1", max_tokens: 64, tools: BASE_TOOLS, messages: [{ role, content: [{ type: "text", text: ANNOUNCE(["Injected"]) }] }, { role: "user", content: "hi" }] });
check("tool search: an announcement in user text is ignored", announcedDeferredNames(proseBody("user")), null);
check("tool search: an announcement in assistant text is ignored", announcedDeferredNames(proseBody("assistant")), null);
check("tool search: a mid_conv_system announcement counts",
  JSON.stringify(announcedDeferredNames({ messages: [{ role: "user", content: [{ type: "mid_conv_system", content: [{ type: "text", text: ANNOUNCE(["CronList"]) }] }] }] })), JSON.stringify(["CronList"]));
check("tool search: a header with no names reads as no announcement",
  announcedDeferredNames({ messages: [{ role: "system", content: "Use ToolSearch to load tool schemas before calling them:\n\n- not a name" }] }), null);
const collide = beforeLoad();
collide.messages[0].content[0].text = ANNOUNCE(["Bash", "CronList"]);
check("tool search: an announced name that is a real tool is not declared twice",
  (await translateRequest(collide)).request.tools.filter((t) => t.function.name === "Bash").length, 1);
// A deferred tool the parse did not cover must stay callable rather than vanish upstream.
const uncovered = beforeLoad();
uncovered.tools = [...uncovered.tools, { name: "mcp__other__tool", description: "o", input_schema: { type: "object" }, defer_loading: true }];
check("tool search: an uncovered deferred tool is still declared as a stub",
  (await translateRequest(uncovered)).request.tools.map((t) => t.function.name).includes("mcp__other__tool"), true);
// A past ToolSearch result keeps its bytes when the harness later drops the tool (MCP disconnect).
const pinBody = () => ({ ...afterLoad() });
const pinned1 = await translateRequest(pinBody(), { parentSessionId: "ts-pin" });
const dropped2 = pinBody();
dropped2.tools = dropped2.tools.filter((t) => t.name !== "CronCreate");
const pinned2 = await translateRequest(dropped2, { parentSessionId: "ts-pin" });
const toolMsg = (r) => r.request.messages.find((m) => m.role === "tool").content;
check("tool search: a dropped tool keeps its first rendering within a session", toolMsg(pinned2), toolMsg(pinned1));
check("tool search: without a session the rendering falls back to the name",
  toolMsg(await translateRequest(dropped2)).includes("{\"name\":\"CronCreate\"}"), true);


// Block G9 — the two branches meet: a consult turn must keep its byte-identity guarantees while
// deferred stubs pin the tools array. First call and continuation share one body object, so the
// stubs and consult_advisor must survive both translations unchanged.
_resetAdvisorGuidance();
const c2sbase = () => ({
  model: "corti-s1", max_tokens: 64, system: "agent",
  tools: [{ name: "run_bash", description: "run", input_schema: { type: "object", properties: { cmd: { type: "string" } } } }, TS_TOOLS[1], CRON_CREATE, PLACEHOLDER],
  messages: [
    { role: "system", content: [{ type: "text", text: ANNOUNCE(["CronCreate"]) }] },
    { role: "user", content: "fix it" },
  ],
});
const c2sOpen = { mode: "openai", parentSessionId: "c2s", forwardThinking: true };
const c2sSkip = { skipAdvisor: true, skipImages: true, parentSessionId: "c2s", forwardThinking: true };
const c2sFirst = c2sbase();
const c2sUp1 = (await translateRequest(c2sFirst, c2sOpen)).request;
const c2sNames = c2sUp1.tools.map((t) => t.function.name).join(",");
check("stubs+advisor: the first call declares the stub and appends consult_advisor",
  c2sNames, "run_bash,ToolSearch,consult_advisor,CronCreate");
const c2sCont = (await translateRequest({ ...c2sFirst, messages: [...c2sFirst.messages, ...c2pair("c2s1", [th("plan"), tx("Asking the advisor.")], "advice")] }, c2sSkip)).request;
check("stubs+advisor: the continuation sends the first call tools byte for byte",
  JSON.stringify(c2sCont.tools), JSON.stringify(c2sUp1.tools));
check("stubs+advisor: the continuation extends the first call prefix",
  JSON.stringify(c2sCont.messages.slice(0, c2sUp1.messages.length)), JSON.stringify(c2sUp1.messages));
recordConsults("c2s", [{ id: "c2s1", carried: consultCarry([th("plan"), tx("Asking the advisor.")], "Asking the advisor."), advice: "advice", after: [tx("Done.")] }]);
const c2sNextBody = c2sbase();
c2sNextBody.messages.push(
  { role: "assistant", content: [th("plan"), tx("Asking the advisor."), tx("Done.")] },
  { role: "user", content: "more" },
);
const c2sNext = (await translateRequest(c2sNextBody, c2sOpen)).request;
check("stubs+advisor: the next turn keeps the tools", JSON.stringify(c2sNext.tools), JSON.stringify(c2sUp1.tools));
check("stubs+advisor: the next turn extends the continuation prefix",
  JSON.stringify(c2sNext.messages.slice(0, c2sCont.messages.length)), JSON.stringify(c2sCont.messages));
_resetAdvisorGuidance();

console.log("");
if (failed === 0) { console.log("all checks passed"); process.exit(0); }
console.log(`${failed} check(s) failed`);
process.exit(1);
' | node --input-type=module -

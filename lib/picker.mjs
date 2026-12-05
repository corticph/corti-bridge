/**
 * Launch-time `/model` picker settings, built from Corti's catalog and passed to Claude Code as
 * `--settings` on every launch, so they follow the catalog without a setup run. The tiers stay
 * what models.env says; every other usable chat model becomes an extra row below them, and each
 * model's subtitle and effort levels come from its catalog metadata.
 */

// Same channel tokens as models.mjs: a model named with one is a beta, listed only when opted in.
const CHANNELS = new Set(["beta", "alpha", "rc", "preview", "canary"]);
// A window under 100k breaks a coding session before it gets going (as in models.mjs).
const MIN_CONTEXT = 100_000;
export const TIERS = ["opus", "sonnet", "haiku", "fable"];

const isBeta = (id) => id.toLowerCase().split("-").some((t) => CHANNELS.has(t));
const byId = (a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0);

/** A model Claude Code can drive: it calls tools. Embedding and other non-chat models list none. */
export const usable = (m) =>
  typeof m?.id === "string" && m.capabilities?.tool_call === true && !(m.max_input_tokens < MIN_CONTEXT);

const windowLabel = (n) => (n >= 1048576 && n % 1048576 === 0 ? `${n / 1048576}M` : `${Math.round(n / 1024)}k`);

/** The picker subtitle, which Claude Code also shows the model when it picks a tier for a subagent. */
export function describe(m) {
  const { reasoning, image_input: images } = m.capabilities ?? {};
  const levels = Array.isArray(m.effort?.levels) ? m.effort.levels : [];
  return [
    reasoning === true && (levels.length ? `reasoning ${levels.join("/")}` : "reasoning"),
    reasoning === false && "instant",
    images === true && "images",
    typeof m.max_input_tokens === "number" && `${windowLabel(m.max_input_tokens)} context`,
  ]
    .filter(Boolean)
    .join(" · ");
}

/**
 * CLAUDE_CODE_MODEL_CAPABILITIES: the effort levels the `/model` slider offers per model.
 * low/medium/high have no switch; the gateway maps an unlisted level onto the catalog's anyway.
 * Exact ids only: Claude Code matches a trailing `*` as a prefix, which would catch corti-s1-mini under corti-s1.
 */
export function effortCaps(models) {
  return models
    .slice()
    .sort(byId)
    .map((m) => {
      if (m.capabilities?.reasoning === false || m.effort?.supported === false) return `${m.id}=-effort`;
      const levels = Array.isArray(m.effort?.levels) ? m.effort.levels : [];
      if (!levels.length) return null;
      const has = (l) => (levels.includes(l) ? "" : "-");
      return `${m.id}=effort,${has("max")}max_effort,${has("xhigh")}xhigh_effort`;
    })
    .filter(Boolean)
    .join(";");
}

/**
 * Claude Code settings for one launch: `env` carries tier subtitles and effort levels, and
 * `modelPicker` (unless `rows` is false, when the user curates their own) lists every usable model
 * the tiers don't show. Betas appear as rows only when `experimental`; a tier keeps its subtitle either way.
 * `keep` names variables the launch already sets (the wrapper's own Fable label, a user's export),
 * which `--settings` env would otherwise override.
 * @param {object[]} catalog Corti's `/models?experimental=true` list.
 * @param {{ tiers?: Record<string, string>, experimental?: boolean, rows?: boolean, keep?: string[] }} opts
 */
export function pickerSettings(catalog, { tiers = {}, experimental = false, rows = true, keep = [] } = {}) {
  const models = catalog.filter(usable).sort(byId);
  const env = {};
  for (const tier of TIERS) {
    const m = models.find((x) => x.id === tiers[tier]);
    if (m) env[`ANTHROPIC_DEFAULT_${tier.toUpperCase()}_MODEL_DESCRIPTION`] = describe(m);
  }
  const caps = effortCaps(models);
  if (caps) env.CLAUDE_CODE_MODEL_CAPABILITIES = caps;
  for (const name of keep) delete env[name];
  const settings = { env };
  const shown = new Set(Object.values(tiers));
  const options = rows
    ? models.filter((m) => !shown.has(m.id) && (experimental || !isBeta(m.id))).map((m) => ({ model: m.id, description: describe(m) }))
    : [];
  if (options.length) settings.modelPicker = { options };
  return settings;
}

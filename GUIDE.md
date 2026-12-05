# corti-bridge — Guide

The README sells. This document explains — the translation surface, the model-ranking program, the installer, and every known trade-off and degradation. Read it when something isn't behaving the way you expected, or before you change how the gateway works.

This is a reference, not a tutorial. For install and run, see the [README](README.md).

## Table of contents

- [The translation layer](#the-translation-layer)
- [Model config](#model-config)
- [Claude Code profile](#claude-code-profile)
- [The gateway](#the-gateway)
- [Upstream failures and retries](#upstream-failures-and-retries)
- [Debug logging](#debug-logging)
- [Environment reference](#environment-reference)
- [Known degradations (openai mode)](#known-degradations-openai-mode)
- [`anthropic` mode](#anthropic-mode)
- [PATH and uninstalling](#path-and-uninstalling)
- [Install modes](#install-modes)
- [Scripted setup](#scripted-setup)

## The translation layer

`gateway.mjs` is the server (routing, phases, upstream client, logging) and `translate.mjs` holds all wire-format logic — zero dependencies. The default `openai` mode translates Anthropic Messages ⇄ OpenAI Chat Completions bidirectionally:

- **system prompt** — a string or content blocks, merged with in-conversation system entries into one system message
- **tools** — mapped to function tools; WebSearch is converted from a server-side tool to a function tool and its results intercepted via the Tavily API (with a keyless DuckDuckGo scrape fallback when `TAVILY_API_KEY` is unset or Tavily fails/rate-limits). Other server-side tools (web_fetch etc.) are stripped with no replacement.
- **model names** — mapped to configured Corti models (e.g. `claude-opus-5` → `corti-s1`)
- **tool_use / tool_result** — pairing repaired for re-wound histories; parallel tool calls round-trip byte-exact via index-keyed streaming
- **tool search** — Claude Code's ToolSearch answers with `tool_reference` blocks, which Anthropic's server expands into the referenced tool's definition and Corti does not. The translator renders each one as the `<functions><function>{…}</function></functions>` block that ToolSearch's description promises, from the request's own `tools`. Each tool's first rendering is pinned per session, so a past result keeps its bytes when the harness later drops or edits the tool (an MCP disconnect); like the other per-session stores it is in-process, and a restart re-renders from the request. Before this, the model read every search as `(empty tool result)`, retried, and called tools blind or concluded they were unavailable.
  Deferred tools go upstream as **fixed stubs**: every name the harness announced ("…to load tool schemas before calling them:", or the shortened list ending "The tools are:", plus one name per line up to a blank line, a `Name: description` row counting as its name; read each turn from harness-authored text only — `body.system`, `role: "system"` messages, `mid_conv_system` blocks — so quoted prose cannot declare tools; the harness re-announces after compaction) is declared from the first request with the same short description and `{"type":"object"}`, and the placeholder tool never goes upstream. A load therefore never changes the `tools` array, which Corti renders at the front of the prompt — before this each load re-billed it (measured: 2,835 cached of 18,393 after a load, against 18,451 of 19,017 with stubs). The name has to be declared because vLLM's `glm47` parser drops a call to an undeclared name, or grammar-constrains it onto a declared one (`corti-s1-alpha` asked for `CronDelete` returned `CronList({})`). With no properties declared, the parser returns every argument as a string, so the translator types a stub call's arguments back from the real schema (`coerceStubInput`): non-string properties are parsed from their JSON text, and a value that does not parse is left for Claude Code's own input validation. Streaming holds a stub call's arguments until the block closes, then sends them once. If deferred tools arrive with no announcement, the translator falls back to forwarding them as real tools, logs a diagnostic, and counts it in `/health` (`toolSearchUnannounced`), which `corti-bridge doctor` reports.
  For heavy MCP setups Claude Code may send a **shortened list**, where a row `mcp__<server>__* (N)` hides that server's names, so they cannot be stubbed. Such a server gets no stubs at all, only `mcp__<server>__CallDeferredTool({name, input})`: because `glm47` lands an undeclared call on the declared name sharing its longest prefix, a by-name call to a hidden tool lands on its own server's forwarder, not on another server's write tool or `Bash` (stress-tested: 36 of 48 bait calls landed on a lookalike write tool with one global forwarder, 0 of 48 with per-server ones). Once one server is hidden every MCP server gets a forwarder, since a model that has seen one forwarder calls the next server's too. Past calls to hidden tools go upstream wrapped, the ToolSearch result names the forwarder, and a forwarder call reaches Claude Code as the real `tool_use` (streaming holds it until its arguments are complete); a call naming no loaded tool reaches Claude Code unchanged, which rejects it. A full list is handled exactly as before.
- **thinking config** — Anthropic `thinking` and `output_config.effort` map to upstream `reasoning_effort` + `thinking_token_budget`. The level sent is resolved against the model's catalog `effort.levels` (fetched at boot, e.g. corti-s1 `low/high/max`, corti-s1-mini `low/medium/xhigh`): the nearest listed level, ties going up, so a level a model does not list never goes upstream (it 400s). A model listing no levels gets no `reasoning_effort`, and neither does a model the catalog does not describe or any model while the catalog is unavailable: it reasons at its own default, since a guessed level 400s on a model that does not list it. A failed catalog fetch is logged to `gateway.log` as `GET /models failed (…)`; a request that needs the catalog retries after 5 seconds while none has loaded yet and after a minute otherwise, and a loaded catalog is refreshed in the background once it is 10 minutes old (a failed refresh keeps it). A changed level is logged as `effort: high → xhigh (levels …)` in the debug diagnostics; upstream reasoning streams back as Anthropic thinking blocks. History thinking forwards to upstream as `reasoning` on assistant history messages by default — preserved thinking; `CORTI_FORWARD_THINKING=0` restores stripping (signatures are synthetic, see below). Effort (depth) and thinking (whether) are separate axes: the harness picker sends `output_config.effort` (six levels: low→ultracode), resolved against the catalog levels as above. `thinking.type: "adaptive"` enables thinking only and contributes no depth; `output_config.effort` wins over the legacy `thinking.enabled` budget mapping. `reasoning_effort` is gated on a `thinking` block being present, so a non-reasoning request (no thinking) gets no effort level. The advisor child overrides both with `CORTI_ADVISOR_EFFORT`.
- **images** — converted to `image_url` parts, including images inside tool results, which are attached as a following user message
- **auth** — whatever token the client sends is discarded; the real `CORTI_BEARER` is injected
- **`/v1/messages/count_tokens`** — handled locally (estimator: chars/4 + tools schema + per-image flat count). The same estimator seeds `message_start.usage.input_tokens`, but there it is first scaled by the last real/estimate ratio observed for that session and model, so a turn that dies before upstream reports usage does not record less context than the turn before it. `count_tokens` itself and the local overflow guard stay on the raw estimate.
- **errors** — upstream errors translated into Anthropic's envelope. Critically, context-overflow conditions become `400 prompt is too long`, which is what drives Claude Code's auto-compact
- **`/v1/models`** — serves the translated catalog for gateway model discovery

## Model config

`setup.sh` asks whether to fetch Corti's catalog and generates `~/.corti-bridge/models.env` — for example:

```sh
# Written by setup.sh. Do not edit by hand - run ./setup.sh --fresh to refresh.
ANTHROPIC_DEFAULT_FABLE_MODEL="corti-s1-ultra-beta"
ANTHROPIC_DEFAULT_FABLE_MODEL_NAME="corti-s1-ultra-beta"
ANTHROPIC_DEFAULT_FABLE_MODEL_SUPPORTED_CAPABILITIES="thinking,adaptive_thinking,effort,max_effort,temperature,mid_conversation_system"
ANTHROPIC_DEFAULT_OPUS_MODEL="corti-s1"
ANTHROPIC_DEFAULT_OPUS_MODEL_SUPPORTED_CAPABILITIES="thinking,adaptive_thinking,effort,max_effort,temperature,mid_conversation_system"
ANTHROPIC_DEFAULT_SONNET_MODEL="corti-s1-instant"
ANTHROPIC_DEFAULT_SONNET_MODEL_SUPPORTED_CAPABILITIES="temperature,mid_conversation_system"
ANTHROPIC_DEFAULT_HAIKU_MODEL="corti-s1-mini-instant"
ANTHROPIC_DEFAULT_HAIKU_MODEL_SUPPORTED_CAPABILITIES="temperature,mid_conversation_system"
CLAUDE_CODE_MAX_CONTEXT_TOKENS="524288"
```

### The tiers

`fable` is a fourth tier Claude Code recognises alongside opus, sonnet and haiku, sitting above opus — it's where a model stronger than the opus pick goes. It is optional in `models.env`, the one tier the installer may leave out; Claude Code still offers a Fable row, so when no fable model is mapped the wrapper points it at the opus tier's model at launch, labelled "same model as Opus" in the picker, and the gateway maps a `claude-fable-*` id to opus as well.

Only `bin/corti-bridge` reads this file; it exports these as environment variables just before launching Claude Code. **Nothing is written to any `settings.json`, yours or otherwise** — which is what keeps Corti model IDs from leaking into a plain `claude` session.

### How tiers are ranked

Tiers are picked by decomposing model IDs into `size`/`speed`/`channel` parts rather than by matching exact names, so a new Corti generation slots in without a code change, and the result doesn't depend on what order the API happens to list models in. The program lives in `lib/models.mjs`.

A tier takes the first `[size, speed]` shape it can fill from an explicit shape table, and a beta beats the GA of that same shape:

| Tier | Shapes (in fill order) |
|---|---|
| `fable` | `["ultra", ""]` |
| `opus` | `["", ""]` |
| `sonnet` | `["", "instant"]` |
| `haiku` | `["mini", "instant"]` → `["mini", ""]` → `["tiny", "instant"]` → `["tiny", ""]` |

Sorting rather than scanning keeps every pick independent of the order the API returned. An unfilled tier borrows the one above it; nothing sits above opus, so it takes the roomiest model by context window. A fable that only repeats opus is not a tier — but a name comparison is not enough to tell (see [the fingerprint probe](#the-fingerprint-probe)).

`CLAUDE_CODE_MAX_CONTEXT_TOKENS` is derived from the roomiest resolved tier — the harness enforces one global context ceiling, so a fable picked with a longer-window model lifts it even when opus ranked shorter. Not hardcoded. The gateway's own overflow backstop is a separate fixed constant that does *not* follow the mapping; it only catches absurd bodies, because upstream's 400 is authoritative for whichever model was actually called.

### Capability derivation

The `_SUPPORTED_CAPABILITIES` lines declare each model's capabilities from the catalog's per-model `capabilities` and `effort` metadata. They are inert behind `ANTHROPIC_BASE_URL`: per the gateway-compat docs, the harness reads them only under provider configs (Bedrock/Vertex/Foundry/Mantle), not a base-url gateway, so it falls back to inferring from the tier's model id. The `/model` effort slider takes each model's levels from `CLAUDE_CODE_MODEL_CAPABILITIES` instead, which the wrapper sets at every launch (see [Extra models in `/model`](#extra-models-in-model) below). They're emitted anyway as correct catalog-driven values that would take effect under a provider config; the picker and send-time effort are shaped in `translate.mjs` (`mapEffort`). The derivation:

- `reasoning` → `thinking,adaptive_thinking`
- `effort.supported` → `effort,max_effort`
- `temperature` → `temperature`
- `mid_conversation_system` is always offered

A capability is omitted only when the catalog explicitly says `false` — absence keeps it, because Corti's metadata has understated capabilities before. `xhigh` is never offered in the capabilities string (the string is inert here; per-model levels come from the catalog at request time) — but the harness picker still sends `output_config.effort: "xhigh"`, which the proxy resolves against the model's catalog levels (see thinking config above). `interleaved_thinking` is omitted since history thinking forwards as `reasoning`, not as interleaved content blocks — no request shape depends on the string.

### Channels and context window

Opus, sonnet and haiku are drawn from the GA channel only. Fable is the exception: it takes the strongest model in the catalog whatever its channel, because when Corti ships a model larger than its GA line it has done so on the beta channel alone, and a GA-only rule would leave the tier permanently empty. Beta models only appear in the catalog when the fetch is made with `--experimental` (`?experimental=true`).

Models with a context window under 100k are excluded from every tier — small enough to break a coding session before it gets going. The window comes from each model's `max_input_tokens` in the catalog, so `CLAUDE_CODE_MAX_CONTEXT_TOKENS` tracks the resolved tiers' real windows without a maintained table. A model that omits the field warns by name and falls back to a default — a drift signal, not a guess.

### The fingerprint probe

A fable that would only repeat the opus pick is dropped, and a name comparison is not enough to tell — several public model names can route to the same upstream backend, so an alias may resolve to whatever it aliases. The installer probes: it asks the candidate and the opus pick for a one-token completion and compares the `system_fingerprint` each reply carries, which identifies the backend. Same backend, no fable tier. A probe that fails to answer leaves the tiers as ranked rather than dropping one on a hunch.

### Changing the mapping

Edit `models.env` directly — hand edits stick until the next `--fresh` overwrites the file — or re-detect from scratch (no earlier choice or pin carries over; the experimental, forward-thinking and window-enforcement settings do):

```bash
./setup.sh --fresh                    # GA models only
./setup.sh --fresh --experimental     # also consider beta models for the fable tier
```

The default flow never touches an existing `models.env`; `--fresh` is the only thing that overwrites it. A launch with no tier mapping (no `models.env` and no `ANTHROPIC_DEFAULT_OPUS_MODEL` in the shell) refuses to start, with `no Corti model mapping` and the command to run: `corti-bridge setup`, or `./setup.sh` for a clone.

For per-tier overrides without a full re-fetch, use the interactive picker:

```bash
corti-bridge models                   # pick a model for each tier; a non-default choice pins it
corti-bridge models --experimental    # include beta models in every tier's candidate lists (and persist CORTI_EXPERIMENTAL so the gateway sees them)
corti-bridge models --reset           # clear all pins and re-rank from scratch
```

The picker fetches the catalog on the spot and writes `models.env` with a `_PIN=1` line for any tier you changed; pressing Enter keeps the auto-rank pick and unpins. Its candidate lists come from the same `lib/models.mjs` as the ranker, so the menu and the auto-rank can't drift.

### Pins

A pin (`_PIN="1"` beside a tier) marks a model you chose in the picker rather than one the ranker picked; `corti-bridge models` shows it as "(pinned)". It lasts until the next detection: `--fresh` and `models --reset` both start from scratch, so to keep a choice across a refresh, pick it again in `corti-bridge models`. `setup --catalog` is the exception: it keeps a pin whose model the file holds (see Scripted setup). To use a model as fable, pick it there (`--experimental` lists beta models too).

### Extra models in `/model`

Every other usable model shows up in Claude Code's `/model` picker too, below the tier rows, with no setup run: at each launch the wrapper asks the gateway (`GET /picker`, from its copy of the catalog) for Claude Code settings and passes them as `--settings`. A model is listed when the catalog says it calls tools (`capabilities.tool_call`), which leaves out embedding and other non-chat models, and has at least a 100k window; betas only with `CORTI_EXPERIMENTAL`. The same settings give every row a subtitle (`reasoning low/high/max · 1M context`) and the `/model` effort slider each model's own levels (`CLAUDE_CODE_MODEL_CAPABILITIES`). A print run (`-p`) and your own `--settings` get none, and a `modelPicker` in your own settings keeps its rows (Claude Code does not merge picker lists). If the gateway has no catalog yet, the launch simply goes on without them.

Pick an extra row with `s` (this session only) when a plain `claude` also uses the bridge's profile (the default, `~/.claude`, always does). Saving it with Enter makes the raw Corti id that profile's default model, and a plain `claude` then starts on a model Anthropic doesn't serve, until you pick a Claude model in `/model` again.

## Claude Code profile

Claude Code keeps conversation history, plugins, skills, MCP servers and per-project trust in a profile directory. `setup.sh` asks which one Corti sessions should use and records the answer in `~/.corti-bridge/profile.env`:

- **`~/.claude`** (default) — your normal profile, so your history, plugins, skills, and MCP servers carry over.
- **`~/.corti-bridge`** — a clean room. Starts empty: no history, no plugins, no skills, no MCP servers. Use this if you want Corti sessions kept separate from your usual ones.
- **A path you choose** — any other config directory, for anyone already keeping profiles apart (a separate work profile, say). `~` is expanded; the path must be absolute, and it does not need to exist yet.

Whichever you pick, your regular `claude` is unaffected, because the model aliases are process-scoped exports rather than persisted settings. `--fresh` re-asks the profile choice (alongside re-detecting models); a bare `./setup.sh` reuses whatever `profile.env` already records.

Note that `~/.corti-bridge` (the proxy's state directory, `CORTI_PROXY_CONFIG_DIR`) is *not* the same thing as Claude Code's profile directory.

## The gateway

`corti-bridge` starts a local gateway on `127.0.0.1:4192` (set `CORTI_PORT` to move it) the first time you run it, and it **outlives any single session** — it keeps running after `corti-bridge` exits, so the next session starts fast. That also means there's no first-class way to stop it just by quitting Claude Code. The gateway is managed with `--stop` and `restart`:

```bash
corti-bridge --stop       # stop the gateway and exit
corti-bridge restart      # stop then start it (needs CORTI_BEARER/CORTI_BASE_URL)
```

`--stop` is a flag, not a bare command: `claude`'s own `stop|kill <id>` subcommand passes through the wrapper to stop a background session, and a bare `stop` would intercept it and silently kill the gateway instead. `restart` is safe as a bare command because `claude` uses `respawn`, not `restart`, for background sessions — no collision. The other subcommands (`doctor`, `models`, `theme`) shadow `claude`-verb equivalents that are low-value when proxied (`doctor` checks the Claude Code install, which the wrapper leaves healthy) or that don't exist (`models`, `theme`), so the proxy's command is the useful one.

`update` (alias `upgrade`) claims what used to pass through to `claude update`, the Claude Code binary updater — inside the bridge, "update" means the bridge. To update the binary itself, run `claude update` outside the bridge. Positional-only: `--anthropic update` and `-p update` still pass through (only `$1` enters the subcommand case). The verb sits with `--stop`/`doctor`/`theme` in the no-creds part of the dispatcher.

`--stop` needs nothing — not even credentials — so it works when something's wrong. `restart` checks credentials *before* stopping, so a typo'd `CORTI_BEARER` won't take down a working gateway. Stopping a gateway that's already stopped is not an error.

Reconfiguring models (`./setup.sh --fresh`) or the profile does **not** require restarting the gateway: the gateway doesn't read `models.env` (the wrapper does, at launch), so a new mapping takes effect the next time you run `corti-bridge`. You only need `restart` if you've changed `CORTI_BASE_URL` — and even then, a normal `corti-bridge` run detects the staleness and restarts it for you. Switching `--anthropic` never needs one: both modes are always being served.

### Credential rotation

The gateway bakes `CORTI_BEARER` in at boot, so a rotated key has no effect on a running gateway until a restart — and nothing else about that gateway looks stale, which is how a session can 401 on a *healthy-looking* gateway. The wrapper therefore fingerprints the `CORTI_BEARER` it launches with, from the shell or the `~/.env` block (an opaque `cksum`, never the value), into `credId` alongside `buildId`, and each launch compares against `/health`. A mismatch — including a hand-started gateway that reports none — restarts with the current credentials before `claude` comes up.

This is what makes the corti-cli ↔ corti-bridge hand-off work after a `corti-cli init --fresh` re-mints your key:

1. **Open a new terminal** — env changes never propagate into running shells, so the old key still sits in `CORTI_BEARER` there (`corti-bridge models` would curl `/models` directly with it and 401).
2. Start `corti-bridge` — the credId mismatch restarts the gateway with the new key automatically.
3. `corti-bridge models` — refetches Corti's catalog and rewrites `models.env` in one go: that *is* the model-refresh verb. There is no separate `refresh`.

If anything still 401s, `corti-bridge doctor` reports whether the running gateway's credentials differ from your shell's; `corti-bridge restart` is the manual fix (it needs the new key in the current shell, so it can't repair a stale one by itself). `doctor --deep` additionally flags `models.env` tier entries your live catalog no longer contains — a rotated key can serve a different tenant/project, so a model from the previous credential vanishes without anything in the file looking wrong.

### `corti-bridge update`

Bundles the end-of-session notice's manual recipe (`cd <clone> && git pull && ./setup.sh`) into one verb. In order:

- **Gates, fail-closed**: clone, on `main`, origin reachable (one bounded, prompt-proof fetch). A "no" prints the recipe for exactly what's wrong and touches nothing; a failed behind-count is never "already up to date".
- **Pull** `--ff-only` if behind. Divergent-commits, mid-merge, and overwritten-files refusals each get their own recipe.
- **Classify what changed**: `bin/corti-bridge` (setup's only deployed artifact) → re-run `setup.sh --yes --no-modify-path`, refused unless `models.env`/`profile.env` exist (update is not an installer) and the installed wrapper's baked `PROXY_DIR` matches this clone. Deploy success is judged by setup's output lines, not its exit code. Gateway-source changes take effect via the fingerprint on the next launch — `update` never restarts a running gateway. Everything else is consumed live from the clone.
- Stamps the once-a-day fetch check on success.

`--dry-run` skips the fetch too (it writes refs): the count comes from the last fetch, and the message says so.

Accepted edges: setup deploys the working-tree wrapper (uncommitted local edits deploy, as the manual grammar always did); a `CORTI_NO_MANAGE_GATEWAY` session (advisor child) keeps an old in-memory gateway until its next managed launch.

## Upstream failures and retries

Corti's edge fails in bursts. During one on 2026-08-18 it answered most requests with an empty-bodied `503` for roughly a minute at a time, while a minority still succeeded — two requests 154ms apart came back `503` and `200`. Empty-bodied `403`s appeared in the same windows. That shape (no body, no `x-request-id`, sub-second) is the load balancer talking, not a model.

Claude Code retries on its own, but its ladder is about five attempts inside ~8 seconds — too fast to outlast a blip like that, so every message in the window failed. The gateway therefore retries upstream itself before the client ever sees an error:

- **Up to 3 attempts** (the original plus 2 retries), backing off ~0.5s then ~1.5s with jitter. Worst case adds under 3 seconds.
- **Only while the client response is still unwritten.** Once SSE frames have gone out, a retry would replay a partial turn, so a mid-stream failure is passed through as it always was.
- **Retryable:** `408`, `429`, `500`, `502`, `503`, `504`, `529`, and connection-level failures (`ECONNRESET`, `ETIMEDOUT`, and friends). A numeric `Retry-After` is honoured, clamped to 4s.
- **Not retryable:** `400`, `401`, `403`, `404`, `413`. A bad `CORTI_BEARER` has to fail on the first attempt rather than tripling the cost of every request.
- **Retries skip the connection pool.** A keep-alive socket pinned to an unhealthy backend would just hand back the same instant `5xx`, so attempt 2 opens a fresh connection.

The two ladders multiply — the client's five attempts each become up to three upstream calls — which is why this one stays deliberately short. It is meant to absorb sub-10-second edge blips, not to replace the client's policy or to ride out a real outage. When upstream is genuinely down you still get an `overloaded_error`, just a few seconds later.

Retries are invisible to the client but not to you: each one appends an `attempt N failed (…); retried after Nms` line to the request's `diagnostics` in the debug log, and the gateway's console log tags them (`POST /v1/messages 503 (attempt 2)`).

Separately, silence *before* upstream sends response headers now has its own deadline (`CORTI_HEADERS_TIMEOUT_MS`, default 60s) rather than sharing the 5-minute mid-stream idle timeout — an upstream that accepts the connection and then says nothing is a much stronger death signal than a pause mid-generation. Raise it if you see spurious timeouts on long generations; `0` restores the old shared 5-minute behaviour.

## Debug logging

For a first pass when something's off, run `corti-bridge doctor` — it checks the install, gateway health, and state files passively (add `--deep` to also probe Corti's `/models` endpoint and cross-check `models.env`'s tier ids against the live catalog — stale models after a credential rotation surface here). If a specific request looks wrong, reach for the debug log below.

Set `CORTI_DEBUG` and the gateway writes every request and response to a log file, one per Claude Code session:

```bash
CORTI_DEBUG=1 corti-bridge
```

Each session's traffic lands in its own file — `gateway-session-<sessionId>-<timestamp>.log` — keyed by the session id Claude Code sends (`x-claude-code-session-id`). Advisor children file under the parent's session instead (`x-corti-advisor-for`), so an advisor consult stays in the parent's log. Untracked requests (no session id) share a single `gateway-session-untracked-*.log`.

The wrapper prints the log directory on startup, and `/health` reports it as `debug` (the directory, or `false` when logging is off):

```bash
curl -s http://127.0.0.1:4192/health
# {"status":"healthy","gatewayVersion":2,"mode":"openai","upstream":"https://ai.eu.corti.app/v1","buildId":"1889519261","credId":"4028365182","debug":"/Users/you/Library/Logs/corti-bridge"}
#
# `mode` is not a process-wide setting — it reports what a request carrying no path prefix
# resolves to, which is what the wrapper compares when deciding whether to restart. `buildId`
# and `credId` are fingerprints of the running build and of the credentials it booted with —
# the wrapper's other restart inputs; `credId: null` means a gateway this wrapper didn't start.
```

In `openai` mode each request id gets up to four entries — REQUEST (what the client sent), UPSTREAM-REQUEST (translated OpenAI body), UPSTREAM-RESPONSE (raw upstream bytes, plus upstream headers when the status was an error — that's the only place `server`, `retry-after` and `x-request-id` survive), RESPONSE (translated bytes sent to the client, with a `note` of `completed`/`upstream-error`/`client-abort`/`watchdog-timeout`/`parse-fail` and per-request diagnostics). Mistranslation debugging is a diff problem: compare REQUEST→UPSTREAM-REQUEST and UPSTREAM-RESPONSE→RESPONSE.

**The log contains complete prompt bodies** — your source code, file contents, whatever Claude Code sent — including their translated forms. `CORTI_BEARER` is never written, and `authorization`/`x-api-key`/`cookie` headers are redacted, but treat the files as sensitive. The directory is created `0700` and files `0600`. Nothing rotates or prunes them; delete them yourself when done.

Where they go, in order of precedence:

| | |
|---|---|
| `CORTI_DEBUG_DIR` | If set, used as-is |
| macOS | `~/Library/Logs/corti-bridge/` |
| Linux/other | `$XDG_STATE_HOME/corti-bridge/` (or `~/.local/state/...`) |
| Fallback | `$TMPDIR/corti-bridge/` if the above isn't writable |

Bodies are capped at 2 MB each by default so a long streaming response doesn't produce a giant file; raise it with `CORTI_DEBUG_MAX_BODY`, or set `0` for no cap. Truncated bodies are marked as such.

The gateway is a background process that outlives any single `corti-bridge` run, so toggling `CORTI_DEBUG` has to restart it — the wrapper handles that automatically, in both directions. If you started the gateway some other way, stop it yourself first.

## Environment reference

Read from the shell. When the shell sets neither `CORTI_BEARER` nor `CORTI_BASE_URL` (a terminal opened before `corti-cli init`), every `corti-bridge` command takes both from the block corti-cli manages in `~/.env`, between the exact lines `# >>> corti-cli >>>` and `# <<< corti-cli <<<` (`./setup.sh` reads the shell only). The file is parsed, never sourced. Only those two keys inside the last complete block are read, each value verbatim after the first `=`. The block counts as absent when it lacks either key; a line with any other marker text is not a block. A shell that sets only one of the two never borrows the other from the block, so a staging URL is never paired with a production bearer. `corti-bridge doctor` names the source: `shell` or `~/.env block`.

| Var | Required | Notes |
|---|---|---|
| `CORTI_BEARER` | yes | Sent upstream, never the client's own token |
| `CORTI_BASE_URL` | yes | Must match `https://ai.<env>.corti.app/v1`; used as-is (OpenAI-compatible endpoints) |
| `CORTI_HOST` | no | Proxy bind address, default `127.0.0.1` |
| `CORTI_PORT` | no | Proxy bind port, default `4192` |
| `CORTI_NO_UPDATE_CHECK` | no | `1` silences the automatic check — no background `git fetch`, no end-of-session notice. It does **not** block an explicit `corti-bridge update`, which is a deliberate action, not a check. Already off for print runs, advisor children, non-clone installs, and any branch but `main` |
| `CORTI_UPDATE_INTERVAL_S` | no | Seconds between background update fetches, default `86400` (once a day). The commits-behind count itself is read from local refs on every launch and costs no network |
| `CORTI_REASONING_MODE` | no | `thinking` (default: reasoning becomes Anthropic thinking blocks), `text` (fold into reply text), `drop`. Controls reasoning *visibility* on the response side; the request-side depth comes from `output_config.effort` → `reasoning_effort` (see thinking config in [Translation surface](#translation-surface)) |
| `CORTI_FORWARD_THINKING` | no | Default `1`: history thinking forwards to Corti as `reasoning` on assistant history messages — preserved thinking, byte-identical across turns so the prefix cache holds. `0` restores stripping. `models.env` carries the value (`models_forward_thinking_line` preserves it through `--fresh`) and the wrapper exports it; `/health` reports `forwardThinking` and the boot banner prints `forwarding: on/off` |
| `TAVILY_API_KEY` | no | Enables Tavily as the primary WebSearch backend; when unset (or when Tavily fails/rate-limits) the keyless DuckDuckGo scrape is used instead |
| `CORTI_SEARCH_DEPTH` | no | Tavily search depth: `basic` (default, 1 credit) or `advanced` (2 credits, richer snippets); ignored without `TAVILY_API_KEY` |
| `CORTI_HEADERS_TIMEOUT_MS` | no | How long to wait for upstream response headers before giving up, default `60000`; `0` falls back to the 5-minute mid-stream idle timeout |
| `CORTI_DEBUG` | no | Any value except `0`/`false`/`no`/`off` turns on request/response logging |
| `CORTI_DEBUG_DIR` | no | Where debug logs go; defaults per platform (see [Debug logging](#debug-logging)) |
| `CORTI_DEBUG_MAX_BODY` | no | Per-body byte cap, default `2097152` (2 MB); `0` means unlimited |
| `CORTI_ADVISOR` | no | `auto` (default) — the `consult_advisor` advisor tool is on in `openai` mode, off in `anthropic` mode. `on` — on in both modes. `off` — off in both modes. Unrecognized values warn once and use `auto`. The advisor spawns a headless `corti-bridge -p` (Opus-tier by default, see `CORTI_ADVISOR_MODEL`) on the request path — a consult can take minutes; the child carries a recursion guard so it can't re-inject or recurse. |
| `CORTI_ADVISOR_MODEL` | no | Model alias for the advisor backing (default `opus`); resolved by the wrapper, so use a tier alias (`opus`, `sonnet`, `haiku`, `fable`), not a `claude-` name |
| `CORTI_ADVISOR_TIMEOUT_MS` | no | Bound on the advisor spawn, default `480000` (8 min); on timeout the `tool_result` becomes `<advisor_guidance>advisor unavailable (execution_time_exceeded)</advisor_guidance>` rather than hanging the turn, and a later consult in the same turn gets the same result without another run. The child gets `API_TIMEOUT_MS` = this value, and the gateway's 600s non-stream cap rises to it for advisor-child requests, so the child's non-streaming retry after a mid-stream error can use the whole budget instead of dying at Claude Code's 300s default |
| `CORTI_ADVISOR_MAX_TOKENS` | no | Soft per-call output cap, surfaced to the advisor via the serialized transcript's budget line; default `2048` (the official recommended starting point). No hard `max_tokens` cap exists through `corti-bridge -p`; this is a soft steer plus the hard `CORTI_ADVISOR_TIMEOUT_MS` / maxBuffer ceilings. Lower it to bias toward brevity. |
| `CORTI_ADVISOR_EFFORT` | no | Reasoning effort for the advisor child, default `high` (the official advisor default). The gateway applies this only to the advisor child (detected via the `-noadvisor-` token). Resolved against the advisor model's catalog levels like any request (on corti-s1-mini `high` is sent as `xhigh`); `low` is not recommended (it undermines the advisor's value). |
| `CORTI_ADVISOR_THINKING_BUDGET` | no | Thinking cap for the advisor child, sent upstream as `thinking_token_budget`, default `8192` (about the 99th percentile of real advisor thinking). Without it a hard consult thinks until `max_tokens` with no answer, and Claude Code then retries it from zero with a larger cap until the advisor timeout kills it. Kept below `max_tokens` so the answer always has room; never raises a smaller budget the client asked for; only sent to a model that reasons. |
| `CORTI_VISION_MODEL` | no | The preferred sighted model used to describe images for a blind primary (see "Images on a non-multimodal model" above). Defaults to the user's resolved haiku tier from `models.env` (`bin/corti-bridge` stamps it from `ANTHROPIC_DEFAULT_HAIKU_MODEL` at gateway launch), falling back to `corti-s1-mini-instant` — multimodal and non-reasoning, so describing is fast and needs no thinking cap. Override explicitly to use a reasoning model (`corti-s1-mini`) for chart arithmetic or counting. Validated against the live sighted catalog at selection time: if the preferred model is blind, the gateway steps down across the configured tiers (haiku → sonnet → opus → fable, first sighted wins) and logs one deduped warning per bypassed model, rather than 400-ing at upstream. Only when no configured tier is sighted does it degrade to the graceful placeholder (no crash) — the describe side model is then absent and `runDescribeImage` short-circuits without an upstream call. The gateway reads it from its process env (set at launch), so a `models.env` change needs a `corti-bridge restart` to take effect. |
| `CORTI_EXPERIMENTAL` | no | The experimental opt-in (`setup.sh --experimental` / `corti-bridge models --experimental`), persisted in `models.env` and exported by the wrapper. It decides which betas are offered: the `corti-bridge models` candidate lists include betas for every tier, so a beta can be pinned into opus (auto-rank still keeps them out of GA tiers), and `/model` lists them as extra rows. The gateway does not read it: it always uses `/models?experimental=true`, so a beta in use gets its real effort levels and image support either way. The wrapper reads it at every launch, so a change needs no restart. |
| `CORTI_VISION_TIMEOUT_MS` | no | Bound on the describe sidecall, default `60000` (60s); on timeout the image block becomes a placeholder text rather than passing through to a 400. |

`CORTI_PROXY_BIN_DIR` (defaults to `~/.local/bin`) controls where the wrapper is installed. `CORTI_PROXY_CONFIG_DIR` (defaults to `~/.corti-bridge`) is the proxy's own state directory — model mapping, profile choice, gateway log. `CORTI_PROXY_DIR` tells the wrapper where `gateway.mjs` lives; `setup.sh` bakes your clone's real path into the installed wrapper, so you only need this if you move the clone afterwards. The legacy `CC_PROXY_BIN_DIR` / `CC_PROXY_CONFIG_DIR` / `CC_PROXY_DIR` names still work (read as a fallback), so existing scripts don't break on upgrade.

`ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, `CLAUDE_CODE_ATTRIBUTION_HEADER=0`, and `CLAUDE_CODE_DISABLE_1M_CONTEXT=1` are exported by the `corti-bridge` wrapper itself — that's plumbing this tool owns, not something you configure. (The attribution header is off because a per-request attribution line in the system prompt would defeat upstream prefix caching. The 1M context badge is disabled because it's misleading for proxied models — see degradations.)

## Known degradations (openai mode)

Compared to first-party Anthropic or `anthropic` mode, this setup cannot support:

- **WebSearch** — Anthropic's server-side search is stripped from requests, but the proxy converts it to a function tool and intercepts results via the Tavily API, falling back to a keyless DuckDuckGo scrape when `TAVILY_API_KEY` is unset or Tavily fails/rate-limits, so the model gets real search results. Each search runs **once per session**, cached by `tool_use_id`: the intercept walks the whole history every request, so without the cache every past search was re-run every turn. That is not just wasted calls — live results drift, so the rewritten `tool_result` bytes changed mid-conversation and collapsed Corti's prefix cache (A1). Measured in one session before the fix: 132 searches for 2 queries, 4 cache collapses, and 2 turns killed by the 5-minute stream-idle watchdog when ~100k tokens had to be reprocessed uncached. Other server-side tools (web_fetch etc.) are stripped with no replacement.
- **PDF input** — base64 PDF document blocks are replaced with a visible `[PDF document omitted...]` placeholder.
- **Misleading `[1M]` context badge** — newer Claude Code versions badge proxied models with a `[1M]` suffix via the server-side `context-1m` beta gate. `bin/corti-bridge` neutralizes it by exporting `CLAUDE_CODE_DISABLE_1M_CONTEXT=1`.
- **Background/nonessential traffic is off** — the harness makes background calls (bootstrap, registry, telemetry, crash reports, plugins, Projects, `/bug`, `/feedback`) that bypass `ANTHROPIC_BASE_URL` and reach `api.anthropic.com` directly, so they don't go through the gateway. `bin/corti-bridge` exports `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` to cut all of them. This is a hard off, not a redirect: those calls carry a claude.ai auth token the gateway doesn't hold, so re-enabling them would produce auth failures rather than working telemetry. To override, `unset` the export (or `export …=0`) in a wrapper-local launch script before `claude` starts — there is no `corti-bridge` flag for it, by design, since the path isn't functional through this proxy.
- **A startup notice about the 200K limit is expected** — that export also makes Claude Code warn it can't enforce its 200K fallback. Auto-compaction already runs at the model's real window, so the notice is benign. Do not set `CLAUDE_CODE_AUTO_COMPACT_WINDOW` to silence it — that value is a *cap* (`min(real_window, value)`), so it throws away context — and only values ≤ 200000 silence the notice at all; anything higher caps the window without silencing it.
- **Skip the CLI's proactive auto-compact on unknown model IDs — `CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT="1"`** — Claude Code compacts unrecognized gateway IDs proactively before their real window, and 2.1.3xx fires early: measured 546,142 tokens on a declared 1,048,576 window on 2.1.310 (the old 262K windows compacted at 229,376 = 0.87×, so the fraction itself regressed). With the variable set, Claude Code compacts only when the API returns a recognized "prompt is too long" error — which is the gateway's own overflow backstop, at the real ceiling — so the proxy is the sole authority on when a conversation is actually too long. `models.env` carries the line (a stored `"0"` restores CLI-judged compaction and survives `--fresh` via `models_unknown_window_line`); the wrapper exports it to the `claude` launch.
- **Images on a non-multimodal model are described, not crashed** — not every Corti model is multimodal; `corti-s1` (the opus tier) rejects images with a clean `400 "…is not a multimodal model"`, which kills the session. The gateway intercepts image blocks (`Read` on a `.png`, screenshots, user-attached images) when the resolved model's catalog `capabilities.image_input` is false: each image is described by a sighted side model and replaced with a text block, so the blind primary never receives an image. The describe sidecall is context-aware: the user's question (or the model's stated intent, if there's no user text) from the same request is passed to the vision model, so it focuses on what's actually being asked — layout, alignment, clipping, broken text — rather than a generic summary. It steers what the description covers, never what it answers; `<system-reminder>` spans are stripped first, since the harness puts a CLAUDE.md replay in the same user message as the image. The vision model returns a JSON object (Corti honors `response_format: { type: "json_object" }`) with typed fields: a verbatim `text_content` transcription, a structural `description`, a `palette` of approximate hex bound to what carries it, and an `uncertainties` list so the lossiness is a machine-readable signal, not a hunch. Every field is a property of the image rather than of the request, because the cache key is the image hash and a request-dependent field would be replayed stale on every later turn. The prompt is `lib/vision-describe-prompt.txt` and carries per-type checklists; decoding is pinned at `temperature: 0.1`, `top_p: 0.9`, with the image part sent before the text part. The description is cached per image by a hash of the image data, however it arrived — a paste and a later `Read` of the same file share one description — so it is byte-identical across turns — the same A1 prefix-cache invariant as WebSearch; the cache key is the image hash only, so the description is computed once on the turn the image first appears with its question. Capability-driven: a future multimodal `corti-s1` reports `image_input: true` and images pass through untouched with no code change. The capability set itself is fetched from `/models`, or `/models?experimental=true` when `CORTI_EXPERIMENTAL` is set — beta-only models like the multimodal `corti-s1-beta` are absent from the plain catalog, so the opt-in is what lets the gateway recognize a pinned beta as sighted (see `CORTI_EXPERIMENTAL` in the env reference). The side model is resolved against the live sighted catalog at selection time: the preferred `CORTI_VISION_MODEL` (defaulting to the resolved haiku tier, then `corti-s1-mini-instant` — multimodal, non-reasoning) is tried first; if it is blind, the gateway steps down across the configured tiers (haiku → sonnet → opus → fable, first sighted wins) and logs one deduped warning per bypassed model, rather than 400-ing at upstream. Only when no configured tier is sighted does it degrade to a placeholder. A describe failure (timeout, upstream error) degrades to a placeholder text, never a crash. Describing is lossy — for pixel-precise UI work, route that turn at a multimodal model directly.
- **Prompt-caching economics** — caching is upstream's automatic prefix cache; usage reports zeros for cache fields when caching isn't active.
- **Reasoning signatures are synthetic** — thinking blocks emitted by the proxy carry a constant signature (`corti-proxy`, base64). Claude Code accepts and re-sends them; the proxy forwards that history as `reasoning`, and the synthetic signature itself never reaches upstream. If you ever take a session from `~/.corti-bridge` and resume it against real Anthropic, those blocks will fail server-side signature validation — filter them out first.
- **Auto mode's safety check runs on Corti, not Anthropic's server** — from 2.1.278 Claude Code asks the server to review actions through a `safeguards` request field and the `dangerous-tool-use-*` beta. Only Anthropic's API answers that; Corti returns no verdicts, so the session shows `Auto mode can't check actions in this session` (or the `…isn't eligible` classifier-billing notice) and every action that needs the check is denied or prompts. `bin/corti-bridge` exports `CLAUDE_CODE_AUTO_MODE_SERVER=0` (unless already set) in both modes (`anthropic` mode also needs a non-reasoning classifier model — see `anthropic` mode below) — the remedy Anthropic documents for gateways that can't provide the server check ([auto-mode-classifier-billing](https://code.claude.com/docs/en/auto-mode-classifier-billing)). Claude Code then sends its own classifier requests, which go through the gateway to the Corti tier models like any other call; the "no charge" part of the notice concerns Anthropic billing and never applied to Corti. Verified on 2.1.323 in interactive sessions: with `=1` the warning appeared; with `=0` it did not, and each non-allowlisted command was checked by the classifier on the mini tier before running — a port probe was allowed, and piping `~/.zsh_history` to an external IP was denied as data exfiltration. Setting `=1` through Corti only brings the warning back; it would be useful only if Corti itself ever answered `safeguards`. The gateway deliberately does not fabricate `safeguard_results` — the field is unsigned, so a gateway-made verdict would be a forged security decision. Anthropic marks the variable temporary; if a release removes it, this needs revisiting.
- **Auto-mode classifier verdicts are recovered instead of dropped** — auto mode checks every action through a classifier request whose reply is stopped at a `</block>` marker. On this stack the verdict dies in the reasoning channel: the model writes `<block>no|yes` into its reasoning and the stop string fires there, before the verdict is ever typed as text, so the reply arrives `content: null` and the harness held a thinking-only message with no verdict (measured 2026-10-24: 159 of 324 checks in one day, including 8 `<block>yes` block verdicts). The proxy now types the verdict back in: when the request carried the `</block>` stop string, the reply's text channel stayed empty, and the marker sits verbatim at the reasoning tail, the mapped reply gains a `<block>{no|yes}</block>` text block — `translate.mjs` owns the logic and `gateway.mjs` only passes the translated request along (`ctx.upstreamRequest`). Not recoverable: a reply that burned its `max_tokens` mid-thought (`finish_reason: "length"`) never wrote a marker and is delivered unchanged; a rerun policy for those was deliberately left out. A reasoning that merely quotes the closed `</block>` form ends indistinguishably from a real verdict, so a phantom synthesis is possible — zero occurrences in the measured corpus (159 live recoveries); the debug log carries the reasoning and the recovered text side by side for audit. Guarded by `test/translate.sh` (B1/B2: recovery on both paths plus the no-stop, length-cut, and text-mode no-duplicate gates).
- **Overflow is decided by tokens, not bytes** — upstream accepts multi-megabyte bodies, so the model's context window is what binds. Over-window turns become `prompt is too long` with a real token count, which is what drives compaction; only bodies over the gateway's own 8 MB byte cap get a local 413 instead. The order matters: the token backstop is checked before the byte cap, so a fat pure-text body (~8.4 MB and up) trips the local compacting 400, while the 8.0–8.4 MB band lands on the non-compacting 413; the cap's main population is image-heavy bodies whose token estimate stays low.

### The advisor (openai mode)

The `consult_advisor` advisor tool is **on by default in `openai` mode** (`CORTI_ADVISOR=auto`); set `CORTI_ADVISOR=off` to disable it. When the model calls the tool, the gateway **holds the turn**: it emits a synthetic `server_tool_use` + `advisor_tool_result` inline — the shape the harness renders as "Advising…" — runs the advisor (a headless `corti-bridge -p`), then makes a second upstream call so the model answers in the same turn. That "Advising" via hold-and-continue is the openai experience.

The continuation extends the first call's prompt rather than replacing it. It sends the first call's `tools` byte for byte, `consult_advisor` included: Corti renders tools ahead of the system prompt and history, so dropping one re-billed the whole prompt on every consult (measured 6,739 of 60,068 cached, against 37,587 for the first call). Its consult message also carries the thinking and text the model wrote before the call, which is what `restoreAdvisorGuidance` rebuilds next turn, so the next turn extends the continuation's prefix instead of re-billing the advice. A continuation that ends on another consult runs another round under the same message — advisor, then continuation — up to 3 advisor runs per turn. A 4th consult gets the official `max_uses_exceeded` error result, and one after that reaches the harness as an ordinary tool call, which the next request's rewrite answers. Each round's advisor run gets the normal `CORTI_ADVISOR_TIMEOUT_MS`, and each continuation its own `NONSTREAM_TIMEOUT_MS` deadline. An advisor run sends no events, and Claude Code drops a stream after 300s without events — ping events are skipped by its SDK and never count — then resends the request, re-running the advisor and losing its answer; Bun's fetch times out soon after. `corti-bridge` therefore exports `CLAUDE_STREAM_IDLE_TIMEOUT_MS=900000` and `API_FORCE_IDLE_TIMEOUT=0` unless they are set. The gateway keeps sending pings while the advisor runs: they don't reset that watchdog, but Claude Code's "Waiting for API response · will retry in …" notice is driven by raw bytes, so pings keep it away while "Advising" stays on screen. The A4 records for a turn's consults are written when the turn ends (`recordConsults`), never between rounds: a record that exists while a later round is translated would re-insert its pair beside the one that round's history already holds.

Each consult spawns a headless session **on the request path**, so a turn that consults blocks for up to `CORTI_ADVISOR_TIMEOUT_MS` (8 min default) while the advisor reasons over the serialized transcript. The child runs in the executor's directory (the first `Primary working directory:` in harness-authored text; the system temp dir when absent or not a directory), never the gateway's, with `--setting-sources user` (no project hooks, MCP servers or settings) and `CLAUDE_CODE_DISABLE_CLAUDE_MDS=1`: the executor's CLAUDE.md files already reach it inside the transcript as quoted context, and loaded again they would arrive as instructions to the advisor. The executor timing prompt (`lib/advisor-executor-prompt.txt`, ~2 KB / ~500-700 tokens) is prepended to every `openai` system prompt while the advisor is on, consulted or not — that is the per-request cost of default-on.

The advisor receives the executor's **full serialized transcript** (system + tools + messages + a budget line carrying `CORTI_ADVISOR_MAX_TOKENS`), not a focus string; the tool takes empty input (`additionalProperties: false`) — the executor signals timing only, and the harness forwards context automatically. Prior advisor advice **does not round-trip in this deployment.** The official contract is that the harness replays the full assistant content — `advisor_tool_result` blocks included — on the next turn, and `translate.mjs` honours that (C6: an incoming `advisor_tool_result` becomes `<advisor_guidance>` text for the upstream). But that replay only happens when the harness has enabled its *own* advisor, which Gate 1 refuses for an unranked base model like `corti-s1` (see `.context/projects/2026-08/07-advisor-mechanism/findings.md`). Our blocks are synthesized by the gateway for a harness that never opted in, so it renders them and drops them — verified as zero `server_tool_use` / `advisor_tool_result` in the raw client request bodies across sessions.

So the gateway supplies the missing block itself (**A4**). Left alone, a consult reaches the next turn as two adjacent text blocks with the advice excised from between them, and the model reads its own "calling the advisor now" as a promise it never kept — apologising for a call it did make, then calling again. The apology is plain text, so it *is* replayed, and each one makes the next more likely. `recordAdvisorGuidance(sessionId, anchor, advice)` stores the advice against the text block that survives beside the consult (`translator.lastText`, captured before the synthetic blocks are emitted, falling back to the continuation's last text); `translateRequest` re-inserts it at that anchor on every later turn, producing exactly the `<advisor_guidance>` text C6 would have. The store is per-session, in-process, and bounded (64 sessions × 32 consults) — a gateway restart drops it and that conversation reverts to the old behaviour. Insertion is byte-identical each turn, so the cached prefix stays stable (**A1**). The advice is restored as the consult's own `tool_use` plus its `tool_result` — the shape the continuation already sends — so the model sees a call it genuinely made. It must never be assistant text: rendered as prose, the model read advice it had no memory of writing as its own fabrication and told the user it had faked the consult and that the tool was not callable (measured: 4 real consults, 4 verbatim-matching blocks in history, 0 fabrications — it disowned every one). The restore also has to run *after* `applyIntercepts`, or the reconstructed pair matches the intercept's rewrite loop and spawns a fresh advisor run. The advisor's own transcript is restored the same way and from the same helper: shown the excised history it cannot see the consult it just answered, so it confirms the executor's false "I never called it" rather than correcting it — that is where the apology loop got its confidence. The anchor is the last block the round carried into the continuation — the text that preceded the call, or its thinking when the model wrote no text — else the first block the continuation emitted: text, thinking, or, when the model went straight from advice to action, its `tool_use` id (ids round-trip because `tool_result` pairing depends on them; thinking round-trips verbatim). Anchoring after the round's own blocks is what keeps the next turn's restored history identical to what the continuation sent. Known limits: a rewind past the anchor drops the advice with it; two consults whose anchor text is byte-identical collapse onto one, so the later advice wins; and a continuation that produced no blocks at all records nothing rather than guessing a position.

**The advisor is skipped for a request with no tools.** Such a request has no next action to steer — it is one of the harness's one-shot side calls (summarise a fetched page, title a chat), not an agent loop. They were consulting anyway: in one measured session 6 of 7 consults came from 2-message toolless calls, spending 50s of Opus-tier advisor time on requests that could not act on a word of it. The gate covers both halves — no tool definition and no executor prompt from the intercept, and the gateway declines to hold a turn open for a consult it never offered. When the continuation *fails* there is no anchor to record against, so the failure note repeats the advice verbatim inside an `<advisor_guidance>` block: an ordinary text block does round-trip. If a future harness does replay the blocks, C6 turns them into the same shape — keep C6. A three-part guard keeps the advisor child from re-injecting or recursing: (1) `CORTI_ADVISOR_NOINJECT=1` stamps a `noadvisor-` marker on the child's token, which the gateway's `wantsNoAdvisor` turns into `skipAdvisor: true`; (2) `CORTI_NO_MANAGE_GATEWAY=1` keeps a debug-mode mismatch from making the child restart-kill its parent gateway mid-consult; (3) `maxBuffer: 32 MB` bounds the child's combined stdout.

The advisor child reasons at **high effort by default** (`CORTI_ADVISOR_EFFORT`, the official advisor default), not the `medium` that adaptive thinking maps to — the advisor's value is in its reasoning, so it gets a deeper pass than a routine turn.

> **Upgrading from `CORTI_ADVISOR_TOOL`:** the advisor is now controlled by `CORTI_ADVISOR`; the former `CORTI_ADVISOR_TOOL` is removed — set `CORTI_ADVISOR=on` to get the old behavior, or leave it unset for the mode default (on in `openai`).

## `anthropic` mode

```bash
corti-bridge --anthropic
```

Points **this session** at the gateway's pass-through route instead of the translating one — no translation, every path forwarded, auth swap only. It changes nothing about the gateway: one process serves both routes at all times, so the flag costs no restart and does not disturb sessions running in the other mode. `count_tokens` is still answered locally by the estimator on both routes.

Mechanically, the wrapper exports `ANTHROPIC_BASE_URL=http://127.0.0.1:4192/anthropic` rather than the bare origin, and the gateway dispatches on that prefix. You only need to know this if you are curling the gateway by hand or reading raw debug-log paths.

`openai` mode is the default because pass-through loses something Claude Code relies on (see below), which the translation layer supplies. Use `openai` mode unless you have a reason not to.

Pass-through forwards every `anthropic-*` request header as an open list and preserves the
request's query string (`/v1/messages?beta=true`), never an allowlist: Claude Code pairs each new
capability with new headers/fields, and pinning the known set strips the next one on the release
that ships it (per Anthropic's gateway compatibility guide). The auth swap is unaffected.

Auto mode in this mode: the server-side check fails here too. Corti's `/anthropic` receives the
`safeguards` field but returns no `safeguard_results` (it is a translation layer, not Anthropic's
API), so the wrapper sets `CLAUDE_CODE_AUTO_MODE_SERVER=0` in both modes (see Known degradations).
It also points Claude Code's own classifier at the haiku tier with `CLAUDE_CODE_AUTO_MODE_MODEL`
(unless set). Left on the default sonnet tier, a reasoning model, every check came back empty:
`/anthropic` drops reasoning, the classifier spent its 2112-token budget there, and each action
failed with "cannot determine the safety". The `</block>` verdict recovery that rescues this in
`openai` mode can't run on pass-through. The instant haiku tier answers in plain text, and a port
probe was allowed while piping `~/.zsh_history` to an external IP was denied.

Use `anthropic` mode to escape-hatch a translation bug, or as a comparison harness: run `corti-bridge` and `corti-bridge --anthropic` **at the same time**. Both write to the same debug log, so the two modes interleave by timestamp in one file — compare by request id rather than diffing two logs from two gateway lifetimes.

The cost is specific and worth knowing before you reach for it: Corti's `/anthropic` endpoint drops input-token accounting on streaming responses. `message_start` reports `usage: {"input_tokens": 0, "output_tokens": 0}` and `message_delta` carries only `output_tokens` — no input count, no cache fields. Claude Code always streams, so in this mode every transcript records zero input tokens and context/cost readouts stop working. Non-streaming requests to the same endpoint return full usage, so no request parameter fixes it. Tool use is unaffected.

### The advisor in `anthropic` mode (experimental, off by default)

The advisor is **off by default in `anthropic` mode** (`CORTI_ADVISOR=auto`). The inline hold-and-continue above is a translator-stream hook: pass-through has no translator stream, so it can't fire here. With `CORTI_ADVISOR=on` the tool is still injected and its `tool_result` is synthesized by the same spawn, but the delivery differs — it arrives as a **next-turn `tool_result` rewrite, not inline**. The flow: the model calls `consult_advisor`, the client (Claude Code does this) synthesizes an `is_error` `tool_result` for the unknown tool and round-trips it, and the intercept rewrites that result with the advisor's output on the next request. There is no "Advising" indicator; the executor reads the advice on its next turn.

This depends on the client synthesizing an `is_error` tool_result for the unknown tool — if it doesn't, the model sees an unhandled-tool error with no recovery. Because of that client dependency and the loss of the inline experience, prefer `openai` mode for the advisor.

## PATH and uninstalling

The wrapper installs to `~/.local/bin`, which is **not** on macOS's default `PATH` and is only sometimes on Linux's. When it's missing, `setup.sh` offers to add it to your shell config — `.zshrc` for zsh, `.bash_profile` and `.bashrc` for bash, `~/.config/fish/conf.d/corti-bridge.fish` for fish. It backs the file up first, marks what it added, and can only ever add it once. Decline with `--no-modify-path` and it prints the line for you to add yourself.

Nothing it writes takes effect in the terminal you ran it from — a script can't change its parent shell. Open a new terminal, or `source` the file it names.

```bash
./setup.sh --uninstall
```

removes the wrapper and the PATH block (a symlinked startup file is edited through the link, after a backup). It leaves `~/.corti-bridge` alone, since that's your model mapping and profile choice, and prints the path so you can delete it yourself.

An npm install writes nothing outside npm's prefix and `~/.corti-bridge`: `npm rm -g @corti/bridge` removes it, and the state directory stays for the same reason.

## Install modes

The same tree ships two ways, and the wrapper works out which one it is running from at startup:

| | clone | npm package |
|---|---|---|
| Install | `./setup.sh` copies `bin/corti-bridge` to `~/.local/bin`, baking the clone path into `PROXY_DIR` | `npm i -g @corti/bridge` links the bin into npm's prefix |
| Configure | `./setup.sh` (same run) | `corti-bridge setup` |
| Re-detect models | `./setup.sh --fresh` | `corti-bridge setup --fresh` |
| Update | `corti-bridge update` (git pull) | `npm i -g @corti/bridge@latest`; `corti-bridge update` prints that command |
| Update notice | once a day, commits behind `main` | once a day, a newer release on npm (`npm view`, cached; a prerelease install is never prompted) |
| Uninstall | `./setup.sh --uninstall` | `npm rm -g @corti/bridge` |

**Moving a clone install to npm.** `npm i -g @corti/bridge`, then `"$(npm prefix -g)/bin/corti-bridge" migrate` (a clone wrapper copied before `migrate` existed would pass the word to `claude`). Migrate checks that an npm install of corti-bridge is the next `corti-bridge` on `PATH`, then removes the clone's wrapper from `~/.local/bin`. It removes the PATH block from every shell's startup file only when that directory holds nothing else, because other programs there (often `claude` itself) may need it. It never touches the clone, your settings in `~/.corti-bridge` (it only records that the notice is done) or a running gateway: a gateway the clone started keeps running the clone's code until `corti-bridge restart`, so restart before deleting the clone. Anything unexpected (a wrapper `setup.sh` didn't write, a symlink into a clone, a non-npm `corti-bridge` next on `PATH`, `CORTI_PROXY_DIR` set) is refused with nothing changed; an edited PATH block is left in place while the wrapper is still removed. A version-manager shim that isn't a symlink into the package (Volta, for example) is not recognised as an npm install and is refused. A clone on `main` shows a one-time notice about this after a session.

- **Finding the code.** `PROXY_DIR` comes from `CORTI_PROXY_DIR` if set, then the path `setup.sh` baked in, then the wrapper's own location: it follows `$0` through symlinks (npm's bin is a relative symlink) and takes the physical directory above `bin/`. Running `bin/corti-bridge` straight from a clone therefore works without `setup.sh`.
- **The mode** is `clone` when that directory has a `.git` directory (the test the update check and doctor already make, so `npm link` of a clone behaves as a clone). It is `package` when it has `package.json` but no `setup.sh`: the published package never ships `setup.sh`. Anything else is `unknown`, which covers a git worktree (`.git` is a file) and a source tarball. Those behave as they did before npm packaging: `update` refuses ("not a git clone") and doctor runs its clone checks. `setup --json` reports the mode as `install_mode`.
- **One gateway, shared state.** Both modes use port 4192, the same pid file, and `~/.corti-bridge`. With a clone and an npm install both on `PATH`, whichever comes first runs, and once their code differs each launch sees the other's gateway as a stale build and restarts it, dropping that install's live sessions. Keep one install; `doctor` lists every `corti-bridge` on `PATH`. The same applies to npm installs under two Node versions (nvm, fnm): each version has its own copy and its own bin directory.
- **The advisor child runs from the gateway's own install.** The gateway spawns it as a bare `corti-bridge` from its own `PATH`. An npm install's bin directory can drop off that `PATH` (another Node version, `npx`), so for npm installs the wrapper puts `$PROXY_DIR/bin` first on the gateway's `PATH`; that directory holds only the unbaked wrapper, which resolves to the same tree. Clone installs keep today's lookup.
- **Upgrading under a running gateway.** The gateway holds its code in memory; `npm i -g` replaces the files underneath it. The next launch sees a new build fingerprint and restarts it. Until then a session keeps the old code, and an advisor consult started while npm is mid-replace can fail once.
- **Versions.** `corti-bridge --version` prints `package.json`'s version. Releases set it at publish time; a clone reports the placeholder `0.0.0-development`.

## Scripted setup

`corti-bridge setup --json` is for tools that install the bridge and configure it headless (corti-cli does). It is the configure half of `./setup.sh`: dependency and credential checks, the Claude Code profile (`~/.claude`, the `--yes` default), and model detection into `models.env`. It never edits `PATH` or shell files. With `--json` it never prompts either: `--json` implies `--yes`, and nothing reads a terminal (plain `corti-bridge setup` asks the profile question unless `--yes` is given). Credentials come from `CORTI_BEARER` and `CORTI_BASE_URL` in its environment, or from corti-cli's `~/.env` block when the environment sets neither (see the Environment reference); the bearer is never printed.

Progress goes to stderr. Stdout carries exactly one JSON object, also when a check aborts the run or the process is killed. Two exceptions: `--json --help` leaves stdout empty and exits 0 (help configures nothing), and a broken install prints a reduced object with only `ok`, `reason` (`install_broken`), `version` and `install_mode`. `install_mode` is `package`, `clone` or `unknown` (a worktree or source tarball); `version` is `null` when `package.json` is unreadable.

```json
{"ok":false,"reason":"models_unreachable","version":"1.2.0","install_mode":"package",
 "claude_found":true,"creds":true,"missing":[],"http_status":null,
 "models_written":false,"models_present":false,"models_file":"/home/me/.corti-bridge/models.env",
 "profile_written":true,"profile_dir":"/home/me/.claude",
 "profile_file":"/home/me/.corti-bridge/profile.env","state_dir":"/home/me/.corti-bridge"}
```

Exit code 0 means `ok: true`; 1 means not ready, and `reason` says why:

| reason | meaning |
|---|---|
| `creds_missing` | `CORTI_BEARER` or `CORTI_BASE_URL` unset in the environment and not readable from the `~/.env` block (`missing` names which); nothing written |
| `base_url_invalid` | `CORTI_BASE_URL` is not `https://ai.<env>.corti.app/v1`; nothing written |
| `node_missing`, `node_too_old`, `curl_missing` | a hard dependency is absent; nothing written |
| `root_refused` | run as root (would leave root-owned state); `CORTI_ALLOW_ROOT=1` overrides |
| `state_dir_unwritable` | `~/.corti-bridge` (or `CORTI_PROXY_CONFIG_DIR`) can't be created or written |
| `models_unreachable` | Corti's `/models` did not answer (network, VPN, DNS) |
| `credentials_rejected` | `/models` answered 401 or 400 (`http_status` says which) |
| `models_http_error` | `/models` answered another non-200 status (`http_status`) |
| `models_parse_failed` | the catalog came back but could not be ranked |
| `catalog_invalid` | the `--catalog` file is unreadable, not a `/models` body, or holds no model the ranker can use; nothing written |
| `profile_incomplete` | an existing `profile.env` won't load (a launch sources it); setup leaves it alone: run `corti-bridge setup --fresh` |
| `profile_write_failed` | `profile.env` could not be written (read-only file, or a directory in its place) |
| `models_write_failed` | `models.env` could not be written; any previous file is left as it was |
| `models_incomplete` | an existing `models.env` won't load (a launch sources it) or lacks a tier; setup leaves it alone, so a plain rerun can't fix it: run `corti-bridge setup --fresh` |
| `claude_missing` | configuration finished, but `claude` is not on `PATH`, so nothing can launch yet |
| `usage` | unknown option, or `--catalog` without a file |
| `interrupted` | killed by INT, TERM or HUP (exit 130, 143 or 129) |
| `install_broken` | a file the setup verb needs is missing from the install (reduced object); reinstall |
| `internal` | the run died without naming a reason |

Re-running is safe and is the retry path for network and credential reasons: an existing `profile.env` and `models.env` are kept byte for byte, pins included (`models_written: false`, `models_present: true`), so a run that stopped at `models_unreachable` completes on the next try. `models_incomplete` is the exception: the kept file is the problem. `--fresh` re-detects models from scratch and re-asks the profile, exactly as `./setup.sh --fresh` does: no pinned tier is kept, and under `--yes`/`--json` the profile goes back to `~/.claude`. To pick a model per tier, use `corti-bridge models`. `--catalog <file>` ranks the models in a `GET /models` response body instead of fetching the list: drop the `data` entries you don't want and keep the rest as returned, since ranking reads `id`, `max_input_tokens`, `capabilities` and `effort`. Ranking is unchanged, so a tier the file can't fill borrows from the one above it. Every run with `--catalog` re-ranks every tier that is not pinned to a model in the file, without fetching `/models` (the fable fingerprint probe still runs unless fable is pinned) and keeps an existing profile. A pin (`corti-bridge models`) survives when the file holds its model and the ranker can use it; otherwise that tier re-ranks from the file and setup says so, so no tier is ever backed by a model the caller left out. `--catalog --fresh` drops every pin, as `--fresh` always does, and resets the profile. A bad file fails before anything is written. Pass `--experimental` too when the file holds a beta model: the gateway looks models up in the catalog that flag selects. The network steps are bounded (about 55 seconds worst case), so give the process at least a minute. A killed run still prints its one object, with `reason: "interrupted"`. A signal sent to the shell alone is handled once the network call in flight returns (up to 20 seconds); signalling the process group ends it at once. Treat success as exit 0 with `ok: true`.

`corti-bridge doctor` exits 0 when every check is OK, 1 with warnings, and 2 with failures, including an install too broken for doctor to run. A fresh install warns until the first launch starts a gateway, so callers should treat only 2 as broken.

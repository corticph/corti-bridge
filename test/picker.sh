#!/bin/sh
# Launch-time /model picker: lib/picker.mjs, the gateway's GET /picker, and the wrapper's
# picker_settings. Offline: a local stub stands in for Corti's catalog. Needs node + openssl.
#
# Run: sh test/picker.sh
set -eu
REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRATCH=$(mktemp -d)
FAILED=0
STUB_PID=""
GW_PID=""
GW_PORT=4297
EMPTY_STUB_PID=""
EMPTY_GW_PID=""
# A corti-bridge session exports these; inherited, they would change what the wrapper sends.
unset CORTI_DEBUG CORTI_DEBUG_DIR CORTI_EXPERIMENTAL CLAUDE_CODE_MODEL_CAPABILITIES \
  ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL ANTHROPIC_DEFAULT_FABLE_MODEL \
  ANTHROPIC_DEFAULT_OPUS_MODEL_DESCRIPTION ANTHROPIC_DEFAULT_SONNET_MODEL_DESCRIPTION \
  ANTHROPIC_DEFAULT_HAIKU_MODEL_DESCRIPTION ANTHROPIC_DEFAULT_FABLE_MODEL_DESCRIPTION
cleanup() {
  for _p in "$GW_PID" "$STUB_PID" "$EMPTY_GW_PID" "$EMPTY_STUB_PID"; do
    [ -n "$_p" ] && { kill "$_p" 2>/dev/null || :; wait "$_p" 2>/dev/null || :; }
  done
  rm -rf "$SCRATCH"
}
trap cleanup EXIT

check() {
  if [ "$2" = "$3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s (expected %s, got %s)\n' "$1" "$3" "$2"
    FAILED=$((FAILED + 1))
  fi
}

cd "$SCRATCH"
cat > catalog.json <<'EOF'
{"data":[
 {"id":"corti-s1","max_input_tokens":1048576,"capabilities":{"reasoning":true,"image_input":false,"tool_call":true},"effort":{"supported":true,"levels":["low","high","max"]}},
 {"id":"corti-s1-mini","max_input_tokens":262144,"capabilities":{"reasoning":true,"image_input":true,"tool_call":true},"effort":{"supported":true,"levels":["low","medium","xhigh"]}},
 {"id":"corti-s1-instant","max_input_tokens":1048576,"capabilities":{"reasoning":false,"tool_call":true}},
 {"id":"corti-s1-beta","max_input_tokens":1048576,"capabilities":{"reasoning":true,"tool_call":true},"effort":{"supported":true,"levels":["low","high","max"]}},
 {"id":"qwen3.8-27b","max_input_tokens":262144,"capabilities":{"reasoning":true,"image_input":true,"tool_call":true},"effort":{"supported":true,"levels":["low","medium","xhigh"]}},
 {"id":"small-chat","max_input_tokens":32768,"capabilities":{"tool_call":true}},
 {"id":"corti-s1-embedding","max_input_tokens":16384},
 {"id":"joey-1","max_input_tokens":16384}
]}
EOF

# --- lib/picker.mjs ---
node --input-type=module - "$REPO" > pure.tsv <<'EOF'
import fs from "node:fs";
const { pickerSettings, describe, effortCaps } = await import(`${process.argv[2]}/lib/picker.mjs`);
const catalog = JSON.parse(fs.readFileSync("catalog.json", "utf8")).data;
const tiers = { opus: "corti-s1", sonnet: "corti-s1-mini", haiku: "corti-s1-mini" };
const s = pickerSettings(catalog, { tiers });
const rows = (x) => (x.modelPicker?.options ?? []).map((o) => o.model).join(",");
const out = (name, got, want) => console.log([name, got, want].join("\t"));
out("rows: usable models the tiers don't show, betas left out", rows(s), "corti-s1-instant,qwen3.8-27b");
out("rows: tool-less, embedding and small-window models are never listed", /embedding|joey|small-chat/.test(JSON.stringify(s)), false);
out("rows: experimental adds the betas", rows(pickerSettings(catalog, { tiers, experimental: true })), "corti-s1-beta,corti-s1-instant,qwen3.8-27b");
out("rows: none when the user curates the picker", "modelPicker" in pickerSettings(catalog, { tiers, rows: false }), false);
out("env: a tier gets its subtitle", s.env.ANTHROPIC_DEFAULT_OPUS_MODEL_DESCRIPTION, "reasoning low/high/max · 1M context");
const kept = pickerSettings(catalog, { tiers: { opus: "corti-s1", fable: "corti-s1" }, keep: ["ANTHROPIC_DEFAULT_FABLE_MODEL_DESCRIPTION", "CLAUDE_CODE_MODEL_CAPABILITIES"] }).env;
out("env: a variable the launch already sets is left to it", Object.keys(kept).join(","), "ANTHROPIC_DEFAULT_OPUS_MODEL_DESCRIPTION");
out("describe: an instant model with images", describe({ max_input_tokens: 262144, capabilities: { reasoning: false, image_input: true } }), "instant · images · 256k context");
out("effortCaps: listed, missing and unsupported levels", effortCaps(catalog.slice(0, 3)), "corti-s1=effort,max_effort,-xhigh_effort;corti-s1-instant=-effort;corti-s1-mini=effort,-max_effort,xhigh_effort");
EOF
while IFS='	' read -r name got want; do check "$name" "$got" "$want"; done < pure.tsv

if ! command -v openssl >/dev/null 2>&1; then
  printf 'skip gateway and wrapper picker tests (openssl not installed)\n'
  exit "$FAILED"
fi

# --- gateway GET /picker, against a stub catalog ---
openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 1 -subj "/CN=127.0.0.1" >/dev/null 2>&1
# The catalog a stub serves comes from its MODE file: ok (catalog.json), empty, or cut (a body cut off mid-transfer).
cat > stub.mjs <<'EOF'
import fs from "node:fs";
import https from "node:https";
let hits = 0;
const mode = process.argv[2];
const s = https.createServer({ key: fs.readFileSync("key.pem"), cert: fs.readFileSync("cert.pem") }, (req, res) => {
  if (req.url === "/hits") return res.end(String(hits));
  if (req.url !== "/v1/models?experimental=true") return res.end("{}");
  hits++;
  const m = fs.readFileSync(mode, "utf8").trim();
  res.writeHead(200, { "content-type": "application/json" });
  if (m === "cut") { res.write('{"data":[{"id":"x"'); return setTimeout(() => res.socket.destroy(), 50); }
  res.end(m === "empty" ? '{"data":[]}' : fs.readFileSync("catalog.json"));
});
s.listen(0, "127.0.0.1", () => console.log(`PORT=${s.address().port}`));
EOF
# Short cache and retry windows, so refresh and retry are testable.
sed -e 's#^const BASE_URL_PATTERN = .*#const BASE_URL_PATTERN = /^https:\\/\\/127\\.0\\.0\\.1:[0-9]+\\/v1$/;#' \
  -e 's#^const CATALOG_TTL_MS = .*#const CATALOG_TTL_MS = 2000;#' \
  -e 's#^const CATALOG_COLD_RETRY_MS = .*#const CATALOG_COLD_RETRY_MS = 1500;#' "$REPO/gateway.mjs" > gateway.mjs
cp -R "$REPO/lib" "$REPO/translate.mjs" .
# $1 = mode file, $2 = gateway port, $3 = name; sets PORT_<name> and the pid vars via the caller.
start_stub() {
  node stub.mjs "$1" > "$3-stub.out" 2>&1 &
  _ss_i=0
  while ! grep -q '^PORT=' "$3-stub.out" 2>/dev/null && [ "$_ss_i" -lt 100 ]; do _ss_i=$((_ss_i + 1)); sleep 0.1; done
}
start_gw() {
  CORTI_BEARER=test CORTI_BASE_URL="https://127.0.0.1:$1/v1" CORTI_PORT="$2" NODE_TLS_REJECT_UNAUTHORIZED=0 \
    node gateway.mjs > "$3-gw.out" 2>&1 &
  _sg_i=0
  while ! grep -q "corti-proxy on" "$3-gw.out" 2>/dev/null && [ "$_sg_i" -lt 100 ]; do _sg_i=$((_sg_i + 1)); sleep 0.1; done
}
echo ok > main.mode
start_stub main.mode "$GW_PORT" main
STUB_PID=$!
UP=$(sed -n 's/^PORT=//p' main-stub.out)
start_gw "$UP" "$GW_PORT" main
GW_PID=$!
G="http://127.0.0.1:$GW_PORT"
pick() { curl -s -m 5 "$G/picker$1"; }
field() { node -e 'let s="";process.stdin.on("data",(d)=>(s+=d)).on("end",()=>{const j=JSON.parse(s);console.log(eval(process.argv[1]))})' "$1"; }

check "route: lists extra rows from the catalog" \
  "$(pick '?opus=corti-s1&sonnet=corti-s1-mini' | field 'j.modelPicker.options.map((o) => o.model).join(",")')" "corti-s1-instant,qwen3.8-27b"
check "route: rows=0 leaves the rows out" "$(pick '?opus=corti-s1&rows=0' | field '"modelPicker" in j')" "false"
check "route: experimental=1 lists betas" "$(pick '?opus=corti-s1&experimental=1' | field 'j.modelPicker.options.some((o) => o.model === "corti-s1-beta")')" "true"
check "route: keep leaves a variable out of env" "$(pick '?opus=corti-s1&keep=CLAUDE_CODE_MODEL_CAPABILITIES' | field '"CLAUDE_CODE_MODEL_CAPABILITIES" in j.env')" "false"
check "route: the catalog is fetched once, then cached" "$(curl -sk "https://127.0.0.1:$UP/hits")" "1"
check "route: an unknown path is still a 404" "$(curl -s -o /dev/null -w '%{http_code}' -m 5 "$G/pickers")" "404"
# Past the cache age a launch still gets the old list at once, and starts a refresh for the next.
node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync("catalog.json","utf8"));c.data.push({id:"fresh-model",max_input_tokens:262144,capabilities:{tool_call:true}});fs.writeFileSync("catalog.json",JSON.stringify(c))'
sleep 2.2
check "route: a stale catalog is served without waiting for the refresh" "$(pick '?opus=corti-s1' | grep -c fresh-model || :)" "0"
_i=0
while ! pick '?opus=corti-s1' | grep -q fresh-model && [ "$_i" -lt 20 ]; do _i=$((_i + 1)); sleep 0.1; done
check "route: the refresh brings in the new model" "$(pick '?opus=corti-s1' | grep -c fresh-model)" "1"

# --- a catalog Corti can't serve: 503 at once, a retry after the cold window, and a cut-off body ends ---
echo empty > bad.mode
start_stub bad.mode 4296 bad
EMPTY_STUB_PID=$!
EUP=$(sed -n 's/^PORT=//p' bad-stub.out)
start_gw "$EUP" 4296 bad
EMPTY_GW_PID=$!
B="http://127.0.0.1:4296/picker"
check "route: no catalog answers 503" "$(curl -s -o /dev/null -w '%{http_code}' -m 5 "$B")" "503"
curl -s -o /dev/null -m 5 "$B"
check "route: a failed fetch is not retried inside the window" "$(curl -sk "https://127.0.0.1:$EUP/hits")" "1"
check "route: the failure is logged" "$(grep -c 'GET /models failed (empty list)' bad-gw.out)" "1"
echo cut > bad.mode
sleep 1.6
check "route: a cut-off response still ends in a 503" "$(curl -s -o /dev/null -w '%{http_code}' -m 6 "$B")" "503"
check "route: it is retried after the window" "$(curl -sk "https://127.0.0.1:$EUP/hits")" "2"
_i=0
while ! grep -q 'GET /models failed (' bad-gw.out 2>/dev/null && [ "$_i" -lt 30 ]; do _i=$((_i + 1)); sleep 0.1; done
check "route: the cut-off attempt finishes and is logged" "$(grep -c 'GET /models failed' bad-gw.out)" "2"

# --- wrapper picker_settings, sourced on its own against the main gateway ---
awk '/^picker_settings\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$REPO/bin/corti-bridge" > picker_settings.sh
mkdir profile
ws() { (GATEWAY="$G"; profile_dir="$SCRATCH/profile"; ANTHROPIC_DEFAULT_OPUS_MODEL=corti-s1; . ./picker_settings.sh; picker_settings "$@"); }
check "wrapper: a launch gets the settings" "$(ws | field 'j.modelPicker.options.some((o) => o.model === "qwen3.8-27b")')" "true"
check "wrapper: a print run gets none" "$(ws -p hi)$(ws --print hi)" ""
check "wrapper: the caller's own --settings wins" "$(ws --settings '{}')$(ws --settings='{}')" ""
check "wrapper: a variable the user exported is kept" \
  "$( (CLAUDE_CODE_MODEL_CAPABILITIES=mine; export CLAUDE_CODE_MODEL_CAPABILITIES; ws) | field '"CLAUDE_CODE_MODEL_CAPABILITIES" in j.env')" "false"
mkdir .claude && printf '{"modelPicker":{"options":[]}}' > .claude/settings.local.json
check "wrapper: a project modelPicker keeps its rows" "$(ws | field '"modelPicker" in j')" "false"
rm -r .claude
printf '{"modelPicker":{"options":[]}}' > profile/settings.json
check "wrapper: a profile modelPicker keeps its rows" "$(ws | field '"modelPicker" in j')" "false"
check "wrapper: a down gateway launches without settings" "$( (GATEWAY=http://127.0.0.1:1; profile_dir=x; . ./picker_settings.sh; picker_settings) )" ""

echo ""
if [ "$FAILED" -eq 0 ]; then echo "all checks passed"; exit 0; fi
echo "$FAILED check(s) failed"
exit 1

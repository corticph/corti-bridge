#!/bin/sh
# Sandboxed install test. Zero dependencies — no bats, no shunit2.
#
# Every path setup.sh writes to is derived from $HOME, $CORTI_PROXY_BIN_DIR or
# $CORTI_PROXY_CONFIG_DIR, so redirecting those three into a scratch directory contains the whole
# thing. Nothing here touches the real home directory.
#
# Credentials stay unset so this stays hermetic and the model step exercises its skip path.
#
# Run: sh test/smoke.sh
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRATCH=$(mktemp -d)
FAILED=0

cleanup() { rm -rf "$SCRATCH"; }
trap cleanup EXIT

pass() { printf 'ok   %s\n' "$1"; }
fail() {
  printf 'FAIL %s\n' "$1"
  FAILED=$((FAILED + 1))
}

check() {
  if [ "$2" = "$3" ]; then
    pass "$1"
  else
    fail "$1 (expected '$3', got '$2')"
  fi
}

# grep -c prints 0 *and* exits 1 when there are no matches, and prints nothing at all when the
# file is missing, so neither the exit status nor the output alone is enough.
count_markers() {
  _n=$(grep -c 'corti-bridge: added by setup.sh' "$1" 2>/dev/null) || :
  [ -n "$_n" ] || _n=0
  printf '%s' "$_n"
}

# $1 shell name, $2 shell path, $3 rc file relative to the sandbox home
run_shell_case() {
  _name="$1"
  _shell="$2"
  _rc="$3"

  if [ ! -x "$_shell" ]; then
    printf 'skip %s (%s not installed)\n' "$_name" "$_shell"
    return 0
  fi

  _box="$SCRATCH/$_name"
  mkdir -p "$_box/home"

  # Creds set (shape-valid; the model step will fail on a dummy token, which is State B, not an
  # early-stop) so the wrapper installs and the rc block is written — giving the two-run
  # idempotency check something to be idempotent about. A naive impl checks $PATH instead of the
  # rc file and appends its block a second time.
  for _i in 1 2; do
    (
      HOME="$_box/home"
      CORTI_PROXY_BIN_DIR="$_box/bin"
      CORTI_PROXY_CONFIG_DIR="$_box/state"
      SHELL="$_shell"
      CORTI_BEARER=dummy CORTI_BASE_URL=https://ai.eu.corti.app/v1
      export HOME CORTI_PROXY_BIN_DIR CORTI_PROXY_CONFIG_DIR SHELL CORTI_BEARER CORTI_BASE_URL
      cd "$REPO" && sh ./setup.sh --yes
    ) >/dev/null 2>&1 || true
  done

  if [ -x "$_box/bin/corti-bridge" ]; then
    pass "$_name: wrapper installed and executable"
  else
    fail "$_name: wrapper missing or not executable"
  fi

  _markers=$(count_markers "$_box/home/$_rc")
  check "$_name: rc marker appears exactly once after two runs" "$_markers" "1"

  # The wrapper must point at this clone, not at the hardcoded in-repo default.
  if grep -q "CORTI_PROXY_DIR:-$REPO" "$_box/bin/corti-bridge" 2>/dev/null; then
    pass "$_name: wrapper PROXY_DIR points at this clone"
  else
    fail "$_name: wrapper PROXY_DIR was not substituted"
  fi

  # Uninstall must leave the rc file clean and the state directory alone.
  (
    HOME="$_box/home"
    CORTI_PROXY_BIN_DIR="$_box/bin"
    CORTI_PROXY_CONFIG_DIR="$_box/state"
    SHELL="$_shell"
    export HOME CORTI_PROXY_BIN_DIR CORTI_PROXY_CONFIG_DIR SHELL
    cd "$REPO" && sh ./setup.sh --uninstall
  ) >/dev/null 2>&1 || true

  _left=$(count_markers "$_box/home/$_rc")
  check "$_name: uninstall removes the rc block" "$_left" "0"

  if [ -f "$_box/state/profile.env" ]; then
    pass "$_name: uninstall leaves the state directory alone"
  else
    fail "$_name: uninstall deleted state it should have kept"
  fi
}

printf '# sandbox: %s\n\n' "$SCRATCH"

run_shell_case zsh /bin/zsh .zshrc
run_shell_case bash /bin/bash .bash_profile
run_shell_case fish "$(command -v fish 2>/dev/null || echo /nonexistent)" \
  .config/fish/conf.d/corti-bridge.fish

# A no-creds FIRST run (no wrapper present) must stop early: exit 1, install nothing, edit no
# rc file. This is the redesign's headline change — `./setup.sh && corti-bridge` becomes safe.
box="$SCRATCH/noninteractive"
mkdir -p "$box/home"
set +e
(
  HOME="$box/home"
  CORTI_PROXY_BIN_DIR="$box/bin"
  CORTI_PROXY_CONFIG_DIR="$box/state"
  SHELL=/bin/zsh
  export HOME CORTI_PROXY_BIN_DIR CORTI_PROXY_CONFIG_DIR SHELL
  unset CORTI_BEARER CORTI_BASE_URL
  cd "$REPO" && sh ./setup.sh </dev/null
) >/dev/null 2>&1
_ni_rc=$?
set -e

check "noninteractive: no-creds first run exits 1" "$_ni_rc" "1"

if [ -x "$box/bin/corti-bridge" ]; then
  fail "noninteractive: wrapper installed despite no-creds early-stop"
else
  pass "noninteractive: nothing installed on no-creds first run"
fi

nmark=$(count_markers "$box/home/.zshrc")
check "noninteractive: no rc file edited without consent" "$nmark" "0"

# A no-creds RE-run (wrapper already present) must NOT hard-stop: it warns and continues so the
# model step skips idempotently. Missing creds on an existing install is a runtime concern.
rebox="$SCRATCH/rerun"
mkdir -p "$rebox/home"
# First, install the wrapper with creds so the re-run sees it.
(
  HOME="$rebox/home"
  CORTI_PROXY_BIN_DIR="$rebox/bin"
  CORTI_PROXY_CONFIG_DIR="$rebox/state"
  SHELL=/bin/zsh
  CORTI_BEARER=dummy CORTI_BASE_URL=https://ai.eu.corti.app/v1
  export HOME CORTI_PROXY_BIN_DIR CORTI_PROXY_CONFIG_DIR SHELL CORTI_BEARER CORTI_BASE_URL
  cd "$REPO" && sh ./setup.sh --yes
) >/dev/null 2>&1 || true
# Then re-run WITHOUT creds. It must NOT early-stop (missing creds on an existing install is a
# runtime concern, not an install blocker): it proceeds past the creds step and lands in State B
# (exit 1) only because the model step skips — not because it hard-stopped at creds. The wrapper
# survives either way.
set +e
(
  HOME="$rebox/home"
  CORTI_PROXY_BIN_DIR="$rebox/bin"
  CORTI_PROXY_CONFIG_DIR="$rebox/state"
  SHELL=/bin/zsh
  export HOME CORTI_PROXY_BIN_DIR CORTI_PROXY_CONFIG_DIR SHELL
  unset CORTI_BEARER CORTI_BASE_URL
  cd "$REPO" && sh ./setup.sh --yes
) >/dev/null 2>&1
_re_rc=$?
set -e

# The distinguishing signal is the early-stop message, not the exit code: State B (model step
# skipped) also exits 1. A re-run that early-stopped would print "Nothing was installed" and
# leave no wrapper; one that continued reaches the verdict with the wrapper intact.
if [ -x "$rebox/bin/corti-bridge" ]; then
  pass "rerun: wrapper survives a no-creds re-run (no early-stop)"
else
  fail "rerun: no-creds re-run early-stopped (wrapper gone)"
fi

# An uninstalled wrapper still holds the placeholder PROXY_DIR; it must say so, not poll for 20s.
# --restart reaches gateway_start without needing claude on PATH, which keeps this hermetic.
guard_out=$(CORTI_PORT=45917 CORTI_PROXY_DIR="$SCRATCH/nowhere" CORTI_BEARER=dummy \
  CORTI_BASE_URL=https://ai.eu.corti.app/v1 sh "$REPO/bin/corti-bridge" --restart 2>&1 || true)
case "$guard_out" in
  *"no gateway.mjs at"*) pass "wrapper: missing gateway.mjs fails fast" ;;
  *) fail "wrapper: missing gateway.mjs (got '$guard_out')" ;;
esac

# State-dir migration: a pre-rename ~/.corti-claude is copied to ~/.corti-bridge
# when no CORTI_PROXY_CONFIG_DIR is set. --restart resolves CORTI_DIR (running
# _resolve_state_dir) before the gateway.mjs check, so the migration happens.
_mig="$SCRATCH/migrate"
mkdir -p "$_mig/home/.corti-claude" "$_mig/home/.corti-bridge"
printf 'OPUS=corti-s1\n' > "$_mig/home/.corti-claude/models.env"
printf 'CLAUDE_CONFIG_DIR=/x\n' > "$_mig/home/.corti-claude/profile.env"
HOME="$_mig/home" CORTI_PORT=45918 CORTI_PROXY_DIR="$SCRATCH/nowhere" \
  CORTI_BEARER=dummy CORTI_BASE_URL=https://ai.eu.corti.app/v1 \
  sh "$REPO/bin/corti-bridge" --restart >/dev/null 2>&1 || true
if [ -f "$_mig/home/.corti-bridge/models.env" ] && [ -f "$_mig/home/.corti-bridge/profile.env" ]; then
  pass "migrate: ~/.corti-claude config copied to ~/.corti-bridge"
else
  fail "migrate: ~/.corti-bridge missing copied config"
fi

# Idempotent: a second run must not re-copy (and must not clobber). models.env
# content survives unchanged.
printf 'OPUS=overwritten\n' > "$_mig/home/.corti-claude/models.env"
HOME="$_mig/home" CORTI_PORT=45919 CORTI_PROXY_DIR="$SCRATCH/nowhere" \
  CORTI_BEARER=dummy CORTI_BASE_URL=https://ai.eu.corti.app/v1 \
  sh "$REPO/bin/corti-bridge" --restart >/dev/null 2>&1 || true
if [ "$(cat "$_mig/home/.corti-bridge/models.env")" = "OPUS=corti-s1" ]; then
  pass "migrate: idempotent — existing ~/.corti-bridge not clobbered"
else
  fail "migrate: re-copied over existing config (not idempotent)"
fi

. "$REPO/lib/ui.sh"
. "$REPO/lib/models.sh"
. "$REPO/lib/profile.sh"

# Relative profile paths must resolve to empty so the caller warns and falls back.
check "profile: absolute path passes through" "$(profile_resolve_dir /srv/claude)" "/srv/claude"
check "profile: bare ~ becomes \$HOME" "$(profile_resolve_dir '~')" "$HOME"
check "profile: ~/ prefix expands" "$(profile_resolve_dir '~/profile-test')" "$HOME/profile-test"
check "profile: inner ~ is left alone" "$(profile_resolve_dir '/opt/~/x')" "/opt/~/x"
check "profile: relative path refused" "$(profile_resolve_dir some/rel)" ""
check "profile: empty input refused" "$(profile_resolve_dir '')" ""

FABLE_ENV='ANTHROPIC_DEFAULT_FABLE_MODEL="alias-of-opus"
ANTHROPIC_DEFAULT_FABLE_MODEL_NAME="alias-of-opus"
ANTHROPIC_DEFAULT_FABLE_MODEL_SUPPORTED_CAPABILITIES="thinking"
ANTHROPIC_DEFAULT_OPUS_MODEL="the-opus-one"'

# grep -c exits 1 on zero matches, which set -e would take as a failed test run.
count_fable() {
  _n=$(printf '%s\n' "$1" | grep -c '^ANTHROPIC_DEFAULT_FABLE_MODEL') || :
  [ -n "$_n" ] || _n=0
  printf '%s' "$_n"
}

models_fingerprint() { printf 'one-and-the-same'; }
check "fable: dropped when it shares opus's pod" \
  "$(count_fable "$(models_dedupe_fable "$FABLE_ENV" 2>/dev/null)")" "0"

models_fingerprint() { printf 'fp-for-%s' "$1"; }
check "fable: kept when the pods differ" \
  "$(count_fable "$(models_dedupe_fable "$FABLE_ENV" 2>/dev/null)")" "3"

# An empty fingerprint (a cold-starting model) must not read as "different pod".
models_fingerprint() { :; }
check "fable: kept when the probe cannot answer" \
  "$(count_fable "$(models_dedupe_fable "$FABLE_ENV" 2>/dev/null)")" "3"

# --- models_unknown_window_line: same preserve pattern for the compact-skip switch ---
# Setting "1" makes the CLI compact only on the gateway's prompt-too-long 400; "0" is stored.
_uwdir="$(mktemp -d)"
check "uw-line: fresh default emits on" \
  "$(models_unknown_window_line /nonexistent)" 'CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT="1"'
printf 'CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT="0"\n' > "$_uwdir/models.env"
check "uw-line: stored 0 survives --fresh" \
  "$(models_unknown_window_line "$_uwdir/models.env")" 'CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT="0"'
rm -rf "$_uwdir"

# --- models_forward_thinking_line: fresh default on, stored "0" survives a --fresh regen ---
_ftdir="$(mktemp -d)"
check "ft-line: fresh default emits on" \
  "$(models_forward_thinking_line /nonexistent)" 'CORTI_FORWARD_THINKING="1"'
printf 'CORTI_FORWARD_THINKING="0"\n' > "$_ftdir/models.env"
check "ft-line: stored 0 survives --fresh" \
  "$(models_forward_thinking_line "$_ftdir/models.env")" 'CORTI_FORWARD_THINKING="0"'
rm -rf "$_ftdir"

# --- models_pick: stored flag lines survive --reset and the picker tail (call-site guard) ---
# The helper-level ft/uw checks pass even while the picker drops the stored lines, so this drives
# models_pick itself — catalog/fingerprint stubbed, CC_ASSUME_YES heads every menu prompt.
_pickle_dir="$(mktemp -d)"
PICK_CATALOG_JSON='{"data":[{"id":"corti-s1","max_input_tokens":1048576},{"id":"corti-s1-ultra","max_input_tokens":1048576},{"id":"corti-s1-mini","max_input_tokens":262144},{"id":"corti-s1-mini-instant","max_input_tokens":262144}]}'
models_fetch_catalog() { printf '%s' "$PICK_CATALOG_JSON"; }
models_fingerprint() { :; }
_pick_count() {
  _n=$(grep -c "$2" "$1" 2>/dev/null) || :
  [ -n "$_n" ] || _n=0
  printf '%s' "$_n"
}
mkdir -p "$_pickle_dir/reset"
printf 'ANTHROPIC_DEFAULT_HAIKU_MODEL_PIN="1"\nCORTI_EXPERIMENTAL="1"\nCORTI_FORWARD_THINKING="0"\nCLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT="0"\n' > "$_pickle_dir/reset/models.env"
( CORTI_PROXY_CONFIG_DIR="$_pickle_dir/reset" CORTI_BEARER=dummy CORTI_BASE_URL=https://example.invalid \
  models_pick --reset ) >/dev/null 2>&1
check "pick-reset: ft opt-out survives --reset" \
  "$(_pick_count "$_pickle_dir/reset/models.env" '^CORTI_FORWARD_THINKING="0"$')" "1"
check "pick-reset: uw opt-out survives --reset" \
  "$(_pick_count "$_pickle_dir/reset/models.env" '^CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT="0"$')" "1"
check "pick-reset: experimental opt-in preserved" \
  "$(_pick_count "$_pickle_dir/reset/models.env" '^CORTI_EXPERIMENTAL="1"$')" "1"
check "pick-reset: pins cleared by the reset" \
  "$(_pick_count "$_pickle_dir/reset/models.env" '_PIN="1"$')" "0"
mkdir -p "$_pickle_dir/pick"
printf 'CORTI_EXPERIMENTAL="1"\nCORTI_FORWARD_THINKING="0"\nCLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT="0"\n' > "$_pickle_dir/pick/models.env"
( CORTI_PROXY_CONFIG_DIR="$_pickle_dir/pick" CORTI_BEARER=dummy CORTI_BASE_URL=https://example.invalid \
  CC_ASSUME_YES=1 models_pick ) >/dev/null 2>&1
check "pick: ft opt-out survives the picker" \
  "$(_pick_count "$_pickle_dir/pick/models.env" '^CORTI_FORWARD_THINKING="0"$')" "1"
check "pick: uw opt-out survives the picker" \
  "$(_pick_count "$_pickle_dir/pick/models.env" '^CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT="0"$')" "1"
rm -rf "$_pickle_dir"
unset PICK_CATALOG_JSON _pickle_dir

# --- models_configure: --fresh starts from scratch, a pinned fable included ---
_pindir="$(mktemp -d)"
cat >"$_pindir/models.env" <<'PINENV'
ANTHROPIC_DEFAULT_FABLE_MODEL="corti-s1-mega"
ANTHROPIC_DEFAULT_FABLE_MODEL_NAME="corti-s1-mega"
ANTHROPIC_DEFAULT_FABLE_MODEL_SUPPORTED_CAPABILITIES="thinking,temperature,mid_conversation_system"
ANTHROPIC_DEFAULT_FABLE_MODEL_PIN="1"
CLAUDE_CODE_MAX_CONTEXT_TOKENS="1048576"
PINENV
models_fetch_catalog() { printf '{"data":[{"id":"corti-s1","max_input_tokens":262144}]}'; }
models_fingerprint() { :; }
( umask 022; CORTI_PROXY_CONFIG_DIR="$_pindir" CORTI_BEARER=dummy CORTI_BASE_URL=https://example.invalid \
  models_configure "$_pindir" 1 0 ) >/dev/null 2>&1
check "write: models.env keeps the umask mode, not mktemp's 0600" "$(ls -l "$_pindir/models.env" | cut -c1-10)" "-rw-r--r--"
check "fresh: a pinned fable is not carried over" \
  "$(models_env_get "$_pindir/models.env" ANTHROPIC_DEFAULT_FABLE_MODEL)" ""
check "fresh: no pin flag survives" \
  "$(grep -c '_PIN=' "$_pindir/models.env" || :)" "0"
check "fresh: the window comes from the catalog alone" \
  "$(models_env_get "$_pindir/models.env" CLAUDE_CODE_MAX_CONTEXT_TOKENS)" "262144"
check "fresh: auto-ranked tiers re-emit fresh" \
  "$(models_env_get "$_pindir/models.env" ANTHROPIC_DEFAULT_OPUS_MODEL)" "corti-s1"
rm -rf "$_pindir"

# --- models_configure: a failed write is a failure, never a half-written models.env ---
_wfdir="$(mktemp -d)"
printf 'OLD="1"\n' >"$_wfdir/models.env"
_wf_out="$(
  mktemp() { return 1; }
  _wf_rc=0
  CORTI_BEARER=dummy CORTI_BASE_URL=https://example.invalid models_configure "$_wfdir" 1 0 >/dev/null 2>&1 || _wf_rc=$?
  printf '%s:%s' "$_wf_rc" "${CC_MODELS_FAIL:-}"
)"
check "write: failed write reports models_write_failed" "$_wf_out" "1:models_write_failed"
check "write: failed write keeps the old file" "$(models_env_get "$_wfdir/models.env" OLD)" "1"
check "write: failed write leaves no temp file" "$(ls "$_wfdir" | grep -c 'models.env.' || :)" "0"
rm -f "$_wfdir/models.env"
mkdir "$_wfdir/models.env"
_wf_out="$(
  _wf_rc=0
  CORTI_BEARER=dummy CORTI_BASE_URL=https://example.invalid models_configure "$_wfdir" 1 0 >/dev/null 2>&1 || _wf_rc=$?
  printf '%s:%s' "$_wf_rc" "${CC_MODELS_FAIL:-}"
)"
check "write: a directory named models.env is a failure" "$_wf_out" "1:models_write_failed"
rm -rf "$_wfdir"

# --- load_models_env: the wrapper exports CORTI_EXPERIMENTAL without aborting ---
# The wrapper runs set -eu: a failing last command in load_models_env aborts every launch and
# restart, so an unset CORTI_EXPERIMENTAL must fall through cleanly, and a set one must still be
# exported. The function is extracted from the wrapper so the test does not run its main path.
_wle_fn="$(sed -n '/^load_models_env() {/,/^}/p' "$REPO/bin/corti-bridge")"
_wle_dir="$(mktemp -d)"
printf 'ANTHROPIC_DEFAULT_OPUS_MODEL="corti-s1"\n' > "$_wle_dir/models.env"
# Unset variable: the function must return 0 (a failure here aborts under set -eu).
_wle_rc="$(CORTI_DIR="$_wle_dir" sh -c '
  set -eu
  eval "$1"
  load_models_env
' sh "$_wle_fn" >/dev/null 2>&1; echo $?)"
check "wle: unset CORTI_EXPERIMENTAL does not abort" "$_wle_rc" "0"
# Set variable: the function must export it for the gateway.
_wle_got="$(CORTI_DIR="$_wle_dir" CORTI_EXPERIMENTAL=1 sh -c '
  set -eu
  eval "$1"
  load_models_env
  printf "%s" "${CORTI_EXPERIMENTAL:-}"
' sh "$_wle_fn" 2>/dev/null)"
check "wle: set CORTI_EXPERIMENTAL is exported" "$_wle_got" "1"
# Same set -eu fall-through for the forwarding switch, flowing into the wrapper export.
_wle_ft_rc="$(CORTI_DIR="$_wle_dir" sh -c '
  set -eu
  eval "$1"
  load_models_env
' sh "$_wle_fn" >/dev/null 2>&1; echo $?)"
check "wle: unset CORTI_FORWARD_THINKING does not abort" "$_wle_ft_rc" "0"
# The opt-out value: exported verbatim — the gateway reads "0" as off, any other value on.
_wle_ft="$(CORTI_DIR="$_wle_dir" CORTI_FORWARD_THINKING=0 sh -c '
  set -eu
  eval "$1"
  load_models_env
  printf "%s" "${CORTI_FORWARD_THINKING:-}"
' sh "$_wle_fn" 2>/dev/null)"
check "wle: set CORTI_FORWARD_THINKING=0 is exported verbatim" "$_wle_ft" "0"
# Same fall-through and export for the compact-skip switch, on the claude launch path.
_wle_uw_rc="$(CORTI_DIR="$_wle_dir" sh -c '
  set -eu
  eval "$1"
  load_models_env
' sh "$_wle_fn" >/dev/null 2>&1; echo $?)"
check "wle: unset unknown-window var does not abort" "$_wle_uw_rc" "0"
_wle_uw="$(CORTI_DIR="$_wle_dir" CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT=1 sh -c '
  set -eu
  eval "$1"
  load_models_env
  printf "%s" "${CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT:-}"
' sh "$_wle_fn" 2>/dev/null)"
check "wle: unknown-window skip exported verbatim" "$_wle_uw" "1"
# Claude Code's Fable row needs a model: with none in models.env it is the Opus tier's, exported.
# $1 = the exported variable to read; any further args are env assignments for the launch.
_wle_fable() {
  _wle_v="$1"
  shift
  env -u ANTHROPIC_DEFAULT_FABLE_MODEL -u ANTHROPIC_DEFAULT_FABLE_MODEL_DESCRIPTION -u ANTHROPIC_DEFAULT_OPUS_MODEL \
    CORTI_DIR="$_wle_dir" "$@" sh -c '
    set -eu
    eval "$1"
    load_models_env
    env | sed -n "s/^$2=//p"
  ' sh "$_wle_fn" "$_wle_v" 2>/dev/null
}
check "wle: Fable falls back to the Opus model at launch" "$(_wle_fable ANTHROPIC_DEFAULT_FABLE_MODEL)" "corti-s1"
printf 'ANTHROPIC_DEFAULT_FABLE_MODEL="corti-s1-ultra"\n' >>"$_wle_dir/models.env"
check "wle: a Fable set in models.env is kept" "$(_wle_fable ANTHROPIC_DEFAULT_FABLE_MODEL)" "corti-s1-ultra"
# A launch from inside a bridge session inherits the parent's fallback label.
check "wle: a Fable set in models.env gets no fallback description, even an inherited one" \
  "$(_wle_fable ANTHROPIC_DEFAULT_FABLE_MODEL_DESCRIPTION ANTHROPIC_DEFAULT_FABLE_MODEL_DESCRIPTION="same model as Opus")" ""
rm -rf "$_wle_dir"

# --- Packaged mode: npm pack -> scratch-prefix global install -> the corti-cli contract ---
# Exercises the wrapper through npm's relative bin symlink, never the real prefix or HOME.
if ! command -v npm >/dev/null 2>&1; then
  printf 'skip packaged mode (npm not installed)\n'
else
  _pk="$SCRATCH/pkg"
  _pk_name="$(sed -n 's/^  "name": "\(.*\)",$/\1/p' "$REPO/package.json")"
  mkdir -p "$_pk/tgz" "$_pk/home" "$_pk/bin" "$_pk/stubs"
  _pk_npm() { HOME="$_pk/home" npm_config_cache="$_pk/npm-cache" npm "$@" --no-audit --no-fund --loglevel=error; }
  # Pack a copy stamped with a sentinel version, so --version is checked against a real stamp.
  mkdir -p "$_pk/src"
  tar -cf - --exclude=.git --exclude=.context --exclude=test -C "$REPO" . | tar -xf - -C "$_pk/src"
  (cd "$_pk/src" && _pk_npm version 9.9.9-smoke --no-git-tag-version >/dev/null 2>&1) || :
  _pk_tgz="$(cd "$_pk/src" && _pk_npm pack --pack-destination "$_pk/tgz" 2>/dev/null | tail -1)"
  _pk_list="$(tar -tzf "$_pk/tgz/$_pk_tgz" 2>/dev/null || true)"
  _pk_has() { case "$_pk_list" in *"package/$1"*) echo yes ;; *) echo no ;; esac; }
  check "pkg: tarball ships the gateway" "$(_pk_has gateway.mjs)" "yes"
  check "pkg: tarball ships the configure lib" "$(_pk_has lib/configure.sh)" "yes"
  check "pkg: tarball ships the prompt files" "$(_pk_has lib/advisor-prompt.txt)" "yes"
  check "pkg: tarball leaves out tests" "$(_pk_has test/)" "no"
  check "pkg: tarball leaves out setup.sh" "$(_pk_has setup.sh)" "no"
  _pk_npm install -g --prefix "$_pk/prefix" "$_pk/tgz/$_pk_tgz" >/dev/null 2>&1 || :
  B="$_pk/prefix/bin/corti-bridge"
  [ -L "$B" ] && [ -x "$B" ] && _pk_link=yes || _pk_link=no
  check "pkg: npm links an executable bin" "$_pk_link" "yes"

  # A fixed, credential-free environment: nothing may leak in from the developer's shell.
  _pk_env() {
    env -u CORTI_BEARER -u CORTI_BASE_URL -u CORTI_PROXY_DIR -u CC_PROXY_DIR -u ANTHROPIC_DEFAULT_OPUS_MODEL \
      -u ANTHROPIC_DEFAULT_SONNET_MODEL -u ANTHROPIC_DEFAULT_HAIKU_MODEL -u ANTHROPIC_DEFAULT_FABLE_MODEL \
      HOME="$_pk/home" SHELL=/bin/zsh CORTI_PROXY_CONFIG_DIR="$_pk/home/.corti-bridge" \
      CORTI_PROXY_BIN_DIR="$_pk/bin" CORTI_PORT=45933 CORTI_NO_UPDATE_CHECK=1 NO_COLOR=1 "$@"
  }
  _pk_field() { node -e 'const o=JSON.parse(require("fs").readFileSync(0,"utf8"));process.stdout.write(JSON.stringify(o[process.argv[1]]))' "$1"; }

  _pk_v="$(_pk_env "$B" --version 2>/dev/null || true)"
  check "pkg: --version prints the stamped version" "$_pk_v" "9.9.9-smoke"
  # The gateway's PATH pin means the advisor child runs the package's bin/ by bare name.
  _pk_root="$(cd "$_pk/prefix/lib/node_modules/$_pk_name" && pwd -P)"
  check "pkg: bare name from the package bin/ resolves" \
    "$(_pk_env PATH="$_pk_root/bin:/usr/bin:/bin" corti-bridge --version 2>/dev/null)" "$_pk_v"
  check "pkg: --help lists setup" "$(_pk_env "$B" --help 2>/dev/null | grep -c '^       corti-bridge setup')" "1"
  _pk_up="$(_pk_env "$B" update 2>&1)" && _pk_uprc=0 || _pk_uprc=$?
  check "pkg: update exits 0" "$_pk_uprc" "0"
  case "$_pk_up" in *"npm i -g $_pk_name@latest"*) _pk_upok=yes ;; *) _pk_upok=no ;; esac
  check "pkg: update names the npm command" "$_pk_upok" "yes"

  _pk_doc="$(_pk_env "$B" doctor 2>/dev/null || true)"
  check "pkg: doctor ok on wrapper" "$(printf '%s\n' "$_pk_doc" | grep -c '^\[OK\] *wrapper *npm package')" "1"
  check "pkg: doctor no wrapper/proxy-dir FAIL" "$(printf '%s\n' "$_pk_doc" | grep -Ec '^\[FAIL\] *(wrapper|proxy-dir)')" "0"
  check "pkg: doctor no rc-block WARN" "$(printf '%s\n' "$_pk_doc" | grep -c '^\[WARN\] *rc-block')" "0"

  # setup --json, no creds: one object, creds_missing, nothing written anywhere.
  _pk_out="$(_pk_env "$B" setup --json </dev/null 2>/dev/null)" && _pk_rc=0 || _pk_rc=$?
  check "pkg: setup no-creds exits 1" "$_pk_rc" "1"
  check "pkg: setup no-creds reason" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"creds_missing"'
  check "pkg: setup no-creds names both vars" "$(printf '%s' "$_pk_out" | _pk_field missing)" '["CORTI_BEARER","CORTI_BASE_URL"]'
  check "pkg: setup stdout is one line" "$(printf '%s\n' "$_pk_out" | grep -c .)" "1"
  [ -e "$_pk/home/.corti-bridge" ] && _pk_sd=yes || _pk_sd=no
  check "pkg: setup no-creds writes no state" "$_pk_sd" "no"

  _pk_out="$(_pk_env CORTI_BEARER=x CORTI_BASE_URL=http://example.com "$B" setup --json </dev/null 2>/dev/null)" || :
  check "pkg: setup bad base url reason" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"base_url_invalid"'

  # Stub curl and claude: the catalog fetch answers per STUB_CURL, so every outcome is offline.
  cat >"$_pk/stubs/curl" <<'EOF'
#!/bin/sh
_out=''
_url=''
while [ $# -gt 0 ]; do
  case "$1" in
    -o) _out="$2"; shift ;;
    -w | -H | -d | --max-time) shift ;;
    http*) _url="$1" ;;
  esac
  shift
done
case "$_url" in */models*) ;; *) exit 0 ;; esac
case "${STUB_CURL:-ok}" in
  000) printf '000'; exit 7 ;;
  slow) : >"$STUB_MARK"; sleep 3; printf '000'; exit 7 ;;
  ok) printf '%s' "$STUB_CATALOG" >"$_out"; printf '200' ;;
  *) printf '{}' >"$_out"; printf '%s' "$STUB_CURL" ;;
esac
EOF
  printf '#!/bin/sh\necho "2.1.999 (Claude Code)"\n' >"$_pk/stubs/claude"
  chmod +x "$_pk/stubs/curl" "$_pk/stubs/claude"
  _pk_cat='{"data":[{"id":"corti-s1","max_input_tokens":1048576},{"id":"corti-s1-mini","max_input_tokens":262144},{"id":"corti-s1-mini-instant","max_input_tokens":262144}]}'
  # $1 = STUB_CURL mode; any further args go to setup.
  _pk_setup() {
    _pk_mode="$1"
    shift
    _pk_env CORTI_BEARER=pk-secret-bearer CORTI_BASE_URL=https://ai.eu.corti.app/v1 \
      PATH="$_pk/stubs:$PATH" STUB_CATALOG="$_pk_cat" STUB_CURL="$_pk_mode" "$B" setup --json "$@" </dev/null 2>"$_pk/err"
  }

  _pk_out="$(_pk_setup 000)" || :
  check "pkg: setup unreachable reason" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"models_unreachable"'
  check "pkg: setup unreachable still writes the profile" "$(printf '%s' "$_pk_out" | _pk_field profile_written)" "true"
  rm -rf "$_pk/home/.corti-bridge"
  _pk_out="$(_pk_setup 401)" || :
  check "pkg: setup rejected reason" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"credentials_rejected"'
  check "pkg: setup rejected status" "$(printf '%s' "$_pk_out" | _pk_field http_status)" "401"
  rm -rf "$_pk/home/.corti-bridge"
  _pk_out="$(_pk_setup ok)" && _pk_rc=0 || _pk_rc=$?
  check "pkg: setup success exits 0" "$_pk_rc" "0"
  check "pkg: setup success ok" "$(printf '%s' "$_pk_out" | _pk_field ok)" "true"
  check "pkg: setup success wrote models" "$(printf '%s' "$_pk_out" | _pk_field models_written)" "true"
  check "pkg: setup success profile dir" "$(printf '%s' "$_pk_out" | _pk_field profile_dir)" "\"$_pk/home/.claude\""
  check "pkg: setup never prints the bearer" "$(grep -c pk-secret-bearer "$_pk/err" || :)" "0"
  check "pkg: setup opus tier" "$(models_env_get "$_pk/home/.corti-bridge/models.env" ANTHROPIC_DEFAULT_OPUS_MODEL)" "corti-s1"

  # Rerun: user choices survive, even with Corti unreachable this time.
  printf 'ANTHROPIC_DEFAULT_OPUS_MODEL_PIN="1"\n' >>"$_pk/home/.corti-bridge/models.env"
  cp "$_pk/home/.corti-bridge/models.env" "$_pk/models.before"
  _pk_out="$(_pk_setup 000)" && _pk_rc=0 || _pk_rc=$?
  check "pkg: setup rerun exits 0" "$_pk_rc" "0"
  check "pkg: setup rerun keeps models" "$(printf '%s' "$_pk_out" | _pk_field models_written):$(printf '%s' "$_pk_out" | _pk_field models_present)" "false:true"
  cmp -s "$_pk/models.before" "$_pk/home/.corti-bridge/models.env" && _pk_same=yes || _pk_same=no
  check "pkg: setup rerun leaves models.env byte-identical" "$_pk_same" "yes"

  _pk_rcs=0
  for _pk_rcf in .zshrc .bashrc .bash_profile .profile .config/fish/conf.d/corti-bridge.fish; do
    [ -e "$_pk/home/$_pk_rcf" ] && _pk_rcs=$((_pk_rcs + 1))
  done
  check "pkg: no shell rc file written" "$_pk_rcs" "0"

  # Configured state with creds set: only real problems may fail, never the install mode.
  _pk_doc="$(_pk_env CORTI_BEARER=x CORTI_BASE_URL=https://ai.eu.corti.app/v1 PATH="$_pk/stubs:$PATH" "$B" doctor 2>/dev/null)" && _pk_rc=0 || _pk_rc=$?
  [ "$_pk_rc" != 2 ] && _pk_d2=yes || _pk_d2="no ($(printf '%s\n' "$_pk_doc" | grep '^\[FAIL\]' | head -3))"
  check "pkg: doctor on a configured npm install never exits 2" "$_pk_d2" "yes"
  # Healthy state must never be pointed at --reset, which clears pins.
  check "pkg: doctor verifies with --deep, not a pin-clearing reset" \
    "$(printf '%s\n' "$_pk_doc" | grep -c 'run corti-bridge doctor --deep to verify'):$(printf '%s\n' "$_pk_doc" | grep -c 'models --reset' || :)" "1:0"

  # A models.env a launch can't load is never reported ready, and setup leaves it for the user.
  cp "$_pk/home/.corti-bridge/models.env" "$_pk/models.good"
  { cat "$_pk/models.good"; printf 'CORTI_FOR'; } >"$_pk/home/.corti-bridge/models.env"
  cp "$_pk/home/.corti-bridge/models.env" "$_pk/models.cut"
  _pk_out="$(_pk_setup 000)" && _pk_rc=0 || _pk_rc=$?
  check "pkg: setup truncated models.env exits 1" "$_pk_rc" "1"
  check "pkg: setup truncated models.env reason" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"models_incomplete"'
  cmp -s "$_pk/models.cut" "$_pk/home/.corti-bridge/models.env" && _pk_same=yes || _pk_same=no
  check "pkg: setup leaves a truncated models.env untouched" "$_pk_same" "yes"
  : >"$_pk/home/.corti-bridge/models.env"
  _pk_out="$(_pk_setup 000)" || :
  check "pkg: setup empty models.env reason" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"models_incomplete"'
  sed 's/"//g' "$_pk/models.good" >"$_pk/home/.corti-bridge/models.env"
  _pk_out="$(_pk_setup 000)" || :
  check "pkg: setup accepts hand-edited unquoted values" "$(printf '%s' "$_pk_out" | _pk_field ok)" "true"
  cp "$_pk/models.good" "$_pk/home/.corti-bridge/models.env"

  # --fresh means what ./setup.sh --fresh means: re-detect from scratch (a broken file included,
  # no pin kept) and re-ask the profile, which --json answers with ~/.claude.
  { cat "$_pk/models.good"; printf 'CORTI_FOR'; } >"$_pk/home/.corti-bridge/models.env"
  _pk_out="$(_pk_setup ok --fresh)" || :
  check "pkg: setup --fresh repairs a truncated models.env" \
    "$(printf '%s' "$_pk_out" | _pk_field ok):$(printf '%s' "$_pk_out" | _pk_field models_written)" "true:true"
  { cat "$_pk/models.good"
    printf 'ANTHROPIC_DEFAULT_FABLE_MODEL="corti-s1-pinned"\nANTHROPIC_DEFAULT_FABLE_MODEL_PIN="1"\n'; } \
    >"$_pk/home/.corti-bridge/models.env"
  printf 'CLAUDE_CONFIG_DIR="%s"\n' "$_pk/custom-profile" >"$_pk/home/.corti-bridge/profile.env"
  _pk_out="$(_pk_setup ok --fresh)" || :
  _pk_mf="$_pk/home/.corti-bridge/models.env"
  check "pkg: setup --fresh drops a pinned fable" \
    "$(models_env_get "$_pk_mf" ANTHROPIC_DEFAULT_FABLE_MODEL):$(models_env_get "$_pk_mf" ANTHROPIC_DEFAULT_FABLE_MODEL_PIN)" ":"
  check "pkg: setup --fresh drops every pin" "$(grep -c '_PIN=' "$_pk_mf" || :)" "0"
  check "pkg: setup --fresh --json resets the profile like ./setup.sh --fresh --yes" \
    "$(models_env_get "$_pk/home/.corti-bridge/profile.env" CLAUDE_CONFIG_DIR)" "$_pk/home/.claude"
  cp "$_pk/models.good" "$_pk_mf"

  # --catalog ranks only the caller's models; STUB_CURL=000 proves /models is never fetched.
  _pk_pf="$_pk/home/.corti-bridge/profile.env"
  _pk_tiers() { for _t in OPUS SONNET HAIKU; do printf '%s ' "$(models_env_get "$_pk_mf" "ANTHROPIC_DEFAULT_${_t}_MODEL")"; done; }
  printf '{"data":[{"id":"corti-s1-mini","max_input_tokens":262144},{"id":"corti-s1-mini-instant","max_input_tokens":262144}]}' >"$_pk/cat-a.json"
  rm -rf "$_pk/home/.corti-bridge"
  _pk_out="$(_pk_setup 000 --catalog "$_pk/cat-a.json")" && _pk_rc=0 || _pk_rc=$?
  check "pkg: setup --catalog on a first run, without a fetch" \
    "$_pk_rc:$(printf '%s' "$_pk_out" | _pk_field models_written):$(printf '%s' "$_pk_out" | _pk_field profile_written)" "0:true:true"
  check "pkg: setup --catalog ranks only its models" "$(_pk_tiers)" "corti-s1-mini corti-s1-mini corti-s1-mini-instant "
  printf 'CLAUDE_CONFIG_DIR="%s"\n' "$_pk/custom-profile" >"$_pk_pf"
  printf '{"data":[{"id":"corti-s1","max_input_tokens":1048576},{"id":"corti-s1-mini-instant","max_input_tokens":262144}]}' >"$_pk/cat-b.json"
  # A pin survives when the new catalog holds its model (sonnet), and re-ranks when it doesn't (opus).
  sed 's/^ANTHROPIC_DEFAULT_SONNET_MODEL=.*/ANTHROPIC_DEFAULT_SONNET_MODEL="corti-s1-mini-instant"/' "$_pk_mf" >"$_pk/m.tmp"
  { cat "$_pk/m.tmp"; printf 'ANTHROPIC_DEFAULT_SONNET_MODEL_PIN="1"\nANTHROPIC_DEFAULT_OPUS_MODEL_PIN="1"\n'; } >"$_pk_mf"
  _pk_out="$(_pk_setup 000 --catalog "$_pk/cat-b.json")" || :
  check "pkg: setup --catalog keeps only the pins it still holds" \
    "$(_pk_tiers)$(grep '_PIN=' "$_pk_mf" | tr '\n' ' ')" \
    'corti-s1 corti-s1-mini-instant corti-s1-mini-instant ANTHROPIC_DEFAULT_SONNET_MODEL_PIN="1" '
  check "pkg: setup --catalog says which pin it dropped" "$(grep -c 'opus pin corti-s1-mini is not a usable model in the catalog' "$_pk/err" || :)" "1"
  check "pkg: setup --catalog keeps a custom profile" \
    "$(printf '%s' "$_pk_out" | _pk_field profile_written):$(models_env_get "$_pk_pf" CLAUDE_CONFIG_DIR)" "false:$_pk/custom-profile"
  cp "$_pk_pf" "$_pk/profile.custom"
  _pk_out="$(_pk_setup 000 --catalog "$_pk/cat-b.json" --fresh)" || :
  check "pkg: setup --catalog --fresh drops every pin" "$(_pk_tiers)$(grep -c '_PIN=' "$_pk_mf" || :)" "corti-s1 corti-s1 corti-s1-mini-instant 0"
  check "pkg: setup --catalog --fresh resets the profile" "$(models_env_get "$_pk_pf" CLAUDE_CONFIG_DIR)" "$_pk/home/.claude"
  cp "$_pk/profile.custom" "$_pk_pf"
  # A kept fable pin never repeats opus, even with the fingerprint probe offline.
  printf 'ANTHROPIC_DEFAULT_FABLE_MODEL="corti-s1-ultra"\nANTHROPIC_DEFAULT_FABLE_MODEL_PIN="1"\n' >>"$_pk_mf"
  printf '{"data":[{"id":"corti-s1-ultra","max_input_tokens":1048576},{"id":"corti-s1-mini-instant","max_input_tokens":262144}]}' >"$_pk/cat-u.json"
  _pk_setup 000 --catalog "$_pk/cat-u.json" >/dev/null || :
  check "pkg: setup --catalog drops a pinned fable that repeats opus" \
    "$(models_env_get "$_pk_mf" ANTHROPIC_DEFAULT_OPUS_MODEL):$(grep -c '^ANTHROPIC_DEFAULT_FABLE' "$_pk_mf" || :)" "corti-s1-ultra:0"
  printf 'ANTHROPIC_DEFAULT_FABLE_MODEL="corti-s1-ultra"\nANTHROPIC_DEFAULT_FABLE_MODEL_PIN="1"\n' >>"$_pk_mf"
  printf '{"data":[{"id":"corti-s1-ultra","max_input_tokens":1048576},{"id":"corti-s1","max_input_tokens":1048576}]}' >"$_pk/cat-u2.json"
  _pk_setup 000 --catalog "$_pk/cat-u2.json" >/dev/null || :
  check "pkg: setup --catalog keeps a pinned fable that is not opus" \
    "$(models_env_get "$_pk_mf" ANTHROPIC_DEFAULT_FABLE_MODEL):$(models_env_get "$_pk_mf" ANTHROPIC_DEFAULT_FABLE_MODEL_PIN)" "corti-s1-ultra:1"
  _pk_setup 000 --catalog "$_pk/cat-b.json" >/dev/null || :
  cp "$_pk_mf" "$_pk/models.cat"
  cp "$_pk_pf" "$_pk/profile.cat"
  printf '{"data":[{"id":"corti-s1"' >"$_pk/cat-bad.json"
  printf '{"data":[{"id":"corti-s1-embedding","max_input_tokens":16384}]}' >"$_pk/cat-none.json"
  for _pk_c in "$_pk/cat-bad.json" "$_pk/cat-none.json" "$_pk/cat-missing.json"; do
    _pk_out="$(_pk_setup ok --catalog "$_pk_c")" && _pk_rc=0 || _pk_rc=$?
    check "pkg: setup --catalog $(basename "$_pk_c") reason" "$_pk_rc:$(printf '%s' "$_pk_out" | _pk_field reason)" '1:"catalog_invalid"'
  done
  cmp -s "$_pk/models.cat" "$_pk_mf" && cmp -s "$_pk/profile.cat" "$_pk_pf" && _pk_same=yes || _pk_same=no
  check "pkg: setup with a bad catalog changes nothing" "$_pk_same" "yes"
  printf '{"data":[{"id":"corti-s1-mini-instant","max_input_tokens":262144},{"id":"x\\"$(touch %s)","max_input_tokens":262144}]}' \
    "$_pk/pwned" >"$_pk/cat-inj.json"
  _pk_out="$(_pk_setup 000 --catalog "$_pk/cat-inj.json")" || :
  [ -e "$_pk/pwned" ] && _pk_sd=yes || _pk_sd=no
  check "pkg: a catalog id with shell characters is skipped, never run" \
    "$(printf '%s' "$_pk_out" | _pk_field ok):$_pk_sd:$(grep -c '"x' "$_pk_mf" || :)" "true:no:0"
  mv "$_pk/home/.corti-bridge" "$_pk/state.keep"
  _pk_setup ok --catalog "$_pk/cat-bad.json" >/dev/null || :
  [ -e "$_pk/home/.corti-bridge" ] && _pk_sd=yes || _pk_sd=no
  check "pkg: setup with a bad catalog writes no state" "$_pk_sd" "no"
  rm -rf "$_pk/home/.corti-bridge"
  mv "$_pk/state.keep" "$_pk/home/.corti-bridge"
  _pk_out="$(_pk_setup ok --catalog)" || :
  check "pkg: setup --catalog without a file is usage" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"usage"'
  _pk_out="$(_pk_setup ok --catalog --yes)" || :
  check "pkg: setup --catalog never takes a flag as its file" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"usage"'
  cp "$_pk/models.good" "$_pk_mf"

  # The bearer's 9 chars prove the split at the first `=` and the kept space.
  _pk_dotenv() {
    printf 'CORTI_BEARER=outside\n# >>> corti-cli%s >>>\nCORTI_BEARER=env=bl ck\nCORTI_BASE_URL=%s\n# <<< corti-cli <<<\nFOO=1\n' \
      "$1" "${2:-https://ai.eu.corti.app/v1}" >"$_pk/home/.env"
  }
  _pk_cred() { _pk_env PATH="$_pk/stubs:$PATH" STUB_CATALOG="$_pk_cat" "$@"; }
  _pk_doc() { _pk_cred "$@" "$B" doctor 2>&1 || :; }
  _pk_dotenv ''
  _pk_out="$(_pk_cred "$B" setup --json </dev/null 2>"$_pk/err")" && _pk_rc=0 || _pk_rc=$?
  check "pkg: creds from the ~/.env block" "$_pk_rc:$(printf '%s' "$_pk_out" | _pk_field creds)" "0:true"
  check "pkg: doctor names the block" "$(_pk_doc | grep -c '(9 chars, source: ~/.env block)')" "1"
  check "pkg: block bearer never printed" "$({ _pk_doc; printf '%s' "$_pk_out"; cat "$_pk/err"; } | grep -c 'bl ck' || :)" "0"
  check "pkg: shell credentials win over the block" \
    "$(_pk_doc CORTI_BEARER=shell CORTI_BASE_URL=https://ai.eu.corti.app/v1 | grep -c '(5 chars, source: shell)')" "1"
  _pk_out="$(_pk_cred CORTI_BASE_URL=https://ai.eu.corti.app/v1 "$B" setup --json </dev/null 2>/dev/null)" || :
  check "pkg: a half-set shell never borrows the block" "$(printf '%s' "$_pk_out" | _pk_field missing)" '["CORTI_BEARER"]'
  _pk_dotenv '' http://example.com
  check "pkg: a plain launch reads the block" "$(_pk_cred "$B" </dev/null 2>&1 | grep -c 'CORTI_BASE_URL must look like' || :)" "1"
  _pk_dotenv ''
  mv "$_pk_mf" "$_pk/m.aside"
  # NO_MANAGE: a regressed guard must never start a gateway that calls Corti with the fixture bearer.
  _pk_out="$(_pk_cred CORTI_NO_MANAGE_GATEWAY=1 "$B" </dev/null 2>&1)" && _pk_rc=0 || _pk_rc=$?
  check "pkg: a launch without a tier mapping refuses" "$_pk_rc:$(printf '%s' "$_pk_out" | grep -c 'no Corti model mapping')" "1:1"
  check "pkg: --version works without a tier mapping" "$(_pk_cred "$B" --version 2>/dev/null)" "9.9.9-smoke"
  mv "$_pk/m.aside" "$_pk_mf"
  _pk_dotenv ' v2'
  _pk_out="$(_pk_cred "$B" setup --json </dev/null 2>/dev/null)" || :
  check "pkg: a marker with a version suffix is not a block" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"creds_missing"'
  printf '# >>> corti-cli >>>\nCORTI_BEARER=b\nCORTI_BASE_URL=https://ai.eu.corti.app/v1\n' >"$_pk/home/.env"
  _pk_out="$(_pk_cred "$B" setup --json </dev/null 2>/dev/null)" || :
  check "pkg: an unterminated block is not a block" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"creds_missing"'
  rm -f "$_pk/home/.env"

  # A kept profile.env a launch can't load is never reported ready either.
  cp "$_pk/home/.corti-bridge/profile.env" "$_pk/profile.keep"
  printf 'CORTI_FOR' >>"$_pk/home/.corti-bridge/profile.env"
  _pk_out="$(_pk_setup 000)" || :
  check "pkg: setup truncated profile.env reason" "$(printf '%s' "$_pk_out" | _pk_field reason)" '"profile_incomplete"'
  cp "$_pk/profile.keep" "$_pk/home/.corti-bridge/profile.env"

  # npm with prefix ~/.local puts its own bin symlink where a clone wrapper would be.
  ln -s "$B" "$_pk/bin/corti-bridge"
  check "pkg: npm's own bin symlink is not a clone install (doctor)" \
    "$(_pk_env "$B" doctor 2>/dev/null | grep -c 'clone install is also present' || :)" "0"
  _pk_setup 000 >/dev/null || :
  check "pkg: npm's own bin symlink is not a clone install (setup)" \
    "$(grep -c 'clone install is also present' "$_pk/err" || :)" "0"
  rm -f "$_pk/bin/corti-bridge"

  # A profile.env that can't be written is a failure, not profile_written:true.
  mv "$_pk/home/.corti-bridge/profile.env" "$_pk/profile.good"
  mkdir "$_pk/home/.corti-bridge/profile.env"
  _pk_out="$(_pk_setup 000)" && _pk_rc=0 || _pk_rc=$?
  check "pkg: setup unwritable profile.env exits 1" "$_pk_rc" "1"
  check "pkg: setup unwritable profile.env reason" "$(printf '%s' "$_pk_out" | _pk_field reason):$(printf '%s' "$_pk_out" | _pk_field profile_written)" '"profile_write_failed":false'
  rmdir "$_pk/home/.corti-bridge/profile.env"
  mv "$_pk/profile.good" "$_pk/home/.corti-bridge/profile.env"

  # A caller's timeout kill (SIGTERM) mid-fetch must never read as success: one object, ok:false.
  rm -rf "$_pk/home/.corti-bridge"
  # A plain command, not _pk_env: a backgrounded function runs in a subshell, and $! would be that.
  env -u CORTI_PROXY_DIR -u CC_PROXY_DIR HOME="$_pk/home" CORTI_PROXY_CONFIG_DIR="$_pk/home/.corti-bridge" \
    CORTI_PROXY_BIN_DIR="$_pk/bin" CORTI_PORT=45933 CORTI_NO_UPDATE_CHECK=1 NO_COLOR=1 \
    CORTI_BEARER=x CORTI_BASE_URL=https://ai.eu.corti.app/v1 PATH="$_pk/stubs:$PATH" \
    STUB_CURL=slow STUB_MARK="$_pk/fetching" "$B" setup --json </dev/null >"$_pk/sig.out" 2>/dev/null &
  _pk_sig_pid=$!
  _pk_wait=0
  while [ ! -f "$_pk/fetching" ] && [ "$_pk_wait" -lt 50 ]; do sleep 0.2; _pk_wait=$((_pk_wait + 1)); done
  kill -TERM "$_pk_sig_pid" 2>/dev/null || :
  wait "$_pk_sig_pid" && _pk_rc=0 || _pk_rc=$?
  check "pkg: setup killed by SIGTERM exits 143" "$_pk_rc" "143"
  check "pkg: setup killed prints one object" "$(grep -c . "$_pk/sig.out")" "1"
  check "pkg: setup killed is not ok" "$(_pk_field ok <"$_pk/sig.out")" "false"
  check "pkg: setup killed reason" "$(_pk_field reason <"$_pk/sig.out")" '"interrupted"'

  _pk_env "$B" --stop >/dev/null 2>&1 && _pk_rc=0 || _pk_rc=$?
  check "pkg: --stop with no gateway exits 0" "$_pk_rc" "0"

  # --- migrate: a clone wrapper ahead of the npm bin, PATH blocks in two shells ---
  # env -i: no ZDOTDIR, CORTI_PROXY_DIR or real PATH entry may reach the run.
  _mg="$SCRATCH/mg"
  _mg_h="$_mg/home"
  _mg_c="$_mg_h/.local/bin/corti-bridge"
  _mg_fish="$_mg_h/.config/fish/conf.d/corti-bridge.fish"
  mkdir -p "$_mg_h/.local/bin" "$_mg/dotfiles" "$_mg/other/bin"
  _mg_block() { (HOME="$_mg_h"; . "$REPO/lib/ui.sh"; . "$REPO/lib/pathrc.sh"; pathrc_block "$1" "$_mg_h/.local/bin"); }
  _mg_reset() {
    sed "s#/path/to/corti-bridge#$_pk/src#" "$REPO/bin/corti-bridge" >"$_mg_c"
    chmod +x "$_mg_c"
    printf 'export FOO=1\n\n%s\n' "$(_mg_block zsh)" >"$_mg/dotfiles/zshrc"
    chmod 600 "$_mg/dotfiles/zshrc"
    ln -sf "$_mg/dotfiles/zshrc" "$_mg_h/.zshrc"
    # An edited block: the user's own line inside it must survive.
    _mg_block bash | sed 's/^esac$/  export BAR=1\nesac/' >"$_mg_h/.bash_profile"
    # fish's file is deleted whole, so it must hold nothing but the block.
    mkdir -p "$_mg_h/.config/fish/conf.d"
    printf '\n%s\n' "$(_mg_block fish)" >"$_mg_fish"
  }
  # $1 is PATH ("-" = the clone wrapper ahead of the npm bin); a VAR=x prefix on a function
  # call would outlive the call in dash.
  _mg_run() {
    _mg_p="$1"
    shift
    [ "$_mg_p" != - ] || _mg_p="$_mg_h/.local/bin:$_pk/prefix/bin:/usr/bin:/bin"
    env -i HOME="$_mg_h" SHELL=/bin/bash PATH="$_mg_p" CORTI_PORT=45933 NO_COLOR=1 "$@" migrate >"$_mg/out" 2>&1
  }
  _mg_reset
  _mg_bash_before="$(cksum <"$_mg_h/.bash_profile")"

  _mg_run "$_mg_h/.local/bin:/usr/bin:/bin" "$_mg_c" && _pk_rc=0 || _pk_rc=$?
  check "migrate: no npm install on PATH refuses" "$_pk_rc:$([ -f "$_mg_c" ] && echo kept):$(grep -c 'no other corti-bridge on PATH' "$_mg/out")" "1:kept:1"
  _mg_run - env CORTI_PROXY_DIR="$_pk/src" "$_mg_c" && _pk_rc=0 || _pk_rc=$?
  check "migrate: CORTI_PROXY_DIR set refuses" "$_pk_rc:$([ -f "$_mg_c" ] && echo kept):$(grep -c 'CORTI_PROXY_DIR is set' "$_mg/out")" "1:kept:1"
  ln -s "$_pk/src/bin/corti-bridge" "$_mg/other/bin/corti-bridge"
  _mg_run "$_mg_h/.local/bin:$_mg/other/bin:$_pk/prefix/bin:/usr/bin:/bin" "$_mg_c" && _pk_rc=0 || _pk_rc=$?
  check "migrate: a source tree next on PATH refuses" "$_pk_rc:$([ -f "$_mg_c" ] && echo kept):$(grep -c 'not an npm install' "$_mg/out")" "1:kept:1"
  ln -sf "$_pk/src/bin/corti-bridge" "$_mg_c"
  _mg_run - "$B" && _pk_rc=0 || _pk_rc=$?
  check "migrate: a symlink into a clone refuses" "$_pk_rc:$([ -L "$_mg_c" ] && echo kept):$(grep -c 'symlink into the source tree' "$_mg/out")" "1:kept:1"
  rm -f "$_mg_c"
  printf '#!/bin/sh\necho mine\n' >"$_mg/foreign" && chmod +x "$_mg/foreign" && cp "$_mg/foreign" "$_mg_c"
  _mg_run - "$B" && _pk_rc=0 || _pk_rc=$?
  check "migrate: a foreign file at the wrapper path refuses" "$_pk_rc:$(cmp -s "$_mg/foreign" "$_mg_c" && echo kept):$(grep -c 'not a corti-bridge clone wrapper' "$_mg/out")" "1:kept:1"

  # Another program in the bin dir keeps the PATH block.
  _mg_reset
  printf "" >"$_mg_h/.local/bin/other-tool"
  _mg_run - "$B" && _pk_rc=0 || _pk_rc=$?
  check "migrate: run by the npm install removes the wrapper" "$_pk_rc:$([ -e "$_mg_c" ] && echo kept || echo gone)" "0:gone"
  check "migrate: other programs keep the PATH block" "$(count_markers "$_mg/dotfiles/zshrc")" "1"
  rm -f "$_mg_h/.local/bin/other-tool"

  # The bin dir is otherwise empty: blocks go from every shell, $SHELL is bash.
  _mg_reset
  _mg_run - "$_mg_c" && _pk_rc=0 || _pk_rc=$?
  check "migrate: run by the clone wrapper itself exits 0" "$_pk_rc" "0"
  check "migrate: zsh block removed under SHELL=bash" "$(count_markers "$_mg/dotfiles/zshrc")" "0"
  check "migrate: symlinked rc stays a symlink" "$([ -L "$_mg_h/.zshrc" ] && echo link)" "link"
  check "migrate: rc keeps the user's lines and mode" \
    "$(grep -c 'export FOO=1' "$_mg/dotfiles/zshrc"):$(ls -l "$_mg/dotfiles/zshrc" | cut -c1-10)" "1:-rw-------"
  check "migrate: an edited block is left alone" "$(cksum <"$_mg_h/.bash_profile")" "$_mg_bash_before"
  check "migrate: the fish file is removed" "$([ -e "$_mg_fish" ] && echo kept || echo gone)" "gone"
  check "migrate: says the clone path" "$(grep -c "$_pk/src" "$_mg/out")" "1"
  _mg_run - "$B" && _pk_rc=0 || _pk_rc=$?
  check "migrate: a rerun has nothing to do" "$_pk_rc:$(grep -c 'nothing to migrate' "$_mg/out")" "0:1"

  # A fish file with a line of the user's own is left alone.
  _mg_reset
  printf 'set -x BAZ 1\n' >>"$_mg_fish"
  _mg_fish_before="$(cksum <"$_mg_fish")"
  _mg_run - "$B" && _pk_rc=0 || _pk_rc=$?
  check "migrate: a fish file holding more than the block is left alone" "$_pk_rc:$(cksum <"$_mg_fish" 2>/dev/null)" "0:$_mg_fish_before"

  # The pre-rename fish file is checked the same way before it is deleted.
  _mg_reset
  printf 'set -x BAZ 1\n' >"$_mg_h/.config/fish/conf.d/corti-claude.fish"
  _mg_run - "$B" && _pk_rc=0 || _pk_rc=$?
  check "migrate: a foreign legacy fish file is left alone" "$_pk_rc:$(cat "$_mg_h/.config/fish/conf.d/corti-claude.fish" 2>/dev/null)" "0:set -x BAZ 1"

  # A clone wrapper in a bin dir only setup.sh was told about is not "nothing to migrate".
  sed "s#/path/to/corti-bridge#$_pk/src#" "$REPO/bin/corti-bridge" >"$_mg/other/bin/corti-bridge.new"
  rm -f "$_mg/other/bin/corti-bridge"
  mv "$_mg/other/bin/corti-bridge.new" "$_mg/other/bin/corti-bridge" && chmod +x "$_mg/other/bin/corti-bridge"
  _mg_run "$_mg/other/bin:$_pk/prefix/bin:/usr/bin:/bin" "$B" && _pk_rc=0 || _pk_rc=$?
  check "migrate: a clone wrapper elsewhere on PATH refuses" "$_pk_rc:$(grep -c 'outside' "$_mg/out")" "1:1"
fi

# --- npm update check: which registry versions count as newer ---
_un_newer() {
  ( pkg_field() { :; }
    . "$REPO/lib/update-npm.sh"
    update_npm_newer "$1" "$2" ) && echo yes || echo no
}
check "npm-newer: patch" "$(_un_newer 1.2.4 1.2.3)" "yes"
check "npm-newer: numeric, not lexical" "$(_un_newer 1.10.0 1.9.0)" "yes"
check "npm-newer: shorter version" "$(_un_newer 1.2 1.1.9)" "yes"
check "npm-newer: equal" "$(_un_newer 1.2.3 1.2.3)" "no"
check "npm-newer: older" "$(_un_newer 1.2.3 1.3.0)" "no"
check "npm-newer: the dev placeholder is never nagged" "$(_un_newer 2.0.0 0.0.0-development)" "no"
check "npm-newer: a prerelease never prompts" "$(_un_newer 1.3.0-rc.1 1.2.0)" "no"
check "npm-newer: empty cache" "$(_un_newer '' 1.2.0)" "no"

# --- release.config.mjs: the Slack notice (ported from corti-cli's release-config tests) ---
# Prints one "ok"/"FAIL" line per case; node reads the program on stdin.
_rc_out="$(REPO="$REPO" node --input-type=module - <<'RCJS' 2>&1
const url = new URL(`file://${process.env.REPO}/release.config.mjs`);
const R = "https://github.com/corticph/corti-bridge";
const link = (n) => `(<${R}/pull/${n}|#${n}>)`;
const results = [];
const eq = (name, got, want) => results.push(`${JSON.stringify(got) === JSON.stringify(want) ? "ok  " : "FAIL"} release: ${name}${JSON.stringify(got) === JSON.stringify(want) ? "" : ` (got ${JSON.stringify(got)})`}`);
delete process.env.SLACK_WEBHOOK;
delete process.env.SLACK_WEBHOOK_SECONDARY;
const off = await import(`${url}?off`);
eq("no webhook leaves the Slack plugin out", off.default.plugins.some((p) => Array.isArray(p) && p[0] === "semantic-release-slack-bot"), false);
process.env.SLACK_WEBHOOK = "https://hooks.example.invalid/x";
const on = await import(`${url}?on`);
const slack = on.default.plugins.find((p) => Array.isArray(p) && p[0] === "semantic-release-slack-bot");
eq("a webhook adds exactly one Slack plugin", on.default.plugins.filter((p) => Array.isArray(p) && p[0] === "semantic-release-slack-bot").length, 1);
eq("the plugin reads SLACK_WEBHOOK and names the package", [slack?.[1].slackWebhookEnVar, slack?.[1].packageName], ["SLACK_WEBHOOK", "@corti/bridge"]);
process.env.SLACK_WEBHOOK_SECONDARY = "https://hooks.example.invalid/y";
const both = await import(`${url}?both`);
eq("a second webhook adds a second Slack plugin", both.default.plugins.filter((p) => Array.isArray(p) && p[0] === "semantic-release-slack-bot").map((p) => p[1].slackWebhookEnVar), ["SLACK_WEBHOOK", "SLACK_WEBHOOK_SECONDARY"]);
eq("lines: breaking, feat, fix, revert, with PR links", on.releaseLines([
  { subject: "revert: undo the flag rename (#5)" },
  { subject: "fix(wrapper): first fix (#4)" },
  { subject: "feat: first feat (#3)" },
  { subject: "feat(setup)!: drop the old flag (#1)" },
  { subject: "chore(deps): bump things (#9)" },
]), [
  `• breaking · feat(setup) — drop the old flag ${link(1)}`,
  `• feat: first feat ${link(3)}`,
  `• fix(wrapper): first fix ${link(4)}`,
  `• revert: undo the flag rename ${link(5)}`,
]);
const msg = on.slackSuccessMessage({}, { nextRelease: { version: "1.2.3", type: "patch" }, commits: [{ subject: "fix: a thing (#7)" }] });
eq("alpha is a prerelease branch beside main", on.default.branches, ["main", { name: "alpha", prerelease: true }]);
eq("alphas are not announced in Slack", slack?.[1].branchesConfig, [{ pattern: "alpha", notifyOnSuccess: false }]);
eq("headline names the bridge package", msg.blocks[0].text.text, `Released <${R}/releases/tag/v1.2.3|*v1.2.3*> of \`@corti/bridge\`\n• fix: a thing ${link(7)}`);
console.log(results.join("\n"));
RCJS
)" || :
printf '%s\n' "$_rc_out"
FAILED=$((FAILED + $(printf '%s\n' "$_rc_out" | grep -c '^FAIL' || :)))
[ -n "$(printf '%s\n' "$_rc_out" | grep '^ok')" ] || fail "release: the config tests did not run"

# --- Clone mode without setup.sh: the wrapper finds its own tree ---
check "clone: bin/corti-bridge --version" "$(env -u CORTI_PROXY_DIR -u CC_PROXY_DIR HOME="$SCRATCH" sh "$REPO/bin/corti-bridge" --version 2>/dev/null)" \
  "$(sed -n 's/^  "version": "\(.*\)",$/\1/p' "$REPO/package.json")"
_cl_tmp="$(mktemp -d)"
sed 's/"version": "[^"]*"/"version": "9.9.9"/' "$REPO/package.json" >"$_cl_tmp/package.json"
touch "$_cl_tmp/gateway.mjs"
check "clone: CORTI_PROXY_DIR beats self-resolution" "$(HOME="$SCRATCH" CORTI_PROXY_DIR="$_cl_tmp" sh "$REPO/bin/corti-bridge" --version 2>/dev/null)" "9.9.9"
rm -rf "$_cl_tmp"

# --- Install mode: only a tree without setup.sh is the npm package ---
# A worktree (.git is a file) and a source tarball (no .git) must not get npm advice from update.
_im="$(mktemp -d)"
tar -cf - --exclude=.git --exclude=.context --exclude=test -C "$REPO" . | tar -xf - -C "$_im"
_im_mode() {
  env -u CORTI_BEARER -u CORTI_BASE_URL HOME="$_im/home" CORTI_PROXY_CONFIG_DIR="$_im/home/.cb" \
    CORTI_PROXY_DIR="$_im" sh "$_im/bin/corti-bridge" setup --json </dev/null 2>/dev/null |
    sed -n 's/.*"install_mode":"\([a-z]*\)".*/\1/p'
}
_im_update_rc() {
  env HOME="$_im/home" CORTI_PROXY_DIR="$_im" CORTI_NO_UPDATE_CHECK=1 sh "$_im/bin/corti-bridge" update >/dev/null 2>&1 && echo 0 || echo $?
}
check "mode: source tarball is unknown" "$(_im_mode)" "unknown"
check "mode: source tarball update refuses" "$(_im_update_rc)" "1"
printf 'gitdir: /nonexistent/worktrees/x\n' >"$_im/.git"
check "mode: worktree is unknown" "$(_im_mode)" "unknown"
check "mode: worktree update refuses" "$(_im_update_rc)" "1"
rm -f "$_im/.git" "$_im/setup.sh"
check "mode: tree without setup.sh is the package" "$(_im_mode)" "package"
check "mode: package update prints npm advice" "$(_im_update_rc)" "0"
for _im_lib in doctor models; do
  check "broken: doctor exits 2 without lib/$_im_lib.sh" \
    "$(mv "$_im/lib/$_im_lib.sh" "$_im/off.sh"; env HOME="$_im/home" CORTI_PROXY_DIR="$_im" sh "$_im/bin/corti-bridge" doctor >/dev/null 2>&1 && echo 0 || echo $?; mv "$_im/off.sh" "$_im/lib/$_im_lib.sh")" "2"
done
# A broken install still answers --json with one object; profile.sh is any lib but the emitter's own.
rm -f "$_im/lib/profile.sh"
_im_out="$(env HOME="$_im/home" CORTI_PROXY_DIR="$_im" sh "$_im/bin/corti-bridge" setup --json </dev/null 2>/dev/null)" && _im_rc=0 || _im_rc=$?
check "broken: setup exits 1" "$_im_rc" "1"
check "broken: setup prints one install_broken object" \
  "$(printf '%s\n' "$_im_out" | node -e 'const o=JSON.parse(require("fs").readFileSync(0,"utf8"));process.stdout.write(o.ok+":"+o.reason+":"+o.install_mode)')" \
  "false:install_broken:package"
rm -rf "$_im"

printf '\n'
if [ "$FAILED" -eq 0 ]; then
  printf 'all checks passed\n'
  exit 0
fi
printf '%d check(s) failed\n' "$FAILED"
exit 1

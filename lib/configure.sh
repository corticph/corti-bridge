# shellcheck shell=sh
# The configure half of setup, shared by ./setup.sh (install + configure) and `corti-bridge setup`
# (configure only: an npm install has no wrapper to copy and no PATH to edit). Functions only.
# Reads CC_REPO_DIR, CC_STATE_DIR, CC_ASSUME_YES, CC_ASK_PROFILE, CC_DETECT_MODELS, CC_EXPERIMENTAL.

# Deps + creds without the stop policy, which differs per caller. Missing node or curl still exits
# through ui_fatal (with CC_REASON set). Sets CC_CLAUDE_FOUND and CC_CREDS_OK; 1 = creds not usable.
configure_preflight() {
  CC_CLAUDE_FOUND=0
  ui_step "Checking dependencies"
  if preflight_deps; then CC_CLAUDE_FOUND=1; fi

  ui_step "Checking Corti credentials"
  if preflight_credentials; then
    CC_CREDS_OK=1
    return 0
  fi
  CC_CREDS_OK=0
  return 1
}

# Falls back to the fresh profile rather than re-prompting.
profile_custom_dir() {
  _cc_in="$(ui_ask 'Path to the config directory:' '' '')"
  _cc_out="$(profile_resolve_dir "$_cc_in")"

  if [ -n "$_cc_out" ]; then
    printf '%s' "$_cc_out"
    return 0
  fi

  if [ -z "$_cc_in" ]; then
    ui_warn "no path given - using $(ui_tilde "$CC_STATE_DIR")"
  else
    ui_warn "$_cc_in is not an absolute path - using $(ui_tilde "$CC_STATE_DIR")"
  fi
  printf '%s' "$CC_STATE_DIR"
}

configure_profile() {
  _cc_pf="$CC_STATE_DIR/profile.env"
  CC_PROFILE_WROTE=0

  if [ -f "$_cc_pf" ] && [ "$CC_ASK_PROFILE" != 1 ]; then
    _cc_cur="$(models_env_get "$_cc_pf" CLAUDE_CONFIG_DIR || true)"
    ui_detail "using $(ui_tilde "${_cc_cur:-$CC_STATE_DIR}") (${CC_PROFILE_HINT:-run ./setup.sh --fresh} to change)"
    return 0
  fi

  ui_detail "Claude Code keeps its settings (history, allowed commands, MCP servers) in a"
  ui_detail "config directory. Pick which one your Corti sessions should use:"
  ui_blank
  ui_detail "  1) Your normal profile at $(ui_tilde "$HOME/.claude")  (recommended)"
  ui_detail "     Reuses the settings you already have. Your regular \`claude\` command is"
  ui_detail "     unaffected — it still talks to Anthropic directly."
  ui_blank
  ui_detail "  2) A fresh profile at $(ui_tilde "$CC_STATE_DIR")"
  ui_detail "     Starts empty. Use this if you want Corti sessions walled off from your"
  ui_detail "     usual settings."
  ui_blank
  ui_detail "  3) A path you choose"
  ui_detail "     Any other Claude Code config directory."
  ui_blank

  # Re-ask once on a miskey rather than silently falling through to option 1; a second
  # empty/EOF honours ui_ask's $3 and defaults to 1.
  _cc_choice=1
  _cc_asked=0
  while [ "$_cc_asked" -lt 2 ]; do
    _cc_reply="$(ui_ask 'Choice [1]:' 1 1)"
    case "$_cc_reply" in
      1|2|3) _cc_choice=$_cc_reply; break ;;
      '') _cc_choice=1; break ;;
      *)
        _cc_asked=$((_cc_asked + 1))
        if [ "$_cc_asked" -lt 2 ]; then
          ui_warn "1, 2, or 3 — try again"
        fi
        ;;
    esac
  done
  unset _cc_asked _cc_reply

  case "$_cc_choice" in
    2) _cc_dir="$CC_STATE_DIR" ;;
    3) _cc_dir="$(profile_custom_dir)" ;;
    *) _cc_dir="$HOME/.claude" ;;
  esac
  unset _cc_choice

  # A typo is otherwise invisible until Claude Code starts up against an empty profile.
  [ -d "$_cc_dir" ] || ui_detail "$(ui_tilde "$_cc_dir") does not exist yet - Claude Code will create it"

  # Callers may have set -e suspended (setup verb), so a failed write must return its own failure.
  _cc_pf_ok=0
  if mkdir -p "$CC_STATE_DIR"; then
    if [ -n "${CC_PROFILE_HINT:-}" ]; then
      printf '# Written by %s. To change: %s.\nCLAUDE_CONFIG_DIR="%s"\n' \
        "$CC_SETUP_CMD" "$CC_PROFILE_HINT" "$_cc_dir" >"$_cc_pf" && _cc_pf_ok=1
    else
      printf '# Written by setup.sh. Run ./setup.sh --fresh to change.\nCLAUDE_CONFIG_DIR="%s"\n' \
        "$_cc_dir" >"$_cc_pf" && _cc_pf_ok=1
    fi
  fi
  if [ "$_cc_pf_ok" != 1 ]; then
    ui_warn "couldn't write $(ui_tilde "$_cc_pf")"
    return 1
  fi
  CC_PROFILE_WROTE=1
  ui_detail "using $(ui_tilde "$_cc_dir")"
  ui_wrote "$(ui_tilde "$_cc_pf")"
}

# Sets CC_MODELS_LINE / CC_CONTEXT for the summary; models_configure sets the CC_MODELS_* outcome.
configure_models() {
  CC_MODELS_LINE=''
  CC_CONTEXT=''
  models_configure "$CC_STATE_DIR" "$CC_DETECT_MODELS" "$CC_EXPERIMENTAL" || return 1
  _cf_env="$CC_STATE_DIR/models.env"
  CC_MODELS_LINE="$(models_env_get "$_cf_env" ANTHROPIC_DEFAULT_OPUS_MODEL 2>/dev/null || true)"
  CC_MODELS_LINE="$CC_MODELS_LINE, $(models_env_get "$_cf_env" ANTHROPIC_DEFAULT_SONNET_MODEL 2>/dev/null || true), $(models_env_get "$_cf_env" ANTHROPIC_DEFAULT_HAIKU_MODEL 2>/dev/null || true)"
  CC_CONTEXT="$(models_env_get "$_cf_env" CLAUDE_CODE_MAX_CONTEXT_TOKENS 2>/dev/null || true)"
  return 0
}

# True when models.env loads the way a launch loads it (sourced under set -eu) and sets every tier
# doctor requires. A rerun keeps the file as it is, so a truncated one would otherwise pass forever.
configure_models_usable() {
  env -u ANTHROPIC_DEFAULT_OPUS_MODEL -u ANTHROPIC_DEFAULT_SONNET_MODEL -u ANTHROPIC_DEFAULT_HAIKU_MODEL \
    -u CLAUDE_CODE_MAX_CONTEXT_TOKENS sh -c '
      set -eu
      . "$1"
      [ -n "${ANTHROPIC_DEFAULT_OPUS_MODEL:-}" ] && [ -n "${ANTHROPIC_DEFAULT_SONNET_MODEL:-}" ] &&
        [ -n "${ANTHROPIC_DEFAULT_HAIKU_MODEL:-}" ] && [ -n "${CLAUDE_CODE_MAX_CONTEXT_TOKENS:-}" ]
    ' sh "$1" </dev/null >/dev/null 2>&1
}

# Reads a caller-filtered /models body into CC_CATALOG; 1 when the ranker can't use it.
configure_catalog_load() {
  ui_step "Reading the model catalog"
  if ! CC_CATALOG="$(cat -- "$1" 2>/dev/null)" ||
    ! node "$CC_REPO_DIR/lib/models.mjs" "$CC_CATALOG" >/dev/null 2>&1; then
    CC_CATALOG=''
    ui_error "can't read $1, or it is not a /models response with a usable chat model"
    ui_explain "Pass the body of GET /models, keeping the entries to rank." "" "Nothing was configured."
    return 1
  fi
  ui_detail "ranking only the models in $1"
}

# JSON string body: control characters dropped, backslash and quote escaped.
configure_json_str() {
  printf '%s' "$1" | LC_ALL=C tr -d '\000-\037' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

configure_json_val() {
  if [ -z "$1" ]; then printf 'null'; else printf '"%s"' "$(configure_json_str "$1")"; fi
}

configure_json_bool() {
  if [ "$1" = 1 ]; then printf 'true'; else printf 'false'; fi
}

# The one object `setup --json` prints, from the EXIT trap so a ui_fatal exit still reports.
# A fixed field list: nothing from the environment is echoed, the bearer least of all.
configure_json_emit() {
  [ "${_CF_EMITTED:-0}" = 1 ] && return 0
  _CF_EMITTED=1
  # ok only when the run reached its end: a shell exiting any other way never reports success.
  _cf_reason="${CC_REASON:-}"
  if [ -z "$_cf_reason" ] && [ "${_CF_DONE:-0}" != 1 ]; then _cf_reason=internal; fi
  _cf_ok=0
  [ -n "$_cf_reason" ] || _cf_ok=1
  _cf_missing=''
  for _cf_m in ${CC_CREDS_MISSING:-}; do
    _cf_missing="${_cf_missing:+$_cf_missing,}\"$_cf_m\""
  done
  _cf_http=null
  case "$_cf_reason:${CC_MODELS_HTTP:-}" in
    credentials_rejected:[0-9]* | models_http_error:[0-9]*) _cf_http="$CC_MODELS_HTTP" ;;
  esac
  _cf_present=0
  [ -f "$CC_STATE_DIR/models.env" ] && _cf_present=1
  _cf_profile="${CC_PROFILE_DIR:-}"
  if [ -z "$_cf_profile" ] && [ -f "$CC_STATE_DIR/profile.env" ]; then
    _cf_profile="$(models_env_get "$CC_STATE_DIR/profile.env" CLAUDE_CONFIG_DIR 2>/dev/null || true)"
  fi
  printf '{"ok":%s,"reason":%s,"version":%s,"install_mode":%s,"claude_found":%s,"creds":%s,"missing":[%s],"http_status":%s,"models_written":%s,"models_present":%s,"models_file":%s,"profile_written":%s,"profile_dir":%s,"profile_file":%s,"state_dir":%s}\n' \
    "$(configure_json_bool "$_cf_ok")" \
    "$(configure_json_val "$_cf_reason")" \
    "$(configure_json_val "${CC_VERSION:-}")" \
    "$(configure_json_val "${INSTALL_MODE:-}")" \
    "$(configure_json_bool "${CC_CLAUDE_FOUND:-0}")" \
    "$(configure_json_bool "${CC_CREDS_OK:-0}")" \
    "$_cf_missing" \
    "$_cf_http" \
    "$(configure_json_bool "${CC_MODELS_WROTE:-0}")" \
    "$(configure_json_bool "$_cf_present")" \
    "$(configure_json_val "$CC_STATE_DIR/models.env")" \
    "$(configure_json_bool "${CC_PROFILE_WROTE:-0}")" \
    "$(configure_json_val "$_cf_profile")" \
    "$(configure_json_val "$CC_STATE_DIR/profile.env")" \
    "$(configure_json_val "$CC_STATE_DIR")" >&3
}

# $1 = 128 + signal number, the status a default kill would have exited with.
configure_json_signal() {
  CC_REASON=interrupted
  # A kill between mktemp and mv would otherwise leave models.env.XXXXXX in the state dir.
  [ -z "${_md_tmp:-}" ] || rm -f "$_md_tmp"
  [ -z "${_MD_STATUS_FILE:-}" ] || rm -f "$_MD_STATUS_FILE"
  exit "$1"
}

configure_usage() {
  cat <<USAGE
corti-bridge setup — check dependencies and credentials, choose the Claude Code profile,
and detect which Corti models back Claude Code's tiers.

Usage: corti-bridge setup [--yes] [--json] [--fresh] [--experimental] [--catalog <file>]

  --yes           Never prompt: the recommended profile (~/.claude), detect models
  --json          Print one JSON result object on stdout (implies --yes); progress
                  stays on stderr
  --fresh         Re-detect models from Corti and re-ask the profile choice, starting
                  from scratch: no pinned tier is kept
  --experimental  Include beta models when detecting (first run, or with --fresh)
  --catalog FILE  Rank only the models in FILE (a GET /models response body) instead of
                  fetching /models; keeps an existing profile, and re-ranks every tier
                  but one pinned to a model in FILE (with --fresh, every tier)

Never edits PATH or shell startup files. Re-running without --fresh keeps the existing
profile and model mapping; pick models per tier with: corti-bridge models
Exit codes: 0 = ready, 1 = not ready (the JSON "reason" says why).
USAGE
}

# Entry point for `corti-bridge setup`. Returns 0 ready, 1 not ready; never prompts under --yes.
configure_run_verb() {
  _cf_json=0
  CC_ASSUME_YES=0
  CC_EXPERIMENTAL=0
  CC_ASK_PROFILE=0
  CC_DETECT_MODELS=0
  CC_REASON=''
  CC_CLAUDE_FOUND=0
  CC_CREDS_OK=0
  CC_CREDS_MISSING=''
  CC_MODELS_WROTE=0
  CC_PROFILE_WROTE=0
  CC_PROFILE_DIR=''
  CC_CATALOG=''
  CC_KEEP_PINS=0
  _cf_catalog_file=''
  _cf_fresh=0
  for _cf_arg in "$@"; do
    case "$_cf_arg" in
      --json) _cf_json=1; CC_ASSUME_YES=1 ;;
    esac
  done
  if [ "$_cf_json" = 1 ]; then
    # Anything a lib or child writes to stdout lands on stderr; the result alone goes to fd 3.
    # Children inherit fd 3, so a long-lived child would hold the caller's stdout open; none is.
    exec 3>&1 1>&2
    _CF_EMITTED=0
    _CF_DONE=0
    trap configure_json_emit EXIT
    # A caller's timeout kill must read as a failure. sh runs these only once the foreground child
    # (a curl, at most 20s) returns; killing the process group ends that child at once.
    trap 'configure_json_signal 129' HUP
    trap 'configure_json_signal 130' INT
    trap 'configure_json_signal 143' TERM
  fi
  while [ $# -gt 0 ]; do
    _cf_arg="$1"
    shift
    case "$_cf_arg" in
      --yes) CC_ASSUME_YES=1 ;;
      --json) ;;
      --experimental) CC_EXPERIMENTAL=1 ;;
      --fresh)
        CC_DETECT_MODELS=1
        CC_ASK_PROFILE=1
        _cf_fresh=1
        ;;
      # Re-ranks models only: the caller chose models, not a profile, so profile.env is kept.
      --catalog=?*) _cf_catalog_file="${_cf_arg#--catalog=}"; CC_DETECT_MODELS=1 ;;
      --catalog)
        if [ $# -gt 0 ] && [ -n "$1" ] && case "$1" in --*) false ;; esac; then
          _cf_catalog_file="$1"
          shift
          CC_DETECT_MODELS=1
        else
          printf 'corti-bridge setup: --catalog needs a file\n\n' >&2
          configure_usage >&2
          CC_REASON=usage
          return 1
        fi
        ;;
      -h | --help)
        configure_usage
        # Help configures nothing, so there is no result object to report.
        _CF_EMITTED=1
        return 0
        ;;
      *)
        printf 'corti-bridge setup: unknown option: %s\n\n' "$_cf_arg" >&2
        configure_usage >&2
        CC_REASON=usage
        return 1
        ;;
    esac
  done
  export CC_ASSUME_YES
  # A catalog re-rank keeps the pins it still holds; --fresh drops every pin, as it always has.
  [ -z "$_cf_catalog_file" ] || [ "$_cf_fresh" = 1 ] || CC_KEEP_PINS=1

  ui_step "corti-bridge setup${CC_VERSION:+ ($CC_VERSION)}"

  # Root writing into another user's home (sudo keeps HOME) leaves state that user can't rewrite.
  # Root in its own home, as in a container, is fine.
  _cf_home_uid="$(ls -ldn "$HOME" 2>/dev/null | awk '{print $3}')"
  if [ "$(id -u 2>/dev/null || echo 1)" = 0 ] && [ -n "$_cf_home_uid" ] && [ "$_cf_home_uid" != 0 ] &&
    [ "${CORTI_ALLOW_ROOT:-}" != 1 ]; then
    ui_error "refusing to run setup as root in another user's home ($(ui_tilde "$HOME"))"
    ui_explain "Run it as that user, without sudo (set CORTI_ALLOW_ROOT=1 to override)."
    CC_REASON=root_refused
    return 1
  fi

  if ! configure_preflight; then
    ui_blank
    ui_explain \
      "corti-bridge reads CORTI_BEARER and CORTI_BASE_URL from the environment. The Corti" \
      "CLI sets them up:" \
      "" \
      "  npx @corti/cli models init" \
      "" \
      "then open a new terminal and re-run: corti-bridge setup" \
      "" \
      "Nothing was configured."
    CC_REASON="${CC_CREDS_REASON:-creds_missing}"
    return 1
  fi

  # Checked before anything is written, so a bad catalog leaves every file as it was.
  if [ -n "$_cf_catalog_file" ] && ! configure_catalog_load "$_cf_catalog_file"; then
    CC_REASON=catalog_invalid
    return 1
  fi

  if ! mkdir -p "$CC_STATE_DIR" 2>/dev/null || [ ! -w "$CC_STATE_DIR" ]; then
    ui_error "can't write to $(ui_tilde "$CC_STATE_DIR")"
    CC_REASON=state_dir_unwritable
    return 1
  fi

  # Two installs share one gateway port and state dir; PATH order decides which one runs.
  _cf_clone="${CORTI_PROXY_BIN_DIR:-${CC_PROXY_BIN_DIR:-$HOME/.local/bin}}/corti-bridge"
  # A clone wrapper is a copied file; a symlink there is npm's own bin (npm prefix ~/.local).
  if [ "${INSTALL_MODE:-}" = package ] && [ -f "$_cf_clone" ] && [ ! -L "$_cf_clone" ]; then
    ui_warn "a clone install is also present at $(ui_tilde "$_cf_clone")"
    ui_detail "  whichever comes first on PATH runs; remove one (the clone: ./setup.sh --uninstall)"
  fi

  ui_step "Claude Code profile"
  if ! configure_profile; then
    CC_REASON=profile_write_failed
    return 1
  fi
  CC_PROFILE_DIR="$(models_env_get "$CC_STATE_DIR/profile.env" CLAUDE_CONFIG_DIR 2>/dev/null || true)"
  # A kept profile.env is sourced by every launch too, so it gets the models.env treatment.
  if ! env -u CLAUDE_CONFIG_DIR sh -c 'set -eu; . "$1"; [ -n "${CLAUDE_CONFIG_DIR:-}" ]' sh \
    "$CC_STATE_DIR/profile.env" </dev/null >/dev/null 2>&1; then
    ui_error "$(ui_tilde "$CC_STATE_DIR/profile.env") won't load - every launch would fail"
    ui_explain "Re-choose it with: corti-bridge setup --fresh"
    CC_REASON=profile_incomplete
    return 1
  fi

  ui_step "Configuring models"
  if ! configure_models; then
    CC_REASON="${CC_MODELS_FAIL:-models_unreachable}"
  elif ! configure_models_usable "$CC_STATE_DIR/models.env"; then
    ui_error "$(ui_tilde "$CC_STATE_DIR/models.env") won't load or is missing a tier - every launch would fail"
    ui_explain "Re-detect it with: corti-bridge setup --fresh"
    CC_REASON=models_incomplete
  fi

  # Configure still completes without claude, but nothing can launch until it is installed.
  if [ -z "$CC_REASON" ] && [ "$CC_CLAUDE_FOUND" != 1 ]; then
    CC_REASON=claude_missing
  fi

  ui_blank
  case "$CC_REASON" in
    '')
      printf 'Ready. Run: corti-bridge\n' >&2
      _CF_DONE=1
      return 0
      ;;
    claude_missing)
      printf 'Configured, but Claude Code is not on PATH - install it, then run: corti-bridge\n' >&2
      ;;
    *)
      printf 'Setup incomplete (%s). Fix the above, then re-run: corti-bridge setup\n' "$CC_REASON" >&2
      ;;
  esac
  return 1
}

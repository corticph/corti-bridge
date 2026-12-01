# shellcheck shell=sh
# Maps each Claude Code tier to the Corti model that backs it, recorded in models.env
# (sourced by bin/corti-bridge).
#
# Tiers are derived by decomposing model ids into size/speed/channel tokens rather than
# matching exact names, so a future generation slots in without a code change.

models_env_get() {
  [ -f "$1" ] || return 1
  sed -n "s/^$2=\"\\(.*\\)\"\$/\\1/p" "$1" | head -1
}

models_summary() {
  _md_ctx="$(models_env_get "$1" CLAUDE_CODE_MAX_CONTEXT_TOKENS || true)"
  _md_fable="$(models_env_get "$1" ANTHROPIC_DEFAULT_FABLE_MODEL || true)"
  [ -n "$_md_fable" ] && _md_summary_row fable "$_md_fable" "$1" "(beta-tier)"
  _md_summary_row opus "$(models_env_get "$1" ANTHROPIC_DEFAULT_OPUS_MODEL || true)" "$1" "(your heaviest model, $_md_ctx ctx)"
  _md_summary_row sonnet "$(models_env_get "$1" ANTHROPIC_DEFAULT_SONNET_MODEL || true)" "$1" ""
  _md_summary_row haiku "$(models_env_get "$1" ANTHROPIC_DEFAULT_HAIKU_MODEL || true)" "$1" "(your fastest)"
  ui_pair "context" "$_md_ctx"
}

# Tier row for models_summary, checks _PIN flag.
_md_summary_row() {
  _md_note="$4"
  _md_pinned="$(models_env_get "$3" "ANTHROPIC_DEFAULT_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')_MODEL_PIN" || true)"
  [ "$_md_pinned" = "1" ] && _md_note="${_md_note:+$_md_note, }(pinned)"
  [ -n "$_md_note" ] && _md_disp="$2 $_md_note" || _md_disp="$2"
  ui_pair "$1" "$_md_disp"
  unset _md_note _md_pinned _md_disp
}

# Echoes the catalog JSON on stdout. Diagnosis is by HTTP status, and the return code carries it
# out of the $( ) callers use: 2 unreachable, 3 credentials rejected (401/400), 4 any other status.
# $1 experimental (1 = append ?experimental=true so beta models compete for the fable tier).
models_fetch_catalog() {
  _md_exp="${1:-0}"
  _md_url="$CORTI_BASE_URL/models"
  [ "$_md_exp" = 1 ] && _md_url="$_md_url?experimental=true"
  _md_body="$(mktemp)"
  _md_code="$(curl -s -o "$_md_body" -w '%{http_code}' --max-time 15 \
    -H "Authorization: Bearer $CORTI_BEARER" "$_md_url" 2>/dev/null)" ||
    _md_code=000
  # The status is otherwise lost in the caller's $( ); a scripted caller wants it reported.
  [ -z "${_MD_STATUS_FILE:-}" ] || printf '%s' "$_md_code" >"$_MD_STATUS_FILE" 2>/dev/null || :

  case "$_md_code" in
    200)
      cat "$_md_body"
      rm -f "$_md_body"
      return 0
      ;;
    000)
      ui_warn "couldn't reach $CORTI_BASE_URL"
      ui_detail "  check your network, or your VPN if Corti needs one"
      ;;
    401)
      ui_warn "Corti rejected your credentials (401)"
      ui_detail "  the token may have been revoked or regenerated - run: npx @corti/cli models init"
      ui_detail "  already re-ran init? this shell may still hold the old key - open a new terminal and retry"
      ;;
    400)
      ui_warn "Corti returned 400"
      ui_detail "  a malformed CORTI_BEARER is the usual cause - run: npx @corti/cli models init"
      ;;
    *)
      ui_warn "Corti returned HTTP $_md_code"
      ;;
  esac

  rm -f "$_md_body"
  case "$_md_code" in
    000) return 2 ;;
    401 | 400) return 3 ;;
  esac
  return 4
}

# Echoes a model's vLLM system_fingerprint, or nothing if the probe fails. Two public names
# can route to one pod; the fingerprint identifies the pod, so a one-token completion settles
# an alias without a hardcoded map.
models_fingerprint() {
  curl -s --max-time 20 -H "Authorization: Bearer $CORTI_BEARER" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"$1\",\"max_tokens\":1,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}" \
    "$CORTI_BASE_URL/chat/completions" 2>/dev/null |
    sed -n 's/.*"system_fingerprint"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
}

# Drops the fable tier when it is opus by id or, unless $2 = id-only, by fingerprint. An empty
# fingerprint = no dedupe (unreachable/cold gateway leaves tiers as ranked).
# $1 models.env content; echoes it back, fable lines removed if they are a duplicate.
models_dedupe_fable() {
  _md_fb="$(printf '%s\n' "$1" | sed -n 's/^ANTHROPIC_DEFAULT_FABLE_MODEL="\(.*\)"$/\1/p')"
  if [ -z "$_md_fb" ]; then
    printf '%s\n' "$1"
    return 0
  fi
  _md_op="$(printf '%s\n' "$1" | sed -n 's/^ANTHROPIC_DEFAULT_OPUS_MODEL="\(.*\)"$/\1/p')"
  _md_fp_fb=''
  if [ "$_md_fb" = "$_md_op" ]; then
    ui_detail "fable $_md_fb is the opus model - leaving the fable tier unset"
    printf '%s\n' "$1" | grep -v '^ANTHROPIC_DEFAULT_FABLE_MODEL'
    return 0
  elif [ "${2:-}" != id-only ]; then
    _md_fp_fb="$(models_fingerprint "$_md_fb")"
    _md_fp_op="$(models_fingerprint "$_md_op")"
  fi

  if [ -n "$_md_fp_fb" ] && [ "$_md_fp_fb" = "$_md_fp_op" ]; then
    ui_detail "$_md_fb is $_md_op under another name - leaving the fable tier unset"
    printf '%s\n' "$1" | grep -v '^ANTHROPIC_DEFAULT_FABLE_MODEL'
  else
    printf '%s\n' "$1"
  fi
}

# Echoes the CORTI_EXPERIMENTAL line for models.env, or nothing. When set, the gateway's
# fetchImageModels queries /models?experimental=true (a pinned beta is only in that catalog).
# $1 = this run's --experimental intent; $2 = the existing models.env path, so an unpassed
# flag keeps the prior value.
models_experimental_line() {
  if [ "${1:-0}" = 1 ]; then
    printf 'CORTI_EXPERIMENTAL="1"\n'
    return 0
  fi
  [ -n "$2" ] && [ -f "$2" ] || return 0
  _md_exp_prev="$(models_env_get "$2" CORTI_EXPERIMENTAL || true)"
  if [ -n "$_md_exp_prev" ]; then
    printf 'CORTI_EXPERIMENTAL="%s"\n' "$_md_exp_prev"
    unset _md_exp_prev
  fi
}

# Echoes the CORTI_FORWARD_THINKING line for models.env: a stored value (e.g. "0") survives
# --fresh; new installs record the default. $1 = the existing models.env path.
models_forward_thinking_line() {
  _md_ft_prev=""
  if [ -n "$1" ] && [ -f "$1" ]; then
    _md_ft_prev="$(models_env_get "$1" CORTI_FORWARD_THINKING || true)"
  fi
  printf 'CORTI_FORWARD_THINKING="%s"\n' "${_md_ft_prev:-1}"
  unset _md_ft_prev
}

# Echoes the compact-skip line for models.env: with it set, only the gateway's prompt-too-long
# 400 triggers CLI auto-compact; a stored "0" restores CLI-judged compaction. $1 = models.env path.
models_unknown_window_line() {
  _md_uw_prev=""
  if [ -n "$1" ] && [ -f "$1" ]; then
    _md_uw_prev="$(models_env_get "$1" CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT || true)"
  fi
  printf 'CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT="%s"\n' "${_md_uw_prev:-1}"
  unset _md_uw_prev
}

# Echoes "tier=id,..." for each pinned tier in models.env $3 whose model the catalog $2 holds.
# A pin outside the catalog is dropped: the caller chose that catalog's models. $1 = models.mjs.
models_catalog_pins() {
  [ -f "$3" ] || return 0
  _mc_out=''
  for _mc_tier in fable opus sonnet haiku; do
    _mc_key="ANTHROPIC_DEFAULT_$(printf '%s' "$_mc_tier" | tr '[:lower:]' '[:upper:]')_MODEL"
    [ "$(models_env_get "$3" "${_mc_key}_PIN" || true)" = 1 ] || continue
    _mc_id="$(models_env_get "$3" "$_mc_key" || true)"
    # --emit rejects an id the ranker can't use from this catalog, which is the membership test;
    # a comma would smuggle a second pick past it.
    case "$_mc_id" in '') continue ;; esac
    if case "$_mc_id" in *,*) false ;; esac && node "$1" --emit "$2" "$_mc_tier=$_mc_id" >/dev/null 2>&1; then
      _mc_out="${_mc_out:+$_mc_out,}$_mc_tier=$_mc_id"
    else
      ui_detail "$_mc_tier pin $_mc_id is not a usable model in the catalog - re-ranked"
    fi
  done
  printf '%s' "$_mc_out"
}

# 0 = models.env present and current, 1 = not written (caller records it).
# Outcome for scripted callers: CC_MODELS_WROTE (1 = this run wrote the file), CC_MODELS_FAIL
# (reason code when not written), CC_MODELS_HTTP (status behind credentials_rejected / http_error).
# $1 state dir, $2 force (1 = --fresh: overwrite even if it exists),
# $3 experimental (1 = fetch with ?experimental=true so betas compete for fable)
models_configure() {
  _md_dir="$1"
  _md_force="$2"
  _md_exp="${3:-0}"
  _md_file="$_md_dir/models.env"
  CC_MODELS_WROTE=0
  CC_MODELS_FAIL=''
  CC_MODELS_HTTP=''

  if [ -f "$_md_file" ] && [ "$_md_force" != 1 ]; then
    # --experimental only affects a fresh fetch; an existing mapping with no refresh makes it a
    # silent no-op. Say so rather than let the flag look like it did something.
    if [ "${CC_EXPERIMENTAL:-0}" = 1 ]; then
      ui_warn "--experimental needs --fresh to take effect - run: ${CC_REFRESH_CMD:-./setup.sh --fresh} --experimental"
    fi
    models_summary "$_md_file"
    ui_detail "(run ${CC_REFRESH_CMD:-./setup.sh --fresh} to refresh)"
    return 0
  fi

  if [ -z "${CORTI_BEARER:-}" ] || [ -z "${CORTI_BASE_URL:-}" ]; then
    ui_skip "no credentials - can't reach Corti to detect models"
    CC_MODELS_FAIL=creds_missing
    return 1
  fi

  if [ "$_md_force" != 1 ]; then
    if ! ui_is_yes "$(ui_ask "no model mapping yet - detect Corti's current models now? [Y/n]" y n)"; then
      CC_MODELS_FAIL=declined
      return 1
    fi
  fi

  _md_rc=0
  if [ -n "${CC_CATALOG:-}" ]; then
    # A caller-supplied /models body (setup --catalog) stands in for the fetch.
    _md_catalog="$CC_CATALOG"
  else
    _MD_STATUS_FILE="$(mktemp "${TMPDIR:-/tmp}/corti-status.XXXXXX")"
    _md_catalog="$(models_fetch_catalog "$_md_exp")" || _md_rc=$?
    CC_MODELS_HTTP="$(cat "$_MD_STATUS_FILE" 2>/dev/null || true)"
    rm -f "$_MD_STATUS_FILE"
    unset _MD_STATUS_FILE
  fi
  case "$_md_rc" in
    0) ;;
    2) CC_MODELS_FAIL=models_unreachable; return 1 ;;
    3) CC_MODELS_FAIL=credentials_rejected; return 1 ;;
    *) CC_MODELS_FAIL=models_http_error; return 1 ;;
  esac

  # Callers set the repo root before sourcing: CC_REPO_DIR from setup.sh, REPO from the tests.
  _md_js="${CC_REPO_DIR:-${REPO:-.}}/lib/models.mjs"
  # A detection starts from scratch: no pin survives it, except one the caller's catalog still holds
  # (setup --catalog without --fresh). Only the opt-in settings below carry over.
  _md_picks=''
  [ "${CC_KEEP_PINS:-0}" != 1 ] || _md_picks="$(models_catalog_pins "$_md_js" "$_md_catalog" "$_md_file")"
  if [ -n "$_md_picks" ]; then
    _md_env="$(node "$_md_js" --emit "$_md_catalog" "$_md_picks")" || { CC_MODELS_FAIL=models_parse_failed; return 1; }
    for _md_tier in FABLE OPUS SONNET HAIKU; do
      case ",$_md_picks," in
        *",$(printf '%s' "$_md_tier" | tr '[:upper:]' '[:lower:]')="*)
          _md_env="$(printf '%s\nANTHROPIC_DEFAULT_%s_MODEL_PIN="1"' "$_md_env" "$_md_tier")" ;;
      esac
    done
  else
    _md_env="$(node "$_md_js" "$_md_catalog")" || { CC_MODELS_FAIL=models_parse_failed; return 1; }
  fi
  # A pinned fable skips the fingerprint probe, as in the picker, but never repeats opus by id.
  case ",$_md_picks," in *,fable=*) _md_dd=id-only ;; *) _md_dd='' ;; esac
  _md_env="$(models_dedupe_fable "$_md_env" "$_md_dd")"

  # Read before overwrite so --fresh keeps an existing CORTI_EXPERIMENTAL.
  _md_env="$(printf '%s\n%s' "$_md_env" "$(models_experimental_line "$_md_exp" "$_md_file")")"
  # Same read-before-overwrite for the forwarding switch, so a user's "0" survives --fresh.
  _md_env="$(printf '%s\n%s' "$_md_env" "$(models_forward_thinking_line "$_md_file")")"
  # And for the skip-proactive-compaction switch: a stored "0" restores CLI-judged compaction.
  _md_env="$(printf '%s\n%s' "$_md_env" "$(models_unknown_window_line "$_md_file")")"

  # Temp-then-move: the wrapper sources this file on every launch, so a write cut short must never
  # land as models.env. Callers suspend set -e, so a failed write has to return its own failure.
  _md_tmp=''
  # mktemp creates 0600; a plain write honoured the umask, so the moved file is given that mode.
  _md_mode="$(umask -S | tr -d x)"
  # mv into a directory would "succeed" by moving the file inside it.
  if [ ! -d "$_md_file" ] && mkdir -p "$_md_dir" && _md_tmp="$(mktemp "$_md_dir/models.env.XXXXXX")" &&
    printf '%s\n' "$_md_env" >"$_md_tmp" && chmod "$_md_mode" "$_md_tmp" && mv "$_md_tmp" "$_md_file"; then
    :
  else
    [ -z "$_md_tmp" ] || rm -f "$_md_tmp"
    ui_warn "couldn't write $(ui_tilde "$_md_file")"
    CC_MODELS_FAIL=models_write_failed
    return 1
  fi
  CC_MODELS_WROTE=1
  models_summary "$_md_file"
  ui_wrote "$(ui_tilde "$_md_file")"
  return 0
}

models_pick() {
  _mp_exp=0
  _mp_reset=0
  for _mp_arg in "$@"; do
    case "$_mp_arg" in
      --experimental) _mp_exp=1 ;;
      --reset) _mp_reset=1 ;;
      --help|-h)
        cat <<EOF
corti-bridge models - pick which Corti model backs each Claude Code tier.

Usage: corti-bridge models [--experimental] [--reset]

  (default)        Interactively pick a model for each tier (needs CORTI_BEARER/CORTI_BASE_URL)
  --experimental   Include beta models in the candidate lists; persists CORTI_EXPERIMENTAL
  --reset          Clear all pins and re-rank from scratch, no prompts

A chosen model is pinned in models.env; pressing Enter keeps the auto-rank pick
and unpins. Changes take effect on your next corti-bridge session.
EOF
        return 0
        ;;
      *) ;;
    esac
  done
  unset _mp_arg

  if [ -z "${CORTI_BEARER:-}" ] || [ -z "${CORTI_BASE_URL:-}" ]; then
    echo "corti-bridge models: CORTI_BEARER and CORTI_BASE_URL must be set" >&2
    echo "corti-bridge models: run 'npx @corti/cli models init', then open a new terminal" >&2
    return 1
  fi

  _mp_dir="${CORTI_PROXY_CONFIG_DIR:-${CC_PROXY_CONFIG_DIR:-$HOME/.corti-bridge}}"
  _mp_file="$_mp_dir/models.env"
  _mp_js="${CC_REPO_DIR:-${REPO:-.}}/lib/models.mjs"

  _mp_catalog="$(models_fetch_catalog "$_mp_exp")" || return 1
  _mp_auto="$(node "$_mp_js" "$_mp_catalog")" || return 1

  if [ "$_mp_reset" = 1 ]; then
    _mp_env="$(models_dedupe_fable "$_mp_auto")"
    # A reset clears pins, not the stored opt-ins and opt-outs: read before the overwrite,
    # the same read-before-write the setup.sh flow uses.
    _mp_env="$(printf '%s\n%s' "$_mp_env" "$(models_experimental_line "$_mp_exp" "$_mp_file")")"
    _mp_env="$(printf '%s\n%s' "$_mp_env" "$(models_forward_thinking_line "$_mp_file")")"
    _mp_env="$(printf '%s\n%s' "$_mp_env" "$(models_unknown_window_line "$_mp_file")")"
    mkdir -p "$_mp_dir"
    printf '%s\n' "$_mp_env" >"$_mp_file.tmp" && mv "$_mp_file.tmp" "$_mp_file"
    ui_step "corti-bridge models --reset"
    models_summary "$_mp_file"
    ui_wrote "cleared pins -> $(ui_tilde "$_mp_file")"
    return 0
  fi

  # Without the flag, betas stay out of the menus entirely (models.mjs gates on the literal).
  _mp_exp_arg=""
  [ "$_mp_exp" = 1 ] && _mp_exp_arg="--experimental"
  _mp_cands="$(node "$_mp_js" --candidates $_mp_exp_arg "$_mp_catalog")" || return 1

  ui_step "corti-bridge models"
  ui_detail "Fetching Corti's model catalog..."
  ui_detail "Press Enter to keep default, or type a number to choose."

  _mp_picks=""
  for _mp_tier in fable opus sonnet haiku; do
    _mp_role=""
    case "$_mp_tier" in
      fable) _mp_role="(beta-tier, above opus)" ;;
      opus) _mp_role="(your heaviest model)" ;;
      sonnet) _mp_role="" ;;
      haiku) _mp_role="(your fastest)" ;;
    esac

    _mp_tierkey="ANTHROPIC_DEFAULT_$(printf '%s' "$_mp_tier" | tr '[:lower:]' '[:upper:]')_MODEL"
    _mp_default="$(models_env_get "$_mp_file" "$_mp_tierkey" 2>/dev/null || true)"
    [ -n "$_mp_default" ] || _mp_default="$(printf '%s\n' "$_mp_auto" | sed -n "s/^$_mp_tierkey=\"\\(.*\\)\"\$/\\1/p" | head -1)"
    _mp_pinned="$(models_env_get "$_mp_file" "${_mp_tierkey}_PIN" 2>/dev/null || true)"

    # Menu sort (beta, id) differs from auto-rank (SHAPES); default prompt to auto-rank position.
    _mp_auto_id="$(printf '%s\n' "$_mp_auto" | sed -n "s/^$_mp_tierkey=\"\\(.*\\)\"\$/\\1/p" | head -1)"
    _mp_n=0
    _mp_menu=""
    _mp_default_n=1
    _mp_tier_cands="$(printf '%s\n' "$_mp_cands" | grep "^$_mp_tier	" || true)"
    _mp_tier_tmp="$(mktemp)"
    printf '%s\n' "$_mp_tier_cands" >"$_mp_tier_tmp"
    _mp_fallback_sep=""
    while IFS="$(printf '\t')" read -r _mp_c_tier _mp_c_id _mp_c_ctx _mp_c_flags; do
      _mp_n=$((_mp_n + 1))
      _mp_label="$_mp_c_id"
      case "$_mp_c_flags" in
        *fallback*)
          if [ -z "$_mp_fallback_sep" ]; then
            _mp_menu="${_mp_menu}      Or:\n"
            _mp_fallback_sep=1
          fi
          _mp_label="$_mp_c_id"
          ;;
      esac
      _mp_menu="${_mp_menu}      ${_mp_n}) $_mp_label\n"
      [ "$_mp_c_id" != "$_mp_auto_id" ] || _mp_default_n=$_mp_n
    done <"$_mp_tier_tmp"
    rm -f "$_mp_tier_tmp"
    unset _mp_c_tier _mp_c_id _mp_c_ctx _mp_c_flags _mp_fallback_sep _mp_tier_cands _mp_tier_tmp

    if [ "$_mp_n" = 0 ]; then
      [ "$_mp_tier" != fable ] || continue
      ui_warn "no candidate models for the $_mp_tier tier - keeping the default"
      continue
    fi

    # Single candidate — no point asking, just report it.
    if [ "$_mp_n" = 1 ]; then
      _mp_picked="$_mp_auto_id"
      if [ "$_mp_pinned" = "1" ]; then
        ui_detail "$_mp_tier: $_mp_auto_id (pinned, only option)"
      else
        ui_detail "$_mp_tier: $_mp_auto_id (only option)"
      fi
    else
      ui_blank
      ui_step "$_mp_tier  $_mp_role"
      ui_detail "Available:"
      printf '%b' "$_mp_menu" >&2
      ui_blank
      if [ "$_mp_pinned" = "1" ]; then
        ui_detail "Current: $_mp_default (pinned)"
      else
        ui_detail "Current: $_mp_default"
      fi

      # Default = the auto-rank pick's position; press Enter → no change → no pin.
      _mp_choice="$(ui_ask "Choice [$_mp_default_n]:" "$_mp_default_n" "$_mp_default_n")"
      case "$_mp_choice" in
        ''|*[!0-9]*) _mp_choice=$_mp_default_n ;;
      esac
      [ "$_mp_choice" -ge 1 ] 2>/dev/null && [ "$_mp_choice" -le "$_mp_n" ] 2>/dev/null || _mp_choice=$_mp_default_n

      # Resolve the chosen id from the menu (re-walk the candidate list to the nth).
      _mp_picked="$_mp_auto_id"
      _mp_i=1
      for _mp_cand in $(printf '%s\n' "$_mp_cands" | grep "^$_mp_tier	" | cut -f2); do
        if [ "$_mp_i" = "$_mp_choice" ]; then _mp_picked="$_mp_cand"; break; fi
        _mp_i=$((_mp_i + 1))
      done
      unset _mp_cand _mp_i
    fi

    # A choice differing from auto-rank is a pin. Choosing the auto-rank value unpins.
    if [ "$_mp_picked" != "$_mp_auto_id" ]; then
      _mp_picks="${_mp_picks:+$_mp_picks,}$_mp_tier=$_mp_picked"
    fi
  done
  unset _mp_tier _mp_role _mp_tierkey _mp_default _mp_pinned _mp_n _mp_menu _mp_default_n _mp_choice _mp_picked _mp_auto_id

  # Emit the full models.env: --emit overlays the picks on auto-rank (unpicked tiers fall through).
  _mp_env="$(node "$_mp_js" --emit "$_mp_catalog" "$_mp_picks")" || return 1

  # Append _PIN=1 for each pinned tier (the shell's job; models.mjs emits the ranker shape only).
  # Order in the file doesn't matter — the wrapper sources the whole file — so pins go at the end,
  # appended portably rather than spliced after each caps line (sed /a/ diverges BSD/GNU).
  _mp_pins=""
  for _mp_tier in fable opus sonnet haiku; do
    case ",$_mp_picks," in
      *",$_mp_tier="*)
        _mp_tierkey="ANTHROPIC_DEFAULT_$(printf '%s' "$_mp_tier" | tr '[:lower:]' '[:upper:]')_MODEL"
        _mp_pins="${_mp_pins}${_mp_pins:+
}${_mp_tierkey}_PIN=\"1\""
        ;;
    esac
  done
  unset _mp_tier _mp_tierkey
  [ -n "$_mp_pins" ] && _mp_env="$(printf '%s\n%s\n' "$_mp_env" "$_mp_pins")"
  unset _mp_pins

  # Fable dedup runs only when fable is unpinned (a pinned fable is served regardless).
  _mp_fable_pinned=0
  case ",$_mp_picks," in
    *",fable="*) _mp_fable_pinned=1 ;;
  esac
  [ "$_mp_fable_pinned" = 1 ] || _mp_env="$(models_dedupe_fable "$_mp_env")"
  unset _mp_fable_pinned

  # Without --experimental, preserve the existing value.
  _mp_env="$(printf '%s\n%s' "$_mp_env" "$(models_experimental_line "$_mp_exp" "$_mp_file")")"
  # The picker must also keep the stored opt-outs across its overwrite — a user's "0" on
  # preserved thinking or on the compact-skip switch is a stored choice, not a pin.
  _mp_env="$(printf '%s\n%s' "$_mp_env" "$(models_forward_thinking_line "$_mp_file")")"
  _mp_env="$(printf '%s\n%s' "$_mp_env" "$(models_unknown_window_line "$_mp_file")")"

  mkdir -p "$_mp_dir"
  printf '%s\n' "$_mp_env" >"$_mp_file.tmp" && mv "$_mp_file.tmp" "$_mp_file"

  ui_blank
  ui_detail "==> Saving"
  models_summary "$_mp_file"
  ui_wrote "$(ui_tilde "$_mp_file")"
  ui_detail "Changes take effect on your next corti-bridge session."
  return 0
}

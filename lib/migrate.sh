# shellcheck shell=sh
# migrate verb (clone → npm install), sourced by bin/corti-bridge after ui, pathrc and doctor.
# Everything before the wrapper is deleted only reads, so a refusal leaves the machine as it was.

_mg_refuse() {
    ui_error "$1"
    [ -z "${2:-}" ] || ui_detail "$2"
    ui_detail "Nothing was changed."
}

_mg_phys_dir() { (CDPATH= cd -P -- "$(dirname -- "$1")" 2>/dev/null && pwd -P) || true; }

# A setup.sh wrapper: a regular file (npm's bin is a symlink) carrying a real baked path.
_mg_is_clone_wrapper() {
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    _mg_b="$(doctor_proxy_dir "$1")"
    [ -n "$_mg_b" ] && [ "$_mg_b" != /path/to/corti-bridge ]
}

# True when every marked block in $1 is exactly what pathrc_block wrote for dir $2 (shell $3);
# an edited block would let the sed range run on into the user's own lines.
_mg_block_intact() {
    _mg_want="$(pathrc_block "$3" "$2" | sed 1d)"
    if [ "$3" = fish ]; then
        # The fish file is deleted whole, so it may hold nothing else (a legacy marker counts as ours).
        [ "$(grep -v '^$' "$1" | sed "s/^$CC_PATH_MARKER_LEGACY\$/$CC_PATH_MARKER/")" = "$(pathrc_block fish "$2")" ]
        return
    fi
    # ENVIRON, not -v: -v rewrites backslashes and BWK awk rejects a newline in it.
    MG_WANT="$_mg_want" MG_M1="$CC_PATH_MARKER" MG_M2="$CC_PATH_MARKER_LEGACY" awk '
        BEGIN { n = split(ENVIRON["MG_WANT"], w, "\n") }
        k > 0 { if ($0 != w[n - k + 1]) bad = 1; k--; next }
        $0 == ENVIRON["MG_M1"] || $0 == ENVIRON["MG_M2"] { k = n; seen = 1 }
        END { exit (bad || k > 0 || !seen) }
    ' "$1"
}

# Remove our PATH block from every shell's rc files, skipping a shell whose block isn't verbatim.
_mg_remove_blocks() {
    for _mg_sh in zsh bash fish; do
        _mg_ok=1
        _mg_has=0
        _mg_files="$(pathrc_target_files "$_mg_sh")"
        # pathrc_remove deletes the pre-rename fish file whole, marked or not, so check it too.
        _mg_legacy="$HOME/.config/fish/conf.d/corti-claude.fish"
        [ "$_mg_sh" != fish ] || _mg_files="$_mg_files $_mg_legacy"
        for _mg_f in $_mg_files; do
            [ -f "$_mg_f" ] || continue
            pathrc_already_configured "$_mg_f" || [ "$_mg_f" = "$_mg_legacy" ] || continue
            _mg_has=1
            if ! _mg_block_intact "$_mg_f" "$1" "$_mg_sh"; then
                ui_warn "the PATH block in $(ui_tilde "$_mg_f") doesn't match what setup.sh wrote, so it was left alone"
                _mg_ok=0
            fi
        done
        [ "$_mg_has" = 1 ] && [ "$_mg_ok" = 1 ] || continue
        (SHELL="/bin/$_mg_sh"; pathrc_remove) || ui_warn "could not clean the $_mg_sh PATH block"
    done
}

migrate_run() {
    if [ $# -gt 0 ]; then
        echo "corti-bridge: migrate takes no arguments (usage: corti-bridge migrate)" >&2
        return 1
    fi
    ui_step "Moving to the npm install"
    # The wrapper folds CC_PROXY_DIR into CORTI_PROXY_DIR before this runs.
    if [ -n "${CORTI_PROXY_DIR:-}" ]; then
        _mg_refuse "CORTI_PROXY_DIR is set ($CORTI_PROXY_DIR): every install would keep running that tree" \
            "Unset it (and CC_PROXY_DIR), then run corti-bridge migrate again."
        return 1
    fi
    _mg_bin="${CORTI_PROXY_BIN_DIR:-${CC_PROXY_BIN_DIR:-$HOME/.local/bin}}"
    _mg_c="$_mg_bin/corti-bridge"
    _mg_cdir="$(_mg_phys_dir "$_mg_c")"

    # 1. The clone wrapper. A symlink there is npm's own bin (npm prefix ~/.local), or a
    # hand-made link into a clone, which this command did not create and will not remove.
    if [ -L "$_mg_c" ]; then
        _mg_t="$(_self_dir "$_mg_c")"
        if [ -n "$_mg_t" ] && { [ -e "$_mg_t/.git" ] || [ -e "$_mg_t/setup.sh" ]; }; then
            _mg_refuse "$(ui_tilde "$_mg_c") is a symlink into the source tree $(ui_tilde "$_mg_t")" \
                "Remove the link yourself, then run corti-bridge migrate again."
            return 1
        fi
    fi
    if [ ! -e "$_mg_c" ] || [ -L "$_mg_c" ]; then
        while IFS= read -r _mg_w; do
            [ -n "$_mg_w" ] && _mg_is_clone_wrapper "$_mg_w" || continue
            _mg_refuse "a clone wrapper is installed at $(ui_tilde "$_mg_w"), outside $(ui_tilde "$_mg_bin")" \
                "Run it with the directory setup.sh used: CORTI_PROXY_BIN_DIR=$(dirname -- "$_mg_w") corti-bridge migrate"
            return 1
        done <<EOF
$(_d_installs_on_path)
EOF
        ui_detail "no clone install at $(ui_tilde "$_mg_c"): nothing to migrate"
        { mkdir -p "$CORTI_DIR" && printf "" >"$CORTI_DIR/migrate.noticed"; } 2>/dev/null || true
        return 0
    fi
    if ! _mg_is_clone_wrapper "$_mg_c"; then
        _mg_refuse "$(ui_tilde "$_mg_c") is not a corti-bridge clone wrapper, so it was left alone"
        return 1
    fi
    _mg_clone="$(doctor_proxy_dir "$_mg_c")"
    _mg_pkg="$(pkg_field name)"
    _mg_pkg="${_mg_pkg:-@corti/bridge}"

    # 2. The survivor: what runs once the wrapper is gone, from this process's PATH.
    _mg_s=''
    while IFS= read -r _mg_w; do
        if [ -n "$_mg_w" ] && [ "$(_mg_phys_dir "$_mg_w")" != "$_mg_cdir" ]; then _mg_s="$_mg_w"; break; fi
    done <<EOF
$(_d_installs_on_path)
EOF
    if [ -z "$_mg_s" ]; then
        _mg_refuse "no other corti-bridge on PATH: install the npm package first" \
            "npm i -g ${_mg_pkg}, and make sure npm's bin directory is on PATH. If npm fails with EEXIST, its prefix is ~/.local: run ./setup.sh --uninstall in $_mg_clone first."
        return 1
    fi

    # 3. It must be the npm package: a clone or source tree there would just move the problem.
    _mg_t="$(_self_dir "$_mg_s")"
    if [ -z "$_mg_t" ] || [ ! -f "$_mg_t/package.json" ] || [ ! -f "$_mg_t/gateway.mjs" ] ||
        [ -e "$_mg_t/setup.sh" ] || [ -e "$_mg_t/.git" ]; then
        _mg_refuse "$(ui_tilde "$_mg_s") is not an npm install of corti-bridge" \
            "Remove it or put npm's bin directory first on PATH, then run corti-bridge migrate again."
        return 1
    fi

    # 4. Delete the wrapper: from here on nothing shadows the npm install.
    rm -f "$_mg_c"
    ui_wrote "removed $(ui_tilde "$_mg_c")"
    if [ -f "$_mg_bin/corti-claude" ] && [ ! -L "$_mg_bin/corti-claude" ]; then
        rm -f "$_mg_bin/corti-claude"
        ui_wrote "removed legacy $(ui_tilde "$_mg_bin/corti-claude")"
    fi

    # 5. The PATH block puts the whole directory on PATH; other programs there may need it.
    if [ -z "$(ls -A "$_mg_bin" 2>/dev/null)" ]; then
        _mg_remove_blocks "$_mg_bin"
    else
        ui_detail "kept the PATH line for $(ui_tilde "$_mg_bin"): other programs there may need it"
    fi

    { mkdir -p "$CORTI_DIR" && printf "" >"$CORTI_DIR/migrate.noticed"; } 2>/dev/null || true
    ui_blank
    printf 'corti-bridge now runs from %s.\n' "$(ui_tilde "$_mg_s")" >&2
    printf 'Open a new terminal for the change to take effect.\n' >&2
    # Same-version code has the same build id, so this gateway does not restart by itself, and it
    # reads its prompt files from the clone.
    # Every port's pid file: the wrapper just removed served them all.
    _mg_live=0
    for _mg_pf in "$CORTI_DIR"/gateway-*.pid; do
        _mg_gpid="$(cat "$_mg_pf" 2>/dev/null)" || continue
        ps -o command= -p "${_mg_gpid:-0}" 2>/dev/null | grep -qF "$_mg_clone/gateway.mjs" && _mg_live=1
    done
    if [ "$_mg_live" = 1 ]; then
        printf 'A gateway is still running the clone, and its advisor consults can fail until it restarts:\n' >&2
        printf 'run corti-bridge restart when no session is open,\n' >&2
        printf 'then delete %s yourself if you want it gone.\n' "$(ui_tilde "$_mg_clone")" >&2
    else
        printf 'The clone at %s is no longer used: delete it yourself if you want it gone.\n' "$(ui_tilde "$_mg_clone")" >&2
    fi
    return 0
}

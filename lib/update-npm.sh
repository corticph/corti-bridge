# shellcheck shell=sh
# The npm install's counterpart to the clone's commits-behind check. The wrapper keeps the
# throttle, the off switches and the after-session timing; this file asks the registry and
# compares versions. Sourced only for package installs; needs the wrapper's pkg_field and CORTI_DIR.

# Caches the latest published version for the next launch. The wrapper runs it in the background.
update_npm_fetch() {
    _un_name="$(pkg_field name)"
    [ -n "$_un_name" ] || return 0
    command -v npm >/dev/null 2>&1 || return 0
    _un_tmp="$CORTI_DIR/npm-latest.$$"
    if npm view "$_un_name" version </dev/null >"$_un_tmp" 2>/dev/null && [ -s "$_un_tmp" ]; then
        mv "$_un_tmp" "$CORTI_DIR/npm-latest"
    else
        rm -f "$_un_tmp"
    fi
}

# 0 when $1 is a newer release than $2. Only plain x.y.z compare: a prerelease or the
# 0.0.0-development placeholder never prompts an update.
update_npm_newer() {
    case "$1" in '' | *[!0-9.]*) return 1 ;; esac
    case "$2" in '' | *[!0-9.]*) return 1 ;; esac
    _un_a="$1."
    _un_b="$2."
    while [ -n "$_un_a" ] || [ -n "$_un_b" ]; do
        _un_x="${_un_a%%.*}"
        _un_y="${_un_b%%.*}"
        _un_a="${_un_a#*.}"
        _un_b="${_un_b#*.}"
        [ "${_un_x:-0}" -gt "${_un_y:-0}" ] && return 0
        [ "${_un_x:-0}" -lt "${_un_y:-0}" ] && return 1
    done
    return 1
}

# Prints the cached newer version, or returns 1. Reads only the local cache, so it costs nothing
# on the launch path and goes quiet the moment the user upgrades.
update_npm_available() {
    [ -f "$CORTI_DIR/npm-latest" ] || return 1
    _un_latest="$(sed -n '1p' "$CORTI_DIR/npm-latest" 2>/dev/null)"
    update_npm_newer "$_un_latest" "$(pkg_field version)" || return 1
    printf '%s' "$_un_latest"
}

update_npm_notice() {
    echo "" >&2
    echo "corti-bridge: $1 is available (you have $(pkg_field version))." >&2
    echo "  npm i -g $(pkg_field name)@latest" >&2
}

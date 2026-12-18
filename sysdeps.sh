#!/bin/zsh -l

# System Dependencies Manager
# Lists installed packages across all package managers with the reason they
# were installed, and upgrades all of them.
#
# Everything brew bundle can track (taps, formulae, casks, Mac App Store, Go
# and npm packages) lives in a local Brewfile, with the reason as a comment
# after each entry; anything installed but missing from it is reported. The
# rest (gh extensions, Claude plugins, custom installs) takes its reasons from
# ~/.sysdeps-reasons.
#
# Adding a package manager: write a list_* and/or upgrade_* function and
# register it in LIST_STEPS / UPGRADE_STEPS.
#
# Claude Code plugins are handled for ~/.claude plus any extra config dirs
# (one per line) in ~/.sysdeps-claude-config-dirs, so machine-specific paths
# stay out of this repo.

REASONS_FILE="$HOME/.sysdeps-reasons"
# Where `brew bundle --global` looks when ~/.homebrew exists
BREWFILE="$HOME/.homebrew/Brewfile"
CLAUDE_DIRS_FILE="$HOME/.sysdeps-claude-config-dirs"
TIMESTAMP_FILE="$HOME/.sysdeps-last-upgrade"
MAX_AGE_DAYS=7
SDKMAN_INIT="$HOME/.sdkman/bin/sdkman-init.sh"
NVM_INIT="$HOME/.nvm/nvm.sh"

RED=$'\e[31m'
GREEN=$'\e[32m'
YELLOW=$'\e[33m'
RESET=$'\e[0m'

set -e

typeset -A REASONS
FAILED_STEPS=()
MISSING_REASONS=()
UNTRACKED=()

LIST_STEPS=(
    'Brewfile'             list_brewfile
    'Brewfile Drift'       list_brewfile_drift
    'gh Extensions'        list_gh_extensions
    'Custom'               list_custom
    'Claude Code Plugins'  list_claude_plugins
)

UPGRADE_STEPS=(
    'Brew'                 upgrade_brew
    'Mac App Store'        upgrade_mas
    'sdk'                  upgrade_sdkman
    'Java'                 upgrade_java
    'nvm'                  upgrade_node
    'NPM'                  upgrade_npm
    'Go Tools'             upgrade_go_tools
    'gh Extensions'        upgrade_gh_extensions
    'Claude Code'          upgrade_claude
    'Claude Code Plugins'  upgrade_claude_plugins
)

# --- Helpers ----------------------------------------------------------------

has() {
    command -v "$1" >/dev/null 2>&1
}

# Prints a skip notice for the first missing command, so steps can `require x || return 0`
require() {
    local cmd
    for cmd in "$@"; do
        if ! has "$cmd"; then
            echo "  $cmd not installed - skipping"
            return 1
        fi
    done
}

ensure_reasons_file() {
    [[ -f "$REASONS_FILE" ]] && return 0

    echo "Reasons file not found at $REASONS_FILE"
    if read -q "?Would you like to create it? (y/N): "; then
        echo
        cat > "$REASONS_FILE" << 'EOF'
# System dependencies reasons file
# Brew, Mac App Store, Go and npm packages go in the Brewfile instead
# Format: tool:package_name:reason
# Examples:
# gh-ext:github/gh-stack:Stacked PRs from the gh cli
# custom:app-name:Manually installed applications not managed by package managers
# claude-plugin:name@marketplace:What the plugin is for
EOF
        echo "Created $REASONS_FILE"
    else
        echo
        echo "Continuing without reasons file..."
    fi
}

load_reasons() {
    [[ -f "$REASONS_FILE" ]] || return 0

    local line tool rest
    while IFS= read -r line; do
        [[ "$line" == \#* || "$line" != *:*:* ]] && continue
        tool=${line%%:*}
        rest=${line#*:}
        REASONS+=("$tool:${rest%%:*}" "${rest#*:}")
    done < "$REASONS_FILE"
}

# Records entries without a reason in MISSING_REASONS, under the given key
show_entry() {
    local label="$1" reason="$2" key="$3"

    if [[ -n "$reason" ]]; then
        printf "  %-42s - %s\n" "$label" "$reason"
    else
        printf "  %-42s - %sWARNING: No reason specified%s\n" "$label" "$YELLOW" "$RESET"
        MISSING_REASONS+=("$key")
    fi
}

# Reads package names from stdin, one per line
show_reasons() {
    local tool="$1" package found=false

    while IFS= read -r package; do
        if [[ -n "$package" ]]; then
            found=true
            show_entry "$package" "${REASONS[$tool:$package]}" "$tool:$package"
        fi
    done

    if [[ "$found" == false ]]; then
        echo "  None"
    fi
}

extra_claude_config_dirs() {
    [[ -f "$CLAUDE_DIRS_FILE" ]] || return 0

    local line
    while IFS= read -r line; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        echo "${line/#\~/$HOME}"
    done < "$CLAUDE_DIRS_FILE"
}

# An empty dir means the default profile, which needs CLAUDE_CONFIG_DIR unset:
# pointing it at ~/.claude would also move .claude.json into that dir.
# Callers must check that a non-empty dir exists, since claude silently
# creates a fresh profile there otherwise.
claude_in() {
    local dir="$1"
    shift
    if [[ -n "$dir" ]]; then
        CLAUDE_CONFIG_DIR="$dir" claude "$@"
    else
        env -u CLAUDE_CONFIG_DIR claude "$@"
    fi
}

# Takes alternating title/function pairs and records failed steps in FAILED_STEPS
run_steps() {
    local title fn first=true
    local failed_before=${#FAILED_STEPS}

    for title fn in "$@"; do
        [[ "$first" == true ]] || echo
        first=false
        echo "$title:"
        if ! "$fn"; then
            echo "  ${RED}ERROR: $title failed${RESET}"
            FAILED_STEPS+=("$title")
        fi
    done

    (( ${#FAILED_STEPS} == failed_before ))
}

# --- list -------------------------------------------------------------------

list_brewfile() {
    if [[ ! -f "$BREWFILE" ]]; then
        echo "  ${RED}No Brewfile at $BREWFILE${RESET}"
        return 1
    fi

    local line
    while IFS= read -r line; do
        [[ "$line" =~ '^([a-z]+) "([^"]+)"[^#]*(#[[:space:]]*(.*))?$' ]] || continue
        show_entry "${match[1]} ${match[2]}" "${match[4]}" "Brewfile: ${match[1]} ${match[2]}"
    done < "$BREWFILE"
}

# Records findings in UNTRACKED
list_brewfile_drift() {
    require jq || return 0
    [[ -f "$BREWFILE" ]] || return 0

    local -a found trusted kept
    local item

    # Without --force, cleanup only reports what it would remove. Its headings
    # are followed by one package per line; the `brew cleanup` part is skipped.
    found=(${(f)"$(brew bundle cleanup --file="$BREWFILE" 2>/dev/null | awk '
        /^Would untap:/                          { t = "tap"; next }
        /^Would uninstall formulae:/             { t = "brew"; next }
        /^Would uninstall casks:/                { t = "cask"; next }
        /^Would uninstall Mac App Store apps:/   { t = "mas"; next }
        /^Would uninstall Go packages:/          { t = "go"; next }
        /^Would uninstall npm packages:/         { t = "npm"; next }
        /^Would uninstall .*:$/                  { t = $0; sub(/^Would uninstall /, "", t); sub(/:$/, "", t); next }
        /^(Would|Run) /                          { t = ""; next }
        t != "" && NF                            { print t " " $0 ": installed but not in Brewfile" }
    ')"})

    # check reports unmet entries on stderr
    found+=(${(f)"$(brew bundle check --file="$BREWFILE" --no-upgrade --verbose 2>&1 \
        | sed -nE 's/^→ (.*)\.$/\1 (in Brewfile)/p')"})

    trusted=(${(f)"$(brew trust --json v1 2>/dev/null \
        | jq -r '[.taps[], .formulae[], .casks[], .commands[]] | .[]')"})
    kept=(${(f)"$(sed -nE 's/^[a-z]+ "([^"]+)".*trusted: true.*/\1/p' "$BREWFILE")"})
    for item in ${trusted:|kept}; do
        found+=("$item: trusted but not marked trusted in Brewfile")
    done

    if (( ! ${#found} )); then
        echo "  None"
        return 0
    fi
    for item in "${found[@]}"; do
        echo "  ${YELLOW}WARNING: $item${RESET}"
    done
    UNTRACKED+=("${found[@]}")
}

list_gh_extensions() {
    require gh || return 0

    local ext_list
    ext_list=$(gh extension list) || return 1

    # Local extensions have no repo, so fall back to the extension name
    awk -F'\t' '{ n = $1; sub(/^gh /, "", n); print ($2 != "" ? $2 : n) }' <<< "$ext_list" \
        | show_reasons gh-ext
}

list_custom() {
    require claude || return 0
    echo claude-code | show_reasons custom
}

list_claude_plugins() {
    require claude jq || return 0

    local dir
    for dir in "" ${(f)"$(extra_claude_config_dirs)"}; do
        if [[ -n "$dir" && ! -d "$dir" ]]; then
            echo "  ${RED}Config dir not found: $dir${RESET}" >&2
            continue
        fi
        claude_in "$dir" plugin list --json 2>/dev/null | jq -r '.[] | select(.scope != "synced") | .id | select(endswith("@builtin") | not)'
    done | sort -u | show_reasons claude-plugin
}

# --- upgrade ----------------------------------------------------------------
# Steps run as `if` conditions, where set -e is suspended, so they must return
# non-zero themselves on failure.

upgrade_brew() {
    # Use rethab's token regardless of which gh account is currently active
    local -x HOMEBREW_GITHUB_API_TOKEN
    HOMEBREW_GITHUB_API_TOKEN=$(gh auth token --user rethab 2>/dev/null)

    local untrusted
    untrusted=$(brew tap-info --json --installed 2>/dev/null \
        | jq -r '.[] | select(.official == false and .trusted == false) | .name')

    if [[ -n "$untrusted" ]]; then
        echo "  ${RED}Untrusted taps detected:${RESET}"
        echo "$untrusted" | sed 's/^/    /'
        echo "  Trust them with:  brew trust --tap <user>/<tap>"
        echo "  Or remove with:   brew untap <user>/<tap>"
        return 1
    fi

    brew update && brew upgrade --no-ask && brew upgrade --cask --greedy --no-ask
}

upgrade_mas() {
    require mas || return 0
    mas upgrade
}

upgrade_sdkman() {
    require sdk || return 0
    sdk update && sdk selfupdate
}

# Moves to the latest patch release of the current major version and vendor
upgrade_java() {
    require sdk || return 0

    local current major vendor latest
    current=$(sdk current java 2>/dev/null | grep -oE '[0-9][0-9.]*-[a-z]+$')
    if [[ -z "$current" ]]; then
        echo "  No Java version detected - skipping"
        return 0
    fi
    major=${current%%[.-]*}
    vendor=${current##*-}
    echo "  Current: $current (major=$major, vendor=$vendor)"

    latest=$(sdk list java 2>/dev/null \
        | sed 's/\x1b\[[0-9;]*m//g' \
        | grep -oE "${major}\.[0-9]+\.[0-9]+(\.[0-9]+)?-${vendor}" \
        | sort -V \
        | tail -1)

    # Also guards against downgrading when the current version is no longer listed
    if [[ -z "$latest" || "$(printf '%s\n' "$current" "$latest" | sort -V | tail -1)" == "$current" ]]; then
        echo "  Java is up to date"
        return 0
    fi

    echo "  Upgrading Java to $latest..."
    sdk install java "$latest" && sdk default java "$latest"
}

# Moves to the latest release of the current major version
upgrade_node() {
    require nvm node || return 0

    local current major latest
    current=$(node --version)
    major=${${current#v}%%.*}
    latest=$(nvm version-remote "$major") || return 1
    [[ "$latest" == v* ]] || return 1

    if [[ "$latest" == "$current" ]]; then
        echo "  Node.js $current is up to date"
        return 0
    fi

    echo "  Upgrading Node.js $current to $latest..."
    # Without this, global npm packages stay behind on the old version
    nvm install "$latest" --reinstall-packages-from="$current"
}

upgrade_npm() {
    require npm || return 0
    npm update -g
}

# brew bundle can't tell whether Go packages are outdated, so reinstall each
# one from the Brewfile at its latest version
upgrade_go_tools() {
    require go || return 0
    [[ -f "$BREWFILE" ]] || return 0

    local pkg failed=false
    for pkg in ${(f)"$(sed -nE 's/^go "([^"]+)".*/\1/p' "$BREWFILE")"}; do
        echo "  Installing $pkg@latest..."
        if ! go install "$pkg@latest"; then
            echo "  ERROR: go install failed for $pkg"
            failed=true
        fi
    done

    [[ "$failed" == false ]]
}

upgrade_gh_extensions() {
    require gh || return 0
    gh extension upgrade --all
}

upgrade_claude() {
    require claude || return 0
    claude update
}

upgrade_claude_plugins() {
    require claude jq || return 0

    local dir failed=false
    for dir in "" ${(f)"$(extra_claude_config_dirs)"}; do
        upgrade_claude_plugins_in "$dir" || failed=true
    done

    [[ "$failed" == false ]]
}

upgrade_claude_plugins_in() {
    local dir="$1" label="${1:-$HOME/.claude}"
    local plugin_json plugin_id plugin_scope failed=false

    if [[ -n "$dir" && ! -d "$dir" ]]; then
        echo "  Config dir not found: $dir"
        return 1
    fi

    plugin_json=$(claude_in "$dir" plugin list --json 2>/dev/null)
    if [[ -z "$plugin_json" ]] || ! jq -e . <<< "$plugin_json" >/dev/null 2>&1; then
        echo "  Could not read plugin list in $label"
        return 1
    fi

    # Session-scoped plugins are local mods loaded from disk, synced ones are skills
    # Claude Code syncs from claude.ai, and @builtin ones ship inside Claude Code
    # (updated by `claude update`); `plugin update` can't handle any of them.
    plugin_json=$(jq '[.[] | select(.enabled and .scope != "session" and .scope != "synced" and (.id | endswith("@builtin") | not))]' <<< "$plugin_json")

    echo "  Updating $(jq 'length' <<< "$plugin_json") enabled plugin(s) in $label..."
    while IFS=$'\t' read -r plugin_id plugin_scope; do
        [[ -z "$plugin_id" ]] && continue
        echo "  Updating $plugin_id ($plugin_scope)..."
        if ! claude_in "$dir" plugin update "$plugin_id" --scope "$plugin_scope"; then
            echo "  ERROR: Plugin update failed for $plugin_id"
            failed=true
        fi
    done < <(jq -r '.[] | "\(.id)\t\(.scope)"' <<< "$plugin_json")

    [[ "$failed" == false ]]
}

# --- Commands ---------------------------------------------------------------

cmd_list() {
    ensure_reasons_file
    load_reasons
    run_steps "${LIST_STEPS[@]}" || true
}

# Silent unless some package has no reason or the Brewfile is out of sync
cmd_check_reasons() {
    local title fn

    load_reasons
    for title fn in "${LIST_STEPS[@]}"; do
        "$fn" >/dev/null 2>&1 || true
    done

    if (( ${#MISSING_REASONS} )); then
        echo
        echo "${YELLOW}No reason specified for:${RESET}"
        printf '  %s\n' "${MISSING_REASONS[@]}"
    fi

    if (( ${#UNTRACKED} )); then
        echo
        echo "${YELLOW}Brewfile ($BREWFILE) is out of sync:${RESET}"
        printf '  %s\n' "${UNTRACKED[@]}"
        if (( ${#${(M)UNTRACKED:#*"(in Brewfile)"}} )); then
            echo "  Install what is missing: brew bundle install --file=\"$BREWFILE\" --no-upgrade"
            echo "  Or delete its line from the Brewfile if you no longer want it"
        fi
        if (( ${#${(M)UNTRACKED:#*": installed but not in Brewfile"}} )); then
            echo "  Add it to the Brewfile with a reason comment, or uninstall every unlisted package:"
            echo "    brew bundle cleanup --file=\"$BREWFILE\" --force"
        fi
        if (( ${#${(M)UNTRACKED:#*": trusted but not marked trusted in Brewfile"}} )); then
            echo "  Add 'trusted: true' to its entry in the Brewfile"
        fi
    fi
}

cmd_upgrade() {
    if run_steps "${UPGRADE_STEPS[@]}"; then
        date +%s > "$TIMESTAMP_FILE"
        echo
        echo "${GREEN}✓ All upgrades completed successfully!${RESET}"
        echo "${GREEN}  Timestamp saved to $TIMESTAMP_FILE${RESET}"
    else
        echo
        echo "${RED}✗ Failed: ${(j:, :)FAILED_STEPS} - timestamp not updated${RESET}"
        echo "${RED}  Fix the errors above and run upgrade again${RESET}"
        return 1
    fi
}

cmd_check() {
    local last_upgrade
    last_upgrade=$(cat "$TIMESTAMP_FILE" 2>/dev/null) || true

    if [[ "$last_upgrade" != <-> ]]; then
        echo "${RED}┌─────────────────────────────────────────────────────────────┐${RESET}"
        echo "${RED}│ ⚠️  WARNING: System dependencies have never been upgraded!  │${RESET}"
        echo "${RED}│     Run 'sysupgrade' to upgrade all dependencies.           │${RESET}"
        echo "${RED}└─────────────────────────────────────────────────────────────┘${RESET}"
        return 1
    fi

    local days_old=$(( ($(date +%s) - last_upgrade) / 86400 ))
    if (( days_old >= MAX_AGE_DAYS )); then
        local last_upgrade_date=$(date -r "$last_upgrade" "+%Y-%m-%d %H:%M:%S")
        echo "${YELLOW}┌─────────────────────────────────────────────────────────────┐${RESET}"
        printf "%s│ ⚠️  WARNING: Dependencies are %-30s│%s\n" "$YELLOW" "$days_old days old!" "$RESET"
        printf "%s│     Last upgrade: %-42s│%s\n" "$YELLOW" "$last_upgrade_date" "$RESET"
        echo "${YELLOW}│     Consider running 'sysupgrade' to update.                │${RESET}"
        echo "${YELLOW}└─────────────────────────────────────────────────────────────┘${RESET}"
        return 1
    fi
}

usage() {
    cat << EOF
Usage: $0 <command>

Commands:
    list      List installed software packages with reasons
    upgrade   Upgrade all installed packages
    check     Check if dependencies need upgrading (shows warnings)
    help      Show this help message

Examples:
    $0 list
    $0 upgrade
EOF
}

case "$1" in
    list)
        cmd_list
        ;;
    upgrade)
        # sdk and nvm are shell functions that only exist once their init scripts are sourced
        if ! has sdk && [[ -s "$SDKMAN_INIT" ]]; then
            source "$SDKMAN_INIT"
        fi
        if ! has nvm && [[ -s "$NVM_INIT" ]]; then
            source "$NVM_INIT"
        fi
        cmd_upgrade
        cmd_check_reasons
        ;;
    check)
        cmd_check
        ;;
    help|--help|-h)
        usage
        ;;
    "")
        echo "Error: No command specified"
        usage
        exit 1
        ;;
    *)
        echo "Error: Unknown command '$1'"
        usage
        exit 1
        ;;
esac

#!/usr/bin/env bash
#===============================================================================
# dcx/lib/plugin.sh - Plugin Discovery & Loading
#===============================================================================
# Dependencies: yq, gum (optional)
# License: MIT
#===============================================================================

# Prevent multiple sourcing
[[ -n "${_DCX_PLUGIN_LOADED:-}" ]] && return 0
declare -r _DCX_PLUGIN_LOADED=1

#===============================================================================
# GLOBAL VARIABLES
#===============================================================================

# Plugin search directories (in order of priority)
declare -ga DCX_PLUGIN_DIRS=()

# Loaded plugins registry
declare -gA _DCX_LOADED_PLUGINS=()

# Plugin metadata cache
declare -gA _DCX_PLUGIN_CACHE=()

#===============================================================================
# PLUGIN DISCOVERY
#===============================================================================

#-------------------------------------------------------------------------------
# dc_init_plugin_dirs - Initialize plugin search directories
#-------------------------------------------------------------------------------
dc_init_plugin_dirs() {
    DCX_PLUGIN_DIRS=()

    # 1. Installation directory plugins
    local dc_home="${DCX_HOME:-}"
    if [[ -n "$dc_home" && -d "$dc_home/plugins" ]]; then
        DCX_PLUGIN_DIRS+=("$dc_home/plugins")
    fi

    # 2. User plugins ($XDG_CONFIG_HOME or ~/.config)
    local user_plugins="${XDG_CONFIG_HOME:-$HOME/.config}/dcx/plugins"
    [[ -d "$user_plugins" ]] && DCX_PLUGIN_DIRS+=("$user_plugins")

    # 3. System plugins (optional)
    [[ -d "/usr/local/share/dcx/plugins" ]] && DCX_PLUGIN_DIRS+=("/usr/local/share/dcx/plugins")

    # 4. Local project plugins
    [[ -d ".dcx/plugins" ]] && DCX_PLUGIN_DIRS+=(".dcx/plugins")

    return 0
}

#-------------------------------------------------------------------------------
# dc_discover_plugins - Discover all available plugins
#-------------------------------------------------------------------------------
# Returns: List of plugin directories (one per line)
#-------------------------------------------------------------------------------
dc_discover_plugins() {
    # Initialize dirs if not done
    [[ ${#DCX_PLUGIN_DIRS[@]} -eq 0 ]] && dc_init_plugin_dirs

    for dir in "${DCX_PLUGIN_DIRS[@]}"; do
        if [[ -d "$dir" ]]; then
            for plugin in "$dir"/*/plugin.yaml "$dir"/*/plugin.yml; do
                if [[ -f "$plugin" ]]; then
                    dirname "$plugin"
                fi
            done
        fi
    done
}

#-------------------------------------------------------------------------------
# dc_plugin_info - Get plugin metadata
#-------------------------------------------------------------------------------
# Usage: dc_plugin_info /path/to/plugin [field]
# Returns: Full YAML or specific field value
#-------------------------------------------------------------------------------
dc_plugin_info() {
    local plugin_dir="$1"
    local field="${2:-}"

    local plugin_file=""
    if [[ -f "$plugin_dir/plugin.yaml" ]]; then
        plugin_file="$plugin_dir/plugin.yaml"
    elif [[ -f "$plugin_dir/plugin.yml" ]]; then
        plugin_file="$plugin_dir/plugin.yml"
    else
        echo "No plugin.yaml found in: $plugin_dir" >&2
        return 1
    fi

    if [[ -z "$field" ]]; then
        cat "$plugin_file"
    else
        # Why: use the resolved binary ($YQ, set by bin/dcx via `dcx-go binary
        # find yq`) like every other lib/*.sh caller (see lib/logging.sh,
        # lib/plugin.sh gum_bin) instead of a bare `yq` that only works when a
        # system-wide yq happens to be on PATH.
        "${YQ:-yq}" -r ".$field // \"\"" "$plugin_file" 2>/dev/null
    fi
}

#===============================================================================
# PLUGIN LOADING
#===============================================================================

#-------------------------------------------------------------------------------
# dc_load_plugin - Load a plugin
#-------------------------------------------------------------------------------
# Usage: dc_load_plugin /path/to/plugin
#-------------------------------------------------------------------------------
dc_load_plugin() {
    local plugin_dir="$1"

    # Check if already loaded
    local plugin_name
    plugin_name=$(dc_plugin_info "$plugin_dir" "name")

    if [[ -z "$plugin_name" ]]; then
        echo "Could not determine plugin name from: $plugin_dir" >&2
        return 1
    fi

    if [[ -n "${_DCX_LOADED_PLUGINS[$plugin_name]:-}" ]]; then
        return 0  # Already loaded
    fi

    # Get plugin version
    local plugin_version
    plugin_version=$(dc_plugin_info "$plugin_dir" "version")

    # Note: Version check (requires.dcx) intentionally not implemented
    # YAGNI - implement when plugins actually specify minimum versions

    # Check command dependencies
    local requires_cmds
    requires_cmds=$(dc_plugin_info "$plugin_dir" "requires.commands")
    if [[ -n "$requires_cmds" && "$requires_cmds" != "null" ]]; then
        # Parse YAML array
        while IFS= read -r cmd; do
            [[ -z "$cmd" ]] && continue
            if ! command -v "$cmd" &>/dev/null; then
                echo "Plugin '$plugin_name' requires command: $cmd" >&2
                return 1
            fi
        done < <(echo "$requires_cmds" | "${YQ:-yq}" -r '.[]' 2>/dev/null)
    fi

    # Add plugin lib to path
    if [[ -d "$plugin_dir/lib" ]]; then
        DCX_LIB_PATH="${DCX_LIB_PATH:-}:$plugin_dir/lib"
    fi

    # Add plugin bin to PATH
    if [[ -d "$plugin_dir/bin" ]]; then
        export PATH="$plugin_dir/bin:$PATH"
    fi

    # Source init script if exists
    if [[ -f "$plugin_dir/lib/init.sh" ]]; then
        # shellcheck source=/dev/null
        source "$plugin_dir/lib/init.sh"
    fi

    # Mark as loaded
    _DCX_LOADED_PLUGINS[$plugin_name]="$plugin_dir"
    _DCX_PLUGIN_CACHE[$plugin_name]="$plugin_version"

    # Debug output
    if [[ "${DCX_DEBUG:-}" == "1" ]]; then
        echo "Loaded plugin: $plugin_name v$plugin_version"
    fi

    return 0
}

#-------------------------------------------------------------------------------
# dc_load_all_plugins - Load all discovered plugins
#-------------------------------------------------------------------------------
dc_load_all_plugins() {
    local plugins
    plugins=$(dc_discover_plugins)

    while IFS= read -r plugin_dir; do
        [[ -z "$plugin_dir" ]] && continue
        dc_load_plugin "$plugin_dir" || true
    done <<< "$plugins"
}

#-------------------------------------------------------------------------------
# dc_unload_plugin - Unload a plugin
#-------------------------------------------------------------------------------
# Note: Cannot fully unload sourced scripts, but removes from registry
#-------------------------------------------------------------------------------
dc_unload_plugin() {
    local name="$1"

    if [[ -z "${_DCX_LOADED_PLUGINS[$name]:-}" ]]; then
        echo "Plugin not loaded: $name" >&2
        return 1
    fi

    unset "_DCX_LOADED_PLUGINS[$name]"
    unset "_DCX_PLUGIN_CACHE[$name]"

    echo "Unloaded plugin: $name (shell restart recommended)"
}

#===============================================================================
# PLUGIN MANAGEMENT
#===============================================================================

#-------------------------------------------------------------------------------
# _dc_find_plugin_by_name - Find plugin directory by name
#-------------------------------------------------------------------------------
_dc_find_plugin_by_name() {
    local name="$1"
    while IFS= read -r dir; do
        [[ -z "$dir" ]] && continue
        [[ "$(dc_plugin_info "$dir" "name")" == "$name" ]] && echo "$dir" && return 0
    done < <(dc_discover_plugins)
    return 1
}

#-------------------------------------------------------------------------------
# dc_plugin_list - List plugins
#-------------------------------------------------------------------------------
dc_plugin_list() {
    local format="${1:-table}"  # table, json, simple

    local plugins
    plugins=$(dc_discover_plugins)

    case "$format" in
        json)
            echo "["
            local first=true
            while IFS= read -r plugin_dir; do
                [[ -z "$plugin_dir" ]] && continue
                local name version desc
                name=$(dc_plugin_info "$plugin_dir" "name")
                version=$(dc_plugin_info "$plugin_dir" "version")
                desc=$(dc_plugin_info "$plugin_dir" "description")
                local loaded="false"
                [[ -n "${_DCX_LOADED_PLUGINS[$name]:-}" ]] && loaded="true"

                [[ "$first" == "true" ]] || echo ","
                first=false
                printf '  {"name": "%s", "version": "%s", "description": "%s", "loaded": %s, "path": "%s"}' \
                    "$name" "$version" "$desc" "$loaded" "$plugin_dir"
            done <<< "$plugins"
            echo ""
            echo "]"
            ;;

        simple)
            while IFS= read -r plugin_dir; do
                [[ -z "$plugin_dir" ]] && continue
                local name
                name=$(dc_plugin_info "$plugin_dir" "name")
                local status="[ ]"
                [[ -n "${_DCX_LOADED_PLUGINS[$name]:-}" ]] && status="[x]"
                echo "$status $name"
            done <<< "$plugins"
            ;;

        table|*)
            printf "%-20s %-10s %-8s %s\n" "Name" "Version" "Loaded" "Path"
            printf "%-20s %-10s %-8s %s\n" "----" "-------" "------" "----"

            while IFS= read -r plugin_dir; do
                [[ -z "$plugin_dir" ]] && continue
                local name version
                name=$(dc_plugin_info "$plugin_dir" "name")
                version=$(dc_plugin_info "$plugin_dir" "version")
                local loaded="No"
                [[ -n "${_DCX_LOADED_PLUGINS[$name]:-}" ]] && loaded="Yes"

                printf "%-20s %-10s %-8s %s\n" "$name" "$version" "$loaded" "$plugin_dir"
            done <<< "$plugins"
            ;;
    esac
}

#-------------------------------------------------------------------------------
# dc_plugin_install - Install plugin(s) from GitHub
#-------------------------------------------------------------------------------
# Usage:
#   dcx plugin install oracle            # Registered plugin
#   dcx plugin install org/repo@COMMIT   # Any repository, at a full commit hash
#   dcx plugin install oracle,org/repo@COMMIT
#
# Git checks what it downloads against the commit hash.
#-------------------------------------------------------------------------------

# Registered plugins: repository and reviewed commit (same list in install.sh)
declare -grA DCX_PLUGIN_REGISTRY=(
    ["oracle"]="datacosmos-br/dcx-oracle ce1986e5cb0c205e3023dc50dbb726e6a1c40003"
)

# Print "<repo> <commit>" for a registered plugin or an org/repo@COMMIT
_dc_resolve_plugin() {
    local input="$1" name entry

    if [[ "$input" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9._-]*@[0-9a-f]{40}$ ]]; then
        echo "${input/@/ }"
        return 0
    fi

    for name in "${!DCX_PLUGIN_REGISTRY[@]}"; do
        entry="${DCX_PLUGIN_REGISTRY[$name]}"
        if [[ "$input" == "$name" || "$input" == "${entry% *}" ]]; then
            echo "$entry"
            return 0
        fi
    done

    echo "Unknown plugin: $input" >&2
    echo "Registered: ${!DCX_PLUGIN_REGISTRY[*]}. For others, use org/repo@COMMIT with the full commit hash." >&2
    return 1
}

# Check out a commit of a plugin directory's origin
_dc_checkout_plugin() {
    local dir="$1" commit="$2"

    git -C "$dir" fetch --quiet --depth 1 origin "$commit" &&
        git -C "$dir" checkout --quiet --detach "$commit"
}

# Install single plugin
_dc_install_single_plugin() {
    local source repo commit
    source=$(_dc_resolve_plugin "$1") || return 1
    read -r repo commit <<< "$source"

    local plugin_name dest
    plugin_name=$(basename "$repo")
    plugin_name="${plugin_name#dcx-}"
    dest="${XDG_CONFIG_HOME:-$HOME/.config}/dcx/plugins/${plugin_name}"

    if [[ -e "$dest" ]] || _dc_find_plugin_by_name "$plugin_name" >/dev/null; then
        echo "Plugin already installed: $plugin_name"
        echo "Use 'dcx plugin update $plugin_name' to update."
        return 1
    fi

    echo "Installing plugin: $plugin_name (from $repo at $commit)"
    if ! git init --quiet "$dest" ||
        ! git -C "$dest" remote add origin "https://github.com/${repo}.git" ||
        ! _dc_checkout_plugin "$dest" "$commit"; then
        rm -rf "$dest"
        echo "Failed to install: $plugin_name"
        return 1
    fi

    # Verify it's a valid plugin
    if [[ ! -f "$dest/plugin.yaml" && ! -f "$dest/plugin.yml" ]]; then
        echo "Warning: No plugin.yaml found in $plugin_name"
        echo "This may not be a valid dcx plugin."
    fi

    echo ""
    echo "✓ Installed: $plugin_name"
    echo "  Location: $dest"
    return 0
}

dc_plugin_install() {
    local input="$1"

    if [[ -z "$input" || "$input" == "--help" || "$input" == "-h" ]]; then
        cat << 'EOF'
Usage: dcx plugin install <plugin> [plugin2] [plugin3] ...

Plugin names:
  oracle              Registered plugin, at its reviewed commit
  org/repo@COMMIT     Any GitHub repo, at a full commit hash
  NAME,NAME           Comma-separated list

Examples:
  dcx plugin install oracle
  dcx plugin install datacosmos-br/dcx-oracle
EOF
        return 0
    fi

    # Collect all plugins to install
    local -a plugins=()

    # Process all arguments
    for arg in "$@"; do
        # Split by comma if present
        IFS=',' read -ra parts <<< "$arg"
        for part in "${parts[@]}"; do
            # Trim whitespace
            part="${part#"${part%%[![:space:]]*}"}"
            part="${part%"${part##*[![:space:]]}"}"
            [[ -n "$part" ]] && plugins+=("$part")
        done
    done

    # Install each plugin
    local success=0 failed=0
    for plugin in "${plugins[@]}"; do
        echo ""
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        if _dc_install_single_plugin "$plugin"; then
            ((success++)) || true
        else
            ((failed++)) || true
        fi
    done

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Installation complete: $success succeeded, $failed failed"

    [[ $failed -eq 0 ]]
}

#-------------------------------------------------------------------------------
# dc_plugin_remove - Remove an installed plugin
#-------------------------------------------------------------------------------
dc_plugin_remove() {
    local name="$1"
    [[ -z "$name" ]] && { echo "Usage: dcx plugin remove <plugin-name>"; return 1; }

    local plugin_dir
    plugin_dir=$(_dc_find_plugin_by_name "$name") || { echo "Plugin not found: $name"; return 1; }

    dc_confirm "Remove plugin '$name' from $plugin_dir?" || { echo "Cancelled."; return 0; }

    rm -rf "$plugin_dir"
    echo "Removed: $name"
    unset "_DCX_LOADED_PLUGINS[$name]" 2>/dev/null || true
}

#-------------------------------------------------------------------------------
# dc_plugin_update - Move plugins to the commit registered in this dcx version
#-------------------------------------------------------------------------------
_dc_update_plugin_dir() {
    local plugin_dir="$1" name repo commit
    name=$(dc_plugin_info "$plugin_dir" "name")

    if [[ -z "$name" || -z "${DCX_PLUGIN_REGISTRY[$name]:-}" ]]; then
        echo "Not a registered plugin: ${name:-$plugin_dir}. Remove it and install org/repo@COMMIT." >&2
        return 1
    fi
    if [[ ! -d "$plugin_dir/.git" ]]; then
        echo "Plugin was not installed from git: $name. Remove it and install it again." >&2
        return 1
    fi

    read -r repo commit <<< "${DCX_PLUGIN_REGISTRY[$name]}"
    if [[ "$(git -C "$plugin_dir" config remote.origin.url)" != "https://github.com/${repo}.git" ]]; then
        echo "Plugin was not installed from ${repo}: $name. Remove it and install it again." >&2
        return 1
    fi

    echo "Updating: $name"
    _dc_checkout_plugin "$plugin_dir" "$commit"
}

dc_plugin_update() {
    local name="${1:-}" plugin_dir

    if [[ -n "$name" ]]; then
        plugin_dir=$(_dc_find_plugin_by_name "$name") || { echo "Plugin not found: $name"; return 1; }
        _dc_update_plugin_dir "$plugin_dir"
        return
    fi

    # Update all if no name specified
    local failed=0
    echo "Updating all plugins..."
    while IFS= read -r plugin_dir; do
        [[ -z "$plugin_dir" ]] && continue
        _dc_update_plugin_dir "$plugin_dir" || failed=1
    done < <(dc_discover_plugins)
    return "$failed"
}

#===============================================================================
# CLI COMMAND
#===============================================================================

#-------------------------------------------------------------------------------
# dc_plugin_cmd - CLI command handler for 'dcx plugin'
#-------------------------------------------------------------------------------
dc_plugin_cmd() {
    local subcmd="${1:-help}"
    shift 2>/dev/null || true

    case "$subcmd" in
        list|ls)
            dc_plugin_list "${1:-table}"
            ;;
        install|add)
            dc_plugin_install "$@"
            ;;
        remove|rm)
            dc_plugin_remove "$@"
            ;;
        update|upgrade)
            dc_plugin_update "$@"
            ;;
        info)
            local name="$1" dir
            [[ -z "$name" ]] && { echo "Usage: dcx plugin info <name>"; return 1; }
            dir=$(_dc_find_plugin_by_name "$name") || { echo "Plugin not found: $name"; return 1; }
            dc_plugin_info "$dir"
            ;;
        load)
            local name="$1" dir
            [[ -z "$name" ]] && { echo "Usage: dcx plugin load <name>"; return 1; }
            dir=$(_dc_find_plugin_by_name "$name") || { echo "Plugin not found: $name"; return 1; }
            dc_load_plugin "$dir"
            echo "Loaded: $name"
            ;;
        help|*)
            cat << 'EOF'
Usage: dcx plugin <command> [options]

Commands:
  list [format]      List plugins (table, json, simple)
  install <plugin>   Install plugin(s) from GitHub
  remove <name>      Remove plugin
  update [name]      Update plugin(s)
  info <name>        Show plugin details
  load <name>        Load a plugin
  help               Show this help

Install plugin names:
  oracle             Registered plugin, at its reviewed commit
  org/repo@COMMIT    Any GitHub repo, at a full commit hash
  NAME,NAME          Comma-separated list

Examples:
  dcx plugin list
  dcx plugin install oracle
  dcx plugin install datacosmos-br/dcx-oracle
  dcx plugin remove oracle
  dcx plugin update
EOF
            ;;
    esac
}

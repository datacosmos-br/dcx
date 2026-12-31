#!/usr/bin/env bash
#===============================================================================
# scripts/build-binaries.sh - Download DCX bundled binaries
#===============================================================================
# Downloads the tools of etc/tools.yaml to bin/<tool>-<platform>.
# 'dcx tools fetch' downloads and verifies them.
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
BIN_DIR="$PROJECT_DIR/bin"

# Load constants
source "$PROJECT_DIR/lib/constants.sh"

log() { echo "[INFO] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

# Download the given tools, or all of them, for a platform
download_tools() {
    local platform="$1"
    shift

    local tmp_dir file name binary ext=""
    [[ "$platform" == windows-* ]] && ext=".exe"
    tmp_dir=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf ${tmp_dir@Q}" EXIT

    log "=== Platform: $platform ==="
    (cd "$PROJECT_DIR" && DCX_HOME="$PROJECT_DIR" go run ./cmd/dcx tools fetch "$platform" "$tmp_dir" "$@")

    for file in "$tmp_dir"/*; do
        name=$(basename "$file" "$ext")
        binary="${name}-${platform}${ext}"
        mv "$file" "$BIN_DIR/$binary"
        if [[ "$platform" == "$DCX_PLATFORM" ]]; then
            ln -sf "$binary" "$BIN_DIR/${name}"
        fi
        log "Installed: $binary"
    done
    rm -rf "$tmp_dir"
}

usage() {
    cat << EOF
Usage: $0 [OPTIONS] [COMMAND]

Commands:
  all           Download all binaries for current platform (default)
  required      Download only required binaries (gum, yq)
  check         Check which binaries are present

Options:
  --platform P  Target platform (default: current)
  --all-platforms  Download for all supported platforms
  --help        Show this help

Examples:
  $0                    # Download all for current platform
  $0 required           # Download only gum and yq
  $0 --all-platforms    # Download for all platforms
EOF
}

main() {
    local cmd="all"
    local -a platforms=("$DCX_PLATFORM") tools=()

    while [[ $# -gt 0 ]]; do
        case $1 in
            --platform)
                platforms=("$2")
                shift 2
                ;;
            --all-platforms)
                platforms=(linux-amd64 linux-arm64 darwin-amd64 darwin-arm64)
                shift
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            check|all|required)
                cmd="$1"
                shift
                ;;
            *)
                error "Unknown option: $1"
                ;;
        esac
    done

    mkdir -p "$BIN_DIR"

    if [[ "$cmd" == "check" ]]; then
        echo "Checking binaries for ${platforms[0]}..."
        for tool in gum yq rg fd sd sg; do
            if [[ -x "$BIN_DIR/${tool}-${platforms[0]}" ]] || [[ -x "$BIN_DIR/${tool}-${platforms[0]}.exe" ]] || [[ -x "$BIN_DIR/${tool}" ]]; then
                echo "  [OK] $tool"
            else
                echo "  [--] $tool (not found)"
            fi
        done
        return
    fi

    [[ "$cmd" == "required" ]] && tools=(gum yq)
    for platform in "${platforms[@]}"; do
        download_tools "$platform" "${tools[@]}"
    done

    log "Done!"
}

main "$@"

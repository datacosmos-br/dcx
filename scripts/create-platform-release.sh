#!/usr/bin/env bash
#===============================================================================
# create-platform-release.sh - Professional Platform Release Builder
#===============================================================================
# Creates platform-specific release packages with bundled tools.
# The tools of etc/tools.yaml are downloaded and verified by 'dcx tools fetch'.
#
# Usage:
#   ./scripts/create-platform-release.sh <platform> <version> <output-dir>
#   ./scripts/create-platform-release.sh linux-amd64 0.0.1 release/
#   ./scripts/create-platform-release.sh --all 0.0.1 release/
#===============================================================================

set -eo pipefail

#===============================================================================
# CONSTANTS
#===============================================================================
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
readonly PROJECT_NAME="dcx"
readonly TOOLS_YAML="${PROJECT_ROOT}/etc/tools.yaml"
readonly SUPPORTED_PLATFORMS="linux-amd64 linux-arm64 darwin-amd64 darwin-arm64 windows-amd64"

#===============================================================================
# COLORS
#===============================================================================
if [[ -t 1 ]]; then
    readonly RED='\033[0;31m'
    readonly GREEN='\033[0;32m'
    readonly YELLOW='\033[1;33m'
    readonly BLUE='\033[0;34m'
    readonly CYAN='\033[0;36m'
    readonly BOLD='\033[1m'
    readonly DIM='\033[2m'
    readonly NC='\033[0m'
else
    readonly RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' DIM='' NC=''
fi

#===============================================================================
# LOGGING
#===============================================================================
_log()     { echo -e "${GREEN}[✓]${NC} $*"; }
_info()    { echo -e "${BLUE}[i]${NC} $*"; }
_error()   { echo -e "${RED}[✗]${NC} $*" >&2; }
_fatal()   { _error "$*"; exit 1; }
_step()    { echo -e "${CYAN}[→]${NC} $*"; }

_header() {
    local platform="$1"
    echo ""
    echo -e "${BOLD}${CYAN}══════════════════════════════════════════════════════════════${NC}"
    echo -e "${BOLD}  Creating Release: ${platform}${NC}"
    echo -e "${BOLD}${CYAN}══════════════════════════════════════════════════════════════${NC}"
    echo ""
}

#===============================================================================
# RELEASE CREATION
#===============================================================================
_create_release() {
    local platform="$1"
    local version="$2"
    local output_dir="$3"

    _header "$platform"

    # Validate platform
    if [[ ! " $SUPPORTED_PLATFORMS " =~ " $platform " ]]; then
        _fatal "Unsupported platform: $platform"
    fi

    # Check for tools.yaml
    if [[ ! -f "$TOOLS_YAML" ]]; then
        _fatal "tools.yaml not found: $TOOLS_YAML"
    fi

    # Create staging directory
    local staging_dir
    staging_dir=$(mktemp -d)
    trap "rm -rf '$staging_dir' 2>/dev/null || true" EXIT

    local package_name="${PROJECT_NAME}-${version}-${platform}"
    local package_dir="${staging_dir}/${package_name}"

    _info "Package: ${BOLD}${package_name}${NC}"
    _info "Staging: ${DIM}${staging_dir}${NC}"
    echo ""

    # Create directory structure
    _step "Creating directory structure..."
    mkdir -p "${package_dir}"/{bin,lib,etc,share/completions}
    _log "Directories created"

    # Copy base files
    _step "Copying base files..."
    cp -r "${PROJECT_ROOT}/lib/"* "${package_dir}/lib/" 2>/dev/null || true
    cp -r "${PROJECT_ROOT}/etc/"* "${package_dir}/etc/" 2>/dev/null || true

    if [[ -f "${PROJECT_ROOT}/VERSION" ]]; then
        cp "${PROJECT_ROOT}/VERSION" "${package_dir}/"
    else
        echo "$version" > "${package_dir}/VERSION"
    fi
    _log "Base files copied"

    # Copy dcx binary
    _step "Copying dcx binary..."
    local dcx_binary="${PROJECT_ROOT}/bin/dcx-${platform}"
    [[ "$platform" == windows-* ]] && dcx_binary="${dcx_binary}.exe"

    if [[ -f "$dcx_binary" ]]; then
        if [[ "$platform" == windows-* ]]; then
            cp "$dcx_binary" "${package_dir}/bin/dcx.exe"
        else
            # The wrapper runs plugin and update, and the binary next to it runs the rest
            cp "${PROJECT_ROOT}/bin/dcx" "$dcx_binary" "${package_dir}/bin/"
        fi
        _log "dcx binary: OK"
    else
        _fatal "dcx binary not found: $dcx_binary (run 'make build-all' first)"
    fi

    # Download and bundle tools
    echo ""
    _step "Downloading tools from official sources..."
    echo ""

    (cd "$PROJECT_ROOT" && DCX_HOME="$PROJECT_ROOT" go run ./cmd/dcx tools fetch "$platform" "${package_dir}/bin") ||
        _fatal "Tools for ${platform} are incomplete"

    # Show package contents
    echo ""
    _step "Package contents:"
    ls -lh "${package_dir}/bin/" | tail -n +2 | while read -r line; do
        echo "    $line"
    done

    # Create archive
    echo ""
    _step "Creating archive..."
    mkdir -p "$output_dir"
    local output_dir_abs
    output_dir_abs="$(cd "$output_dir" && pwd)"

    local archive_path
    if [[ "$platform" == windows-* ]]; then
        archive_path="${output_dir_abs}/${package_name}.zip"
        # Remove existing file first
        rm -f "$archive_path" 2>/dev/null || true
        (cd "$staging_dir" && zip -qr "$archive_path" "$package_name")
    else
        archive_path="${output_dir_abs}/${package_name}.tar.gz"
        # Remove existing file first
        rm -f "$archive_path" 2>/dev/null || true
        tar -czf "$archive_path" -C "$staging_dir" "$package_name"
    fi
    _log "Archive created"

    # Generate checksum
    _step "Generating checksum..."
    local checksum_file="${archive_path}.sha256"
    rm -f "$checksum_file" 2>/dev/null || true
    (cd "$(dirname "$archive_path")" && sha256sum "$(basename "$archive_path")" > "$(basename "$checksum_file")")
    _log "Checksum generated"

    # Summary
    echo ""
    echo -e "${GREEN}══════════════════════════════════════════════════════════════${NC}"
    echo -e "${GREEN}  Release Complete!${NC}"
    echo -e "${GREEN}══════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${BOLD}Archive:${NC}  $(basename "$archive_path")"
    echo -e "  ${BOLD}Size:${NC}     $(du -h "$archive_path" | cut -f1)"
    echo -e "  ${BOLD}SHA256:${NC}   $(cat "$checksum_file" | cut -d' ' -f1)"
    echo ""
}

#===============================================================================
# MAIN
#===============================================================================
main() {
    local platform="${1:-}"
    local version="${2:-}"
    local output_dir="${3:-release}"

    # Help
    if [[ "$platform" == "-h" || "$platform" == "--help" ]]; then
        cat << EOF
${BOLD}create-platform-release.sh${NC} - Create platform-specific release packages

${BOLD}USAGE:${NC}
    $0 <platform> <version> [output-dir]
    $0 --all <version> [output-dir]

${BOLD}PLATFORMS:${NC}
    linux-amd64    Linux x86_64
    linux-arm64    Linux ARM64
    darwin-amd64   macOS Intel
    darwin-arm64   macOS Apple Silicon
    windows-amd64  Windows x64

${BOLD}EXAMPLES:${NC}
    $0 linux-amd64 0.0.1 release/
    $0 --all 0.0.1 release/

${BOLD}REQUIREMENTS:${NC}
    - Go binaries must be compiled first (make build-all)
    - etc/tools.yaml must exist
    - go to run 'dcx tools fetch'
    - tar, zip for archives
EOF
        exit 0
    fi

    # Validate arguments
    [[ -z "$platform" ]] && _fatal "Missing platform. Use --help for usage."
    [[ -z "$version" ]] && _fatal "Missing version. Use --help for usage."

    # Handle --all
    if [[ "$platform" == "--all" || "$platform" == "all" ]]; then
        for p in $SUPPORTED_PLATFORMS; do
            _create_release "$p" "$version" "$output_dir"
        done
    else
        _create_release "$platform" "$version" "$output_dir"
    fi
}

main "$@"

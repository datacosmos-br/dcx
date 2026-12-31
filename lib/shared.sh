#!/usr/bin/env bash
#===============================================================================
# dcx/lib/shared.sh - Shared Utility Functions
#===============================================================================
# Functions shared between install.sh, update.sh, and Makefile
# NOTE: Platform detection and constants are in lib/constants.sh
#===============================================================================

# Prevent multiple sourcing
[[ -n "${_DCX_SHARED_LOADED:-}" ]] && return 0
declare -r _DCX_SHARED_LOADED=1

# Load constants (provides dc_detect_platform, DCX_GITHUB_REPO, etc.)
# shellcheck source=lib/constants.sh
source "${BASH_SOURCE[0]%/*}/constants.sh"

#===============================================================================
# LOGGING
#===============================================================================

dc_log() {
    echo "[INFO] $*"
}

dc_warn() {
    echo "[WARN] $*" >&2
}

dc_error() {
    echo "[ERROR] $*" >&2
    exit 1
}

#===============================================================================
# DIRECTORY MANAGEMENT
#===============================================================================

dc_create_install_dirs() {
    local install_dir="$1"
    mkdir -p "$install_dir"/{bin,lib,etc,plugins,share/completions}
}

dc_copy_install_files() {
    local source_dir="$1"
    local install_dir="$2"

    # Ensure directories exist
    mkdir -p "$install_dir"/{bin,lib,etc} || return 1

    # Copy core files
    cp -Rf "${source_dir}"/{lib,etc} "$install_dir/" || return 1
    if [[ -d "${source_dir}/bin/completions" ]]; then
        cp -Rf "${source_dir}/bin/completions" "$install_dir/bin/" || return 1
    fi

    # Copy the wrapper, Go binaries and tools (gum, gum-linux-amd64, etc.)
    for binary in "${source_dir}"/bin/{dcx,gum,yq,rg,fd,sd,sg}{,-*}; do
        [[ -f "$binary" ]] || continue
        cp -f "$binary" "$install_dir/bin/" || return 1
    done

    # Last, so that an update that stops half-way can run again
    cp -f "${source_dir}/VERSION" "$install_dir/" || return 1
}

#===============================================================================
# BINARY MANAGEMENT
#===============================================================================

dc_setup_binary_symlinks() {
    local install_dir="$1"
    local platform="${2:-$DCX_PLATFORM}"

    for tool in gum yq rg fd sd sg; do
        if [[ -f "$install_dir/bin/${tool}-${platform}" ]]; then
            ln -sf "${tool}-${platform}" "$install_dir/bin/${tool}" || return 1
        fi
    done
}

#===============================================================================
# DOWNLOAD AND EXTRACTION
#===============================================================================

dc_download_file() {
    local url="$1"
    local output="$2"

    if command -v curl &>/dev/null; then
        curl -fsSL "$url" -o "$output"
    elif command -v wget &>/dev/null; then
        wget -q "$url" -O "$output"
    else
        dc_error "Neither curl nor wget found"
    fi
}

# Verify a downloaded file against the <file>.sha256 published next to it
dc_verify_checksum() {
    local dir="$1"
    local name="$2"
    local expected
    expected=$(awk -v name="$name" '$2 == name || $2 == "*" name { print $1 }' "$dir/${name}.sha256")
    [[ -n "$expected" ]] || return 1

    if command -v sha256sum &>/dev/null; then
        (cd "$dir" && echo "$expected  $name" | sha256sum -c >/dev/null)
    elif command -v shasum &>/dev/null; then
        (cd "$dir" && echo "$expected  $name" | shasum -a 256 -c >/dev/null)
    else
        dc_error "Neither sha256sum nor shasum found"
    fi
}

dc_extract_tarball() {
    local tarball="$1"
    local dest_dir="$2"

    tar -xzf "$tarball" -C "$dest_dir"
}

#===============================================================================
# INSTALLATION
#===============================================================================

# Install from local source directory
dc_install_local() {
    local source_dir="$1"
    local prefix="${2:-$HOME/.local}"
    local install_dir="${prefix}/share/${DCX_PROJECT_NAME}"

    dc_log "Installing ${DCX_PROJECT_NAME} v${DCX_VERSION} from local source..."

    # Create directories
    dc_create_install_dirs "$install_dir" || return 1
    mkdir -p "${prefix}/bin" || return 1

    # Copy files
    dc_copy_install_files "$source_dir" "$install_dir" || return 1

    # Setup binary symlinks
    dc_setup_binary_symlinks "$install_dir" || return 1

    # Only the wrapper is exposed to PATH; it finds DCX_HOME through the link
    # The target is absolute because <prefix>/bin can be a link itself
    ln -sf "$(cd "$install_dir" && pwd -P)/bin/dcx" "${prefix}/bin/dcx" || return 1

    dc_log "Installed to ${install_dir}"
    echo ""
    echo "Add to your shell profile:"
    echo "  export PATH=\"${prefix}/bin:\$PATH\""
}

# Install specific version from GitHub
dc_install_version() {
    local version="$1"
    local target_dir="$2"
    local repo="${3:-$DCX_GITHUB_REPO}"
    local platform="${DCX_PLATFORM}"

    # Create temp directory
    local tmp_dir
    tmp_dir=$(mktemp -d)
    # shellcheck disable=SC2064  # tmp_dir is gone when the trap runs
    trap "rm -rf ${tmp_dir@Q}" EXIT

    # Determine download URLs
    local name="${DCX_PROJECT_NAME}"
    local platform_url="https://github.com/${repo}/releases/download/v${version}/${name}-${version}-${platform}.tar.gz"
    local full_url="https://github.com/${repo}/releases/download/v${version}/${name}-${version}.tar.gz"

    local download_url=""
    local download_name=""

    dc_log "Detecting best download for v${version}..."

    # Check if platform-specific release exists
    if command -v curl &>/dev/null; then
        if curl -fsSL --head "$platform_url" &>/dev/null 2>&1; then
            download_url="$platform_url"
            download_name="${name}-${version}-${platform}.tar.gz"
        else
            download_url="$full_url"
            download_name="${name}-${version}.tar.gz"
        fi
    else
        download_url="$full_url"
        download_name="${name}-${version}.tar.gz"
    fi

    dc_log "Downloading ${download_name}..."
    if ! dc_download_file "$download_url" "$tmp_dir/$download_name" ||
        ! dc_download_file "${download_url}.sha256" "$tmp_dir/${download_name}.sha256"; then
        dc_warn "Could not download ${download_name} and its checksum"
        return 1
    fi
    if ! dc_verify_checksum "$tmp_dir" "$download_name"; then
        dc_warn "Checksum verification failed for ${download_name}"
        return 1
    fi

    dc_log "Extracting..."
    dc_extract_tarball "$tmp_dir/$download_name" "$tmp_dir" || return 1

    # Find extracted directory
    local extracted_dir
    extracted_dir=$(find "$tmp_dir" -maxdepth 1 -type d -name "${name}-*" | head -1)
    [[ -z "$extracted_dir" ]] && extracted_dir="$tmp_dir"

    # Install to target directory
    dc_log "Installing to ${target_dir}..."
    if ! dc_create_install_dirs "$target_dir" ||
        ! dc_copy_install_files "$extracted_dir" "$target_dir" ||
        ! dc_setup_binary_symlinks "$target_dir"; then
        dc_warn "Could not install to ${target_dir}"
        return 1
    fi

    dc_log "Installation complete: ${target_dir}"
}

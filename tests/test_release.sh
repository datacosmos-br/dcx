#!/usr/bin/env bash
#===============================================================================
# test_release.sh - Tests for the scripts that bundle tools
#===============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

test_setup
PROJECT="$TMP_DIR/project"
mkdir -p "$PROJECT/bin" "$TMP_DIR/stub"
cp -r "$LIB_DIR" "$LIB_DIR/../etc" "$LIB_DIR/../scripts" "$PROJECT/"
cp -L "$LIB_DIR/../bin/dcx-go" "$PROJECT/bin/dcx-go"
cp "$LIB_DIR/../bin/dcx" "$LIB_DIR/../VERSION" "$TMP_DIR/"
mv "$TMP_DIR/dcx" "$PROJECT/bin/dcx"
mv "$TMP_DIR/VERSION" "$PROJECT/VERSION"
cp "$PROJECT/bin/dcx-go" "$PROJECT/bin/dcx-$DCX_PLATFORM"
[[ -e "$PROJECT/bin/dcx-linux-arm64" ]] || echo dcx > "$PROJECT/bin/dcx-linux-arm64"
echo dcx > "$PROJECT/bin/dcx-windows-amd64.exe"

# Stand-in for 'go run ./cmd/dcx tools fetch <platform> <dir> [tool...]'.
cat > "$TMP_DIR/stub/go" << 'EOF'
#!/usr/bin/env bash
[[ "$1 $2 $3 $4" == "run ./cmd/dcx tools fetch" ]] || exit 2
[[ "$5" == windows-* ]] && ext=".exe"
echo tool > "$6/gum${ext:-}"
[[ -z "${FETCH_FAILS:-}" ]]
EOF
# The readlink of older macOS versions has no -f.
cat > "$TMP_DIR/stub/readlink" << EOF
#!/usr/bin/env bash
[[ "\$1" == -* ]] && exit 1
exec "$(command -v readlink)" "\$@"
EOF
# Downloads come from the packages this test creates.
cat > "$TMP_DIR/stub/curl" << EOF
#!/usr/bin/env bash
[[ "\$2" == --head ]] && exec test -f "$TMP_DIR/packages/\${3##*/}"
exec cp "$TMP_DIR/packages/\${2##*/}" "\$4"
EOF
chmod +x "$TMP_DIR/stub/go" "$TMP_DIR/stub/readlink" "$TMP_DIR/stub/curl"
export PATH="$TMP_DIR/stub:$PATH"

release() { "$PROJECT/scripts/create-platform-release.sh" "${1:-linux-arm64}" 9.9.9 "$TMP_DIR/${2:-release}"; }
binaries() { DCX_HOME="$PROJECT" "$PROJECT/scripts/build-binaries.sh" --platform "${1:-linux-arm64}"; }

#-------------------------------------------------------------------------------
# Test Groups
#-------------------------------------------------------------------------------

test_platform_release() {
    run_test "release is refused when a tool fails" "! FETCH_FAILS=1 release"
    run_test "no archive is written" "[[ -z \$(find '$TMP_DIR/release' -type f 2>/dev/null) ]]"
    run_test "release is created" "release"
    run_test "it has the fetched tool" \
        "[[ \$(tar -tzf '$TMP_DIR'/release/*.tar.gz) == */bin/gum* ]]"
}

# Run a dcx without the DCX_* variables of this shell
clean_dcx() { env -i HOME="$TMP_DIR" PATH="$PATH" "$@"; }

# The commands of an installed dcx, run through <prefix>/bin/dcx
check_installed() {
    local prefix="$1" home="$1/share/dcx"
    run_test "DCX_HOME is the installed directory" \
        "[[ \$(clean_dcx '$prefix/bin/dcx' version) == *'DCX_HOME: $home'* ]]"
    run_test "dcx plugin runs" "clean_dcx '$prefix/bin/dcx' plugin list"
    run_test "dcx update runs" \
        "[[ \$(clean_dcx '$prefix/bin/dcx' update \"\$(cat '$home/VERSION')\") == *'Already up to date'* ]]"
    run_test "dcx update refuses what is not a version" \
        "[[ \$(clean_dcx '$prefix/bin/dcx' update 1.2.3x 2>&1) == Usage:* ]]"
    ln -s "$prefix/bin/dcx" "$prefix/linked"
    run_test "a link to the command works" \
        "[[ \$(clean_dcx '$prefix/linked' version) == *'DCX_HOME: $home'* ]]"
}

test_installed_package() {
    run_test "package is created" "release '$DCX_PLATFORM' packages"
    run_test "package installs" "PACKAGES='$TMP_DIR/packages' bash -c '
        source \"\$1\"
        set -eo pipefail
        _download() { cp \"\$PACKAGES/\${1##*/}\" \"\$2\"; }
        _install_remote \"\$2\" 9.9.9' _ '$LIB_DIR/../install.sh' '$TMP_DIR/package'"
    check_installed "$TMP_DIR/package"
    run_test "it has the bundled tool" "[[ -f '$TMP_DIR/package/share/dcx/bin/gum' ]]"
}

test_installed_locally() {
    # <prefix>/bin is a link, and an older install left a copy of the wrapper
    mkdir -p "$TMP_DIR/local" "$TMP_DIR/dotfiles/deep/bin"
    ln -s "$TMP_DIR/dotfiles/deep/bin" "$TMP_DIR/local/bin"
    cp "$PROJECT/bin/dcx" "$TMP_DIR/local/bin/dcx"
    echo tool > "$PROJECT/bin/yq-$DCX_PLATFORM"
    run_test "source tree installs" \
        "bash -c 'source \"\$1/lib/shared.sh\"; dc_install_local \"\$1\" \"\$2\"' _ '$PROJECT' '$TMP_DIR/local'"
    check_installed "$TMP_DIR/local"
    run_test "it has the tools of the tree" "[[ -f '$TMP_DIR/local/share/dcx/bin/yq' ]]"
    run_test "dcx update installs another version" \
        "clean_dcx '$TMP_DIR/local/bin/dcx' update 9.9.9 && [[ \$(cat '$TMP_DIR/local/share/dcx/VERSION') == 9.9.9 ]]"
    run_test "the updated dcx runs" "clean_dcx '$TMP_DIR/local/bin/dcx' plugin list"
}

test_windows_package() {
    run_test "Windows package has dcx.exe" "release windows-amd64 windows &&
        [[ \$(unzip -l '$TMP_DIR/windows/dcx-9.9.9-windows-amd64.zip') == */bin/dcx.exe* ]]"
}

test_update_checkout() {
    mkdir "$PROJECT/.git"
    run_test "dcx update refuses a git checkout" \
        "[[ \$(clean_dcx '$PROJECT/bin/dcx' update 9.9.9 2>&1) == *'is a git checkout'* ]]"
    run_test "the checkout is not copied" "[[ -z \$(find '$TMP_DIR' -maxdepth 1 -name 'project.backup*') ]]"
}

test_build_binaries() {
    run_test "a tool that fails is not installed" "! FETCH_FAILS=1 binaries"
    run_test "nothing is left in bin" "[[ ! -e '$PROJECT/bin/gum-linux-arm64' ]]"
    run_test "fetched tool is installed for its platform" "binaries"
    run_test "it has the platform in its name" "[[ -f '$PROJECT/bin/gum-linux-arm64' ]]"
    run_test "Windows tool keeps its extension" \
        "binaries windows-amd64 && [[ -f '$PROJECT/bin/gum-windows-amd64.exe' ]]"
}

#-------------------------------------------------------------------------------
# Run Tests
#-------------------------------------------------------------------------------

describe "Platform Release" test_platform_release
describe "Installed Package" test_installed_package
describe "Installed Locally" test_installed_locally
describe "Windows Package" test_windows_package
describe "Update In A Checkout" test_update_checkout
describe "Build Binaries" test_build_binaries

test_summary

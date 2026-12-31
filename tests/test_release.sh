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
echo dcx > "$PROJECT/bin/dcx-linux-arm64"

# Stand-in for 'go run ./cmd/dcx tools fetch <platform> <dir> [tool...]'.
cat > "$TMP_DIR/stub/go" << 'EOF'
#!/usr/bin/env bash
[[ "$1 $2 $3 $4" == "run ./cmd/dcx tools fetch" ]] || exit 2
[[ "$5" == windows-* ]] && ext=".exe"
echo tool > "$6/gum${ext:-}"
[[ -z "${FETCH_FAILS:-}" ]]
EOF
chmod +x "$TMP_DIR/stub/go"
export PATH="$TMP_DIR/stub:$PATH"

release() { "$PROJECT/scripts/create-platform-release.sh" linux-arm64 9.9.9 "$TMP_DIR/release"; }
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
describe "Build Binaries" test_build_binaries

test_summary

#!/usr/bin/env bash
#===============================================================================
# test_install.sh - Tests for install.sh
#===============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

INSTALLER="${LIB_DIR}/../install.sh"
test_setup

setup_plugin_repo
echo content > "$TMP_DIR/file"
FILE_SHA256=$(openssl dgst -sha256 -r "$TMP_DIR/file" | cut -d' ' -f1)

# Run a snippet with install.sh loaded and downloads served from the fixture.
with_installer() {
    INSTALLER="$INSTALLER" FIXTURES="$TMP_DIR" bash -c '
        source "$INSTALLER"
        set -eo pipefail
        _download() { [[ "$1" != *.sha256 ]] && cp "$FIXTURES/file" "$2"; }
        eval "$1"
    ' _ "$1"
}

#-------------------------------------------------------------------------------
# Test Groups
#-------------------------------------------------------------------------------

test_plugin_registry() {
    run_test "unregistered plugin is refused" "! with_installer '_install_plugin other'"
    run_test "a name with a path is refused" "! with_installer '_install_plugin org/dcx-demo'"
    run_test "nothing is installed" "[[ ! -e '$XDG_CONFIG_HOME' ]]"
    run_test "lib/plugin.sh registers the same plugins" \
        "[[ \$(grep -A1 'A PLUGIN_REGISTRY' '$INSTALLER' | tail -1) == \"\$(grep -A1 'A DCX_PLUGIN_REGISTRY' '$LIB_DIR/plugin.sh' | tail -1)\" ]]"
}

test_plugin_commit() {
    local missing
    missing=$(printf '0%.0s' {1..40})
    run_test "a commit that is not in the repository is refused" \
        "! with_installer 'PLUGIN_REGISTRY[demo]=\"org/dcx-demo $missing\"; _install_plugin demo'"
    run_test "it leaves nothing behind" "[[ ! -e '$DEMO_DIR' ]]"

    local output
    output=$(with_installer "PLUGIN_REGISTRY[demo]='org/dcx-demo $DEMO_COMMIT'; _install_plugins other,demo" 2>&1) && output+=" exit 0"
    run_test "a failed plugin does not stop the next one" "[[ -f '$DEMO_DIR/plugin.yaml' ]]"
    run_test "the plugin is at the registered commit" "[[ \$(git -C '$DEMO_DIR' rev-parse HEAD) == $DEMO_COMMIT ]]"
    run_test "the failure is reported" "[[ \"\$output\" == *'1 plugin(s) failed'* && \"\$output\" != *'exit 0' ]]"

    local install="with_installer 'PLUGIN_REGISTRY[demo]=\"org/dcx-demo $DEMO_COMMIT\"; _install_plugin demo'"
    run_test "an installed plugin is accepted" "$install"
    git -C "$DEMO_DIR" fetch --quiet origin "$DEMO_NEXT"
    git -C "$DEMO_DIR" checkout --quiet "$DEMO_NEXT"
    run_test "an installed plugin at another commit is refused" "! $install"
    git -C "$DEMO_DIR" checkout --quiet "$DEMO_COMMIT"
    echo changed > "$DEMO_DIR/plugin.yaml"
    run_test "a changed plugin is refused" "! $install"
}

test_checksum_is_required() {
    run_test "matching checksum passes" \
        "with_installer '_verify_checksum \"\$FIXTURES/file\" $FILE_SHA256'"
    run_test "missing checksum tool fails" \
        "! with_installer '_command_exists() { false; }; _verify_checksum \"\$FIXTURES/file\" $FILE_SHA256'"

    local output
    output=$(with_installer "_install_remote '$TMP_DIR/prefix' 9.9.9" 2>&1) || true
    run_test "release without a published checksum is refused" "[[ \"\$output\" == *'No checksum published'* ]]"
    run_test "it is not extracted" "[[ \"\$output\" != *Extracting* ]]"
}

#-------------------------------------------------------------------------------
# Run Tests
#-------------------------------------------------------------------------------

describe "Plugin Registry" test_plugin_registry
describe "Plugin Commit" test_plugin_commit
describe "Checksum Is Required" test_checksum_is_required

test_summary

#!/usr/bin/env bash
#===============================================================================
# test_install.sh - Tests for install.sh
#===============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/test_helpers.sh"

INSTALLER="${LIB_DIR}/../install.sh"
test_setup

# Fixture installer: records its arguments when it runs.
cat > "$TMP_DIR/plugin.sh" << EOF
echo "\$*" > "$TMP_DIR/executed"
EOF
PLUGIN_SHA256=$(openssl dgst -sha256 -r "$TMP_DIR/plugin.sh" | cut -d' ' -f1)

# Run a snippet with install.sh loaded and downloads served from the fixture.
with_installer() {
    rm -f "$TMP_DIR/executed" "$TMP_DIR/requested"
    INSTALLER="$INSTALLER" FIXTURES="$TMP_DIR" bash -c '
        source "$INSTALLER"
        set -eo pipefail
        _download() {
            echo "$1" >> "$FIXTURES/requested"
            [[ "$1" != *.sha256 ]] && cp "$FIXTURES/plugin.sh" "$2"
        }
        curl() {
            echo "$*" >> "$FIXTURES/requested"
            cat "$FIXTURES/plugin.sh"
        }
        eval "$1"
    ' _ "$1"
}

requested() { [[ -e "$TMP_DIR/requested" ]]; }
executed() { [[ -e "$TMP_DIR/executed" ]]; }

#-------------------------------------------------------------------------------
# Test Groups
#-------------------------------------------------------------------------------

test_plugin_registry() {
    run_test "unregistered plugin is refused" "! with_installer '_install_plugin other'"
    run_test "nothing is downloaded for it" "! requested"
    run_test "a name with a path is refused" "! with_installer '_install_plugin a/b'"
    run_test "nothing is downloaded for it" "! requested"
}

test_plugin_verification() {
    run_test "plugin with a different checksum is refused" "! with_installer '_install_plugin oracle'"
    run_test "its installer was downloaded" "requested"
    run_test "its installer does not run" "! executed"

    run_test "verified plugin installs" \
        "with_installer 'PLUGIN_INSTALLERS[oracle]=\"org/repo commit $PLUGIN_SHA256\"; _install_plugin oracle'"
    run_test "its installer runs with --skip-dcx" "[[ \$(< '$TMP_DIR/executed') == --skip-dcx ]]"
}

test_checksum_is_required() {
    run_test "matching checksum passes" \
        "with_installer '_verify_checksum \"\$FIXTURES/plugin.sh\" $PLUGIN_SHA256'"
    run_test "missing checksum tool fails" \
        "! with_installer '_command_exists() { false; }; _verify_checksum \"\$FIXTURES/plugin.sh\" $PLUGIN_SHA256'"

    local output
    output=$(with_installer "_install_remote '$TMP_DIR/prefix' 9.9.9" 2>&1) || true
    run_test "release without a published checksum is refused" "[[ \"\$output\" == *'No checksum published'* ]]"
    run_test "it is not extracted" "[[ \"\$output\" != *Extracting* ]]"
}

#-------------------------------------------------------------------------------
# Run Tests
#-------------------------------------------------------------------------------

describe "Plugin Registry" test_plugin_registry
describe "Plugin Verification" test_plugin_verification
describe "Checksum Is Required" test_checksum_is_required

test_summary

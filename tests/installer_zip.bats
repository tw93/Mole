#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home installers-home

    if command -v zip > /dev/null 2>&1; then
        export ZIP_AVAILABLE=1
    else
        export ZIP_AVAILABLE=0
    fi
    if command -v zipinfo > /dev/null 2>&1 || command -v unzip > /dev/null 2>&1; then
        export ZIP_LIST_AVAILABLE=1
    else
        export ZIP_LIST_AVAILABLE=0
    fi
    if command -v unzip > /dev/null 2>&1; then
        export UNZIP_AVAILABLE=1
    else
        export UNZIP_AVAILABLE=0
    fi
}

teardown_file() {
    mole_test_teardown_home
}

setup() {
    # Safety: refuse to operate on a real home directory.
    if [[ "$HOME" != "${BATS_TEST_DIRNAME}/tmp-"* ]]; then
        printf 'FATAL: HOME is not a test temp dir: %s\n' "$HOME" >&2
        return 1
    fi
    export TERM="xterm-256color"
    export MO_DEBUG=0

    # Create standard scan directories
    mkdir -p "$HOME/Downloads"
    mkdir -p "$HOME/Desktop"
    mkdir -p "$HOME/Documents"
    mkdir -p "$HOME/Public"
    mkdir -p "$HOME/Library/Downloads"

    # Clear previous test files
    rm -rf "${HOME:?}/Downloads"/*
    rm -rf "${HOME:?}/Desktop"/*
    rm -rf "${HOME:?}/Documents"/*
}

zip_list_available() {
    [[ "${ZIP_LIST_AVAILABLE:-0}" -eq 1 ]]
}

require_zip_list() {
    zip_list_available
}

require_zip_support() {
    [[ "${ZIP_AVAILABLE:-0}" -eq 1 && "${ZIP_LIST_AVAILABLE:-0}" -eq 1 ]]
}

require_unzip_support() {
    [[ "${ZIP_AVAILABLE:-0}" -eq 1 && "${UNZIP_AVAILABLE:-0}" -eq 1 ]]
}

# Test ZIP installer detection

@test "is_installer_zip: detects ZIP with installer content even with many entries" {
    if ! require_zip_support; then
        return 0
    fi

    # Create a ZIP with many files (more than old MAX_ZIP_ENTRIES=5)
    # Include a .app file to have installer content
    mkdir -p "$HOME/Downloads/large-app"
    touch "$HOME/Downloads/large-app/MyApp.app"
    for i in {1..9}; do
        touch "$HOME/Downloads/large-app/file$i.txt"
    done
    (cd "$HOME/Downloads" && zip -q -r large-installer.zip large-app)

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        if is_installer_zip "'"$HOME/Downloads/large-installer.zip"'"; then
            echo "INSTALLER"
        else
            echo "NOT_INSTALLER"
        fi
    ' bash "$PROJECT_ROOT/bin/installer.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == "INSTALLER" ]]
}

@test "is_installer_zip: detects ZIP with app content" {
    if ! require_zip_support; then
        return 0
    fi

    mkdir -p "$HOME/Downloads/app-content"
    touch "$HOME/Downloads/app-content/MyApp.app"
    (cd "$HOME/Downloads" && zip -q -r app.zip app-content)

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        if is_installer_zip "'"$HOME/Downloads/app.zip"'"; then
            echo "INSTALLER"
        else
            echo "NOT_INSTALLER"
        fi
    ' bash "$PROJECT_ROOT/bin/installer.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == "INSTALLER" ]]
}

@test "is_installer_zip: rejects ZIP when installer pattern appears after MAX_ZIP_ENTRIES" {
    if ! require_zip_support; then
        return 0
    fi

    # Create a ZIP where .app appears after the 50th entry
    mkdir -p "$HOME/Downloads/deep-content"
    local -a ordered_entries=()
    for i in {1..51}; do
        touch "$HOME/Downloads/deep-content/file$i.txt"
        ordered_entries+=("deep-content/file$i.txt")
    done
    # Explicit ZIP argument order avoids relying on filesystem traversal order.
    touch "$HOME/Downloads/deep-content/MyApp.app"
    ordered_entries+=("deep-content/MyApp.app")
    (cd "$HOME/Downloads" && zip -q deep.zip "${ordered_entries[@]}")

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        if is_installer_zip "'"$HOME/Downloads/deep.zip"'"; then
            echo "INSTALLER"
        else
            echo "NOT_INSTALLER"
        fi
    ' bash "$PROJECT_ROOT/bin/installer.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == "NOT_INSTALLER" ]]
}

@test "is_installer_zip: detects ZIP with real app bundle structure" {
    if ! require_zip_support; then
        return 0
    fi

    # Create a realistic .app bundle structure (directory, not just a file)
    mkdir -p "$HOME/Downloads/RealApp.app/Contents/MacOS"
    mkdir -p "$HOME/Downloads/RealApp.app/Contents/Resources"
    echo "#!/bin/bash" > "$HOME/Downloads/RealApp.app/Contents/MacOS/RealApp"
    chmod +x "$HOME/Downloads/RealApp.app/Contents/MacOS/RealApp"
    cat > "$HOME/Downloads/RealApp.app/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>RealApp</string>
</dict>
</plist>
EOF
    (cd "$HOME/Downloads" && zip -q -r realapp.zip RealApp.app)

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        if is_installer_zip "'"$HOME/Downloads/realapp.zip"'"; then
            echo "INSTALLER"
        else
            echo "NOT_INSTALLER"
        fi
    ' bash "$PROJECT_ROOT/bin/installer.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == "INSTALLER" ]]
}

@test "is_installer_zip: rejects ZIP with only regular files" {
    if ! require_zip_support; then
        return 0
    fi

    mkdir -p "$HOME/Downloads/data"
    touch "$HOME/Downloads/data/file1.txt"
    touch "$HOME/Downloads/data/file2.pdf"
    (cd "$HOME/Downloads" && zip -q -r data.zip data)

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        if is_installer_zip "'"$HOME/Downloads/data.zip"'"; then
            echo "INSTALLER"
        else
            echo "NOT_INSTALLER"
        fi
    ' bash "$PROJECT_ROOT/bin/installer.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == "NOT_INSTALLER" ]]
}

@test "is_installer_zip: returns NOT_INSTALLER when ZIP list command is unavailable" {
    touch "$HOME/Downloads/empty.zip"

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        ZIP_LIST_CMD=()
        if is_installer_zip "$2"; then
            echo "INSTALLER"
        else
            echo "NOT_INSTALLER"
        fi
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads/empty.zip"

    [ "$status" -eq 0 ]
    [[ "$output" == "NOT_INSTALLER" ]]
}

@test "is_installer_zip: works with unzip list command" {
    if ! require_unzip_support; then
        return 0
    fi

    mkdir -p "$HOME/Downloads/app-content"
    touch "$HOME/Downloads/app-content/MyApp.app"
    (cd "$HOME/Downloads" && zip -q -r app.zip app-content)

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        ZIP_LIST_CMD=(unzip -Z -1)
        if is_installer_zip "$2"; then
            echo "INSTALLER"
        else
            echo "NOT_INSTALLER"
        fi
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads/app.zip"

    [ "$status" -eq 0 ]
    [[ "$output" == "INSTALLER" ]]
}

# Integration tests: ZIP scanning inside scan_all_installers

@test "scan_all_installers: finds installer ZIP in Downloads" {
    if ! require_zip_support; then
        return 0
    fi

    # Create a valid installer ZIP (contains .app)
    mkdir -p "$HOME/Downloads/app-content"
    touch "$HOME/Downloads/app-content/MyApp.app"
    (cd "$HOME/Downloads" && zip -q -r installer.zip app-content)

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        scan_all_installers
    ' bash "$PROJECT_ROOT/bin/installer.sh"

    [ "$status" -eq 0 ]
    [[ "$output" == *"installer.zip"* ]]
}

@test "scan_all_installers: ignores non-installer ZIP in Downloads" {
    if ! require_zip_support; then
        return 0
    fi

    # Create a non-installer ZIP (only regular files)
    mkdir -p "$HOME/Downloads/data"
    touch "$HOME/Downloads/data/file1.txt"
    touch "$HOME/Downloads/data/file2.pdf"
    (cd "$HOME/Downloads" && zip -q -r data.zip data)

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        scan_all_installers
    ' bash "$PROJECT_ROOT/bin/installer.sh"

    [ "$status" -eq 0 ]
    [[ "$output" != *"data.zip"* ]]
}

@test "scan_installers_in_path recognizes mixed-case installer suffixes" {
    if ! require_zip_support; then
        return 0
    fi

    local fixtures="$BATS_TEST_TMPDIR/suffixes"
    mkdir -p "$fixtures" "$BATS_TEST_TMPDIR/Demo.app"
    touch "$BATS_TEST_TMPDIR/Demo.app/marker" "$BATS_TEST_TMPDIR/notes.txt"
    (cd "$BATS_TEST_TMPDIR" && zip -q -r "$fixtures/Application.ZiP" Demo.app)
    (cd "$BATS_TEST_TMPDIR" && zip -q "$fixtures/Notes.ZIP" notes.txt)
    printf '%s\n' 'invalid archive' > "$fixtures/Broken.ZIP"
    touch "$fixtures/Image.DmG" "$fixtures/Package.PKG" "$fixtures/Bundle.MpKg" \
        "$fixtures/Media.ISO" "$fixtures/Archive.XiP"

    local scan_path
    local -a scan_paths=(/usr/bin:/bin:/usr/sbin:/sbin)
    if command -v fd > /dev/null 2>&1; then
        scan_paths+=("$PATH")
    fi
    for scan_path in "${scan_paths[@]}"; do
        # shellcheck disable=SC2016 # The child shell expands its positional arguments.
        run env PATH="$scan_path" MOLE_TEST_MODE=1 /bin/bash -euo pipefail -c '
            source "$1"
            scan_installers_in_path "$2" | tr "\000" "\n" | sort
        ' bash "$PROJECT_ROOT/bin/installer.sh" "$fixtures"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [ "${#lines[@]}" -eq 6 ] || { echo "$output"; return 1; }
        local file
        for file in Application.ZiP Archive.XiP Bundle.MpKg Image.DmG Media.ISO Package.PKG; do
            [[ "$output" == *"$fixtures/$file"* ]] || { echo "$output"; return 1; }
        done
    done
}

@test "scan_installers_in_path matches mixed-case installer entries inside ZIPs" {
    if ! require_zip_support; then
        skip "zip and a ZIP listing tool are required"
    fi

    local fixtures="$BATS_TEST_TMPDIR/ZIP files"
    mkdir -p "$fixtures" "$BATS_TEST_TMPDIR/Demo.ApP/Contents"
    (
        cd "$BATS_TEST_TMPDIR" || exit 1
        touch Demo.ApP/Contents/Info.plist Setup.PKG Image.DmG Tools.XIP Control.pkg Notes.PKG.txt ReadmeXIP
        zip -q "$fixtures/App.zip" Demo.ApP/Contents/Info.plist
        zip -q "$fixtures/Control.zip" Control.pkg
        zip -q "$fixtures/Package.zip" Setup.PKG
        zip -q "$fixtures/Image.zip" Image.DmG
        zip -q "$fixtures/Tools.zip" Tools.XIP
        zip -q "$fixtures/Personal.zip" Notes.PKG.txt ReadmeXIP
    )

    local tool expected failed=0
    expected=$(printf '%s\n' "$fixtures"/{App,Control,Image,Package,Tools}.zip)
    for tool in zipinfo unzip; do
        command -v "$tool" > /dev/null 2>&1 || continue
        # shellcheck disable=SC2016 # The child shell expands its positional arguments.
        run env MOLE_TEST_MODE=1 /bin/bash -euo pipefail -c '
            source "$1"
            if [[ "$3" == unzip ]]; then
                ZIP_LIST_CMD=(unzip -Z -1)
            else
                ZIP_LIST_CMD=(zipinfo -1)
            fi
            scan_installers_in_path "$2" | tr "\000" "\n" | sort
        ' bash "$PROJECT_ROOT/bin/installer.sh" "$fixtures" "$tool"
        if [[ "$status" -ne 0 || "$output" != "$expected" ]]; then
            printf '%s returned %s and listed\n%s\n' "$tool" "$status" "$output"
            failed=1
        fi
    done
    [ "$failed" -eq 0 ]
}

# Failure path tests for scan_installers_in_path

@test "scan_installers_in_path: skips corrupt ZIP files" {
    if ! require_zip_list; then
        return 0
    fi

    # Create a corrupt ZIP file by just writing garbage data
    echo "This is not a valid ZIP file" > "$HOME/Downloads/corrupt.zip"

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        scan_installers_in_path "$2"
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

    # Should succeed (return 0) and silently skip the corrupt ZIP
    [ "$status" -eq 0 ]
    # Output should be empty since corrupt.zip is not a valid installer
    [[ -z "$output" ]]
}

@test "scan_installers_in_path: handles permission-denied files" {
    if ! require_zip_support; then
        return 0
    fi

    # Create a valid installer ZIP
    mkdir -p "$HOME/Downloads/app-content"
    touch "$HOME/Downloads/app-content/MyApp.app"
    (cd "$HOME/Downloads" && zip -q -r readable.zip app-content)

    # Create a readable installer ZIP alongside a permission-denied file
    mkdir -p "$HOME/Downloads/restricted-app"
    touch "$HOME/Downloads/restricted-app/App.app"
    (cd "$HOME/Downloads" && zip -q -r restricted.zip restricted-app)

    # Remove read permissions from restricted.zip
    chmod 000 "$HOME/Downloads/restricted.zip"

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        scan_installers_in_path "$2"
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

    # Should succeed and find the readable.zip but skip restricted.zip
    [ "$status" -eq 0 ]
    [[ "$output" == *"readable.zip"* ]] || return 1
    [[ "$output" != *"restricted.zip"* ]] || return 1

    # Cleanup: restore permissions for teardown
    chmod 644 "$HOME/Downloads/restricted.zip"
}

@test "scan_installers_in_path: finds installer ZIP alongside corrupt ZIPs" {
    if ! require_zip_support; then
        return 0
    fi

    # Create a valid installer ZIP
    mkdir -p "$HOME/Downloads/app-content"
    touch "$HOME/Downloads/app-content/MyApp.app"
    (cd "$HOME/Downloads" && zip -q -r valid-installer.zip app-content)

    # Create a corrupt ZIP
    echo "garbage data" > "$HOME/Downloads/corrupt.zip"

    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        scan_installers_in_path "$2"
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

    # Should find the valid ZIP and silently skip the corrupt one
    [ "$status" -eq 0 ]
    [[ "$output" == *"valid-installer.zip"* ]] || return 1
    [[ "$output" != *"corrupt.zip"* ]]
}

@test "ZIP inspection consumes a complete large listing without losing an early match" {
    # shellcheck disable=SC2016 # Expanded by the fake command at execution time.
    mole_test_fake_command zipinfo 'printf "Installer.app/\n"; i=0; while [[ $i -lt 12000 ]]; do printf "ordinary-file-%s.txt\n" "$i"; i=$((i + 1)); done'
    run /bin/bash --noprofile --norc -c '
        export MOLE_TEST_MODE=1
        source "$1"
        is_installer_zip "$HOME/Downloads/large.zip"
    ' bash "$PROJECT_ROOT/bin/installer.sh"
    [ "$status" -eq 0 ]
}

@test "one stalled ZIP inspection is skipped and the rest still publish" {
    touch "$HOME/Downloads/first.dmg" "$HOME/Downloads/stalled.zip"
    # shellcheck disable=SC2016 # Expanded by the fake command at execution time.
    mole_test_fake_command fd 'printf "%s\0" "$HOME/Downloads/first.dmg" "$HOME/Downloads/stalled.zip"'
    mole_test_fake_command zipinfo 'printf "Installer.app/\n"; exec sleep 30'
    # shellcheck disable=SC2016 # The child shell evaluates this script.
    run env MOLE_TIMEOUT_SHORT_QUERY_SEC=2 /bin/bash --noprofile --norc -c '
        export MOLE_TEST_MODE=1
        source "$1"
        scan_all_installers() { scan_installers_in_path "$HOME/Downloads" "$1"; }
        rc=0
        collect_installers || rc=$?
        [[ $rc -eq 0 ]] || { echo "rc=$rc"; exit 1; }
        [[ ${#INSTALLER_PATHS[@]} -eq 1 && "${INSTALLER_PATHS[0]}" == "$HOME/Downloads/first.dmg" ]] || exit 1
        [[ -f "$HOME/Downloads/first.dmg" && -f "$HOME/Downloads/stalled.zip" ]] || exit 1
        [[ $SECONDS -lt 6 ]] || exit 1
    ' bash "$PROJECT_ROOT/bin/installer.sh"
    [ "$status" -eq 0 ]
}

@test "ZIP inspections share one cumulative budget across candidates" {
    touch "$HOME/Downloads/first.zip" "$HOME/Downloads/second.zip" "$HOME/Downloads/third.zip"
    export INSTALLER_TRACE="$BATS_TEST_TMPDIR/archive-trace"
    # shellcheck disable=SC2016 # Expanded by the fake command at execution time.
    mole_test_fake_command fd 'printf "%s\0" "$HOME/Downloads/first.zip" "$HOME/Downloads/second.zip" "$HOME/Downloads/third.zip"'
    mole_test_fake_command zipinfo 'printf "Installer.app/\n"'
    # shellcheck disable=SC2016 # The child shell evaluates this script.
    run env MOLE_TIMEOUT_DISK_VERIFY_SEC=6 MOLE_TIMEOUT_SHORT_QUERY_SEC=7 /bin/bash --noprofile --norc -c '
        export MOLE_TEST_MODE=1
        source "$1"
        # Isolate cumulative deadline arithmetic from shell startup and scheduling.
        # Unsetting SECONDS removes its automatic clock before assigning test time.
        unset SECONDS
        SECONDS=0
        run_with_timeout() {
            local duration="$1"
            shift
            if [[ "$1" == zipinfo ]]; then
                printf "%s %s\n" "$duration" "${3##*/}" >> "$INSTALLER_TRACE"
                SECONDS=$((SECONDS + 3))
            fi
            "$@"
        }
        rc=0
        scan_installers_in_path "$HOME/Downloads" > "$2" || rc=$?
        mole_rc_timeout "$rc" || exit 1
        [[ ! -s "$2" && $SECONDS -eq 6 ]] || exit 1
        [[ "$(cat "$INSTALLER_TRACE")" == "$(printf "6 first.zip\n3 second.zip")" ]] || exit 1
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$BATS_TEST_TMPDIR/scan-output"
    [ "$status" -eq 0 ]
}

@test "is_installer_zip: escapes Info-ZIP wildcards in basename only across zipinfo and unzip" {
    if ! require_zip_support; then
        return 0
    fi

    local work="$BATS_TEST_TMPDIR/glob-edge"
    mkdir -p "$work/app_src/MyApp.app" "$work/plain_src" "$work/dir[1]"
    touch "$work/app_src/MyApp.app/binary" "$work/plain_src/readme.txt"

    # Non-installer archives whose basenames would glob onto installer siblings without escaping.
    (cd "$work/app_src" && zip -q -r "$work/notes1.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/notes[1].zip" readme.txt)

    (cd "$work/app_src" && zip -q -r "$work/nega.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/neg[!x].zip" readme.txt)

    (cd "$work/app_src" && zip -q -r "$work/axb1c\\d1.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/a*b?c\\d[1].zip" readme.txt)

    (cd "$work/plain_src" && zip -q -r "$work/broken[name.zip" readme.txt)
    (cd "$work/app_src" && zip -q -r "$work/MyApp[2].zip" MyApp.app)

    # Literal backslash without wildcard trigger must stay untouched for Info-ZIP.
    (cd "$work/app_src" && zip -q -r "$work/a\\b.zip" MyApp.app)
    (cd "$work/app_src" && zip -q -r "$work/plainb.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/plain\\b.zip" readme.txt)

    # Parent directory containing [...] must NOT enable backslash unescaping in basename.
    (cd "$work/app_src" && zip -q -r "$work/dir[1]/MyApp.zip" MyApp.app)
    (cd "$work/app_src" && zip -q -r "$work/dir[1]/MyApp[2].zip" MyApp.app)
    (cd "$work/app_src" && zip -q -r "$work/dir[1]/notes1.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/dir[1]/notes[1].zip" readme.txt)
    (cd "$work/app_src" && zip -q -r "$work/dir[1]/foobar.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/dir[1]/foo\\bar.zip" readme.txt)

    # Leading-hyphen basenames (both inside wildcard parent dirs and bare relative names).
    (cd "$work/app_src" && zip -q -r "$work/-dash.zip" MyApp.app)
    (cd "$work/app_src" && zip -q -r "$work/dir[1]/-dashbar.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/dir[1]/-dash\\bar.zip" readme.txt)
    (cd "$work/app_src" && zip -q -r "$work/dir[1]/-dash1.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/dir[1]/-dash[1].zip" readme.txt)

    local -a backends=()
    if command -v zipinfo > /dev/null 2>&1; then
        backends+=("zipinfo")
    fi
    if command -v unzip > /dev/null 2>&1; then
        backends+=("unzip")
    fi

    local backend
    for backend in "${backends[@]}"; do
        # shellcheck disable=SC2016 # The child shell expands its positional arguments.
        run /bin/bash -euo pipefail -c '
            export MOLE_TEST_MODE=1
            source "$1"
            work="$2"
            backend="$3"
            if [[ "$backend" == "zipinfo" ]]; then
                ZIP_LIST_CMD=(zipinfo -1)
            else
                ZIP_LIST_CMD=(unzip -Z -1)
            fi

            expect_zip() {
                local path="$1" want="$2" got="NOT_INSTALLER"
                if is_installer_zip "$path"; then
                    got="INSTALLER"
                fi
                if [[ "$got" != "$want" ]]; then
                    printf "%s %s: want=%s got=%s\n" "$backend" "$path" "$want" "$got" >&2
                    return 1
                fi
            }

            expect_zip "$work/notes[1].zip" NOT_INSTALLER
            expect_zip "$work/notes1.zip" INSTALLER
            expect_zip "$work/neg[!x].zip" NOT_INSTALLER
            expect_zip "$work/a*b?c\d[1].zip" NOT_INSTALLER
            expect_zip "$work/broken[name.zip" NOT_INSTALLER
            expect_zip "$work/MyApp[2].zip" INSTALLER
            expect_zip "$work/a\b.zip" INSTALLER
            expect_zip "$work/plain\b.zip" NOT_INSTALLER
            expect_zip "$work/dir[1]/MyApp.zip" INSTALLER
            expect_zip "$work/dir[1]/MyApp[2].zip" INSTALLER
            expect_zip "$work/dir[1]/notes[1].zip" NOT_INSTALLER
            expect_zip "$work/dir[1]/notes1.zip" INSTALLER
            expect_zip "$work/dir[1]/foo\bar.zip" NOT_INSTALLER
            expect_zip "$work/dir[1]/foobar.zip" INSTALLER
            expect_zip "$work/dir[1]/-dash\bar.zip" NOT_INSTALLER
            expect_zip "$work/dir[1]/-dash[1].zip" NOT_INSTALLER
            (cd -- "$work" && expect_zip "-dash.zip" INSTALLER)
        ' bash "$PROJECT_ROOT/bin/installer.sh" "$work" "$backend"
        [ "$status" -eq 0 ] || { echo "$backend: $output"; return 1; }
    done
}

@test "scan_installers_in_path: does not misclassify wildcard-named personal ZIPs alongside installers" {
    if ! require_zip_support; then
        return 0
    fi

    local work="$BATS_TEST_TMPDIR/scan-glob"
    mkdir -p "$work/app_src/MyApp.app" "$work/plain_src" "$work/scan/dir[1]"
    touch "$work/app_src/MyApp.app/binary" "$work/plain_src/readme.txt"

    (cd "$work/app_src" && zip -q -r "$work/scan/notes1.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/scan/notes[1].zip" readme.txt)
    (cd "$work/app_src" && zip -q -r "$work/scan/MyApp[2].zip" MyApp.app)
    (cd "$work/app_src" && zip -q -r "$work/scan/dir[1]/MyApp.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/scan/dir[1]/notes[1].zip" readme.txt)
    (cd "$work/app_src" && zip -q -r "$work/scan/dir[1]/foobar.zip" MyApp.app)
    (cd "$work/plain_src" && zip -q -r "$work/scan/dir[1]/foo\\bar.zip" readme.txt)

    # shellcheck disable=SC2016 # The child shell expands its positional arguments.
    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        scan_installers_in_path "$2" | tr "\000" "\n" | sort
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$work/scan"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "${#lines[@]}" -eq 4 ] || { echo "$output"; return 1; }
    [[ "$output" == *"$work/scan/notes1.zip"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"$work/scan/MyApp[2].zip"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"$work/scan/dir[1]/MyApp.zip"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"$work/scan/dir[1]/foobar.zip"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"notes[1].zip"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"foo\\bar.zip"* ]] || { echo "$output"; return 1; }
}

@test "is_installer_zip: runs parent-dir cd inside run_with_timeout budget for special paths" {
    local work="$BATS_TEST_TMPDIR/bounded-cd"
    mkdir -p "$work/dir[1]"
    touch "$work/dir[1]/foo\\bar.zip"

    # 1. Even when the parent dir does not exist, run_with_timeout is reached (cd is not run before it).
    # shellcheck disable=SC2016 # The child shell expands its positional arguments.
    run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        trace="$2"
        run_with_timeout() {
            local duration="$1"
            shift
            printf "BOUNDED=%s CMD=%s DIR=%s ARG=%s\n" "$duration" "$1" "$5" "${!#}" > "$trace"
            "$@"
        }
        rc=0
        is_installer_zip "$3/missing[1]/foo\bar.zip" || rc=$?
        [[ $rc -eq 1 ]] || { echo "unexpected rc=$rc"; exit 1; }
        cat "$trace"
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$work/trace.txt" "$work"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CMD=/bin/bash DIR=$work/missing[1] ARG=foo\\bar.zip"* ]] || { echo "$output"; return 1; }

    # 2. A stalled child inside the bounded directory-change wrapper times out under run_with_timeout.
    mole_test_fake_command zipinfo 'exec sleep 30'
    # shellcheck disable=SC2016 # The child shell expands its positional arguments.
    run env MOLE_TIMEOUT_SHORT_QUERY_SEC=1 /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        rc=0
        is_installer_zip "$2" || rc=$?
        mole_rc_timeout "$rc" || { echo "expected timeout, got rc=$rc"; exit 1; }
        [[ $SECONDS -lt 6 ]] || { echo "took too long: ${SECONDS}s"; exit 1; }
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$work/dir[1]/foo\\bar.zip"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_installer_zip: resolves ZIP tool before cd so relative PATH never runs decoy in scan dir" {
    if ! require_zip_support; then
        return 0
    fi

    local work="$BATS_TEST_TMPDIR/decoy-path"
    mkdir -p "$work/plain_src" "$work/app_src/Demo.app/Contents" "$work/dir[1]" "$work/caller-cwd/-" "$work/oldpwd"
    touch "$work/plain_src/readme.txt" "$work/app_src/Demo.app/Contents/Info.plist"
    (cd "$work/plain_src" && zip -q -r "$work/dir[1]/foo\\bar.zip" readme.txt)
    (cd "$work/app_src" && zip -q -r "$work/dir[1]/MyApp\\Installer.zip" Demo.app)

    local decoy
    for decoy in zipinfo unzip; do
        cat > "$work/dir[1]/$decoy" << DECOY
#!/bin/sh
echo "$decoy" > "$work/decoy-ran"
echo "Decoy.app/"
exit 0
DECOY
        chmod +x "$work/dir[1]/$decoy"
    done

    local -a backends=()
    if command -v zipinfo > /dev/null 2>&1; then
        backends+=("zipinfo")
    fi
    if command -v unzip > /dev/null 2>&1; then
        backends+=("unzip")
    fi

    local backend
    for backend in "${backends[@]}"; do
        rm -f "$work/decoy-ran"
        # shellcheck disable=SC2016 # The child shell expands its positional arguments.
        run env PATH=".:$PATH" /bin/bash -euo pipefail -c '
            export MOLE_TEST_MODE=1
            cd -- "$5"
            source "$1"
            if [[ "$4" == "zipinfo" ]]; then
                ZIP_LIST_CMD=(zipinfo -1)
            else
                ZIP_LIST_CMD=(unzip -Z -1)
            fi
            if is_installer_zip "$2"; then
                echo "UNEXPECTED_INSTALLER"
                exit 1
            fi
            if ! is_installer_zip "$3"; then
                echo "MISSED_REAL_INSTALLER"
                exit 1
            fi
            echo "VERIFIED_REAL_TOOL"
        ' bash "$PROJECT_ROOT/bin/installer.sh" "$work/dir[1]/foo\\bar.zip" "$work/dir[1]/MyApp\\Installer.zip" "$backend" "$work/caller-cwd"
        [ "$status" -eq 0 ] || { echo "$backend: $output"; return 1; }
        [[ "$output" == *"VERIFIED_REAL_TOOL"* ]] || { echo "$backend: $output"; return 1; }
        [ ! -e "$work/decoy-ran" ] || { echo "$backend executed decoy: $(cat "$work/decoy-ran")"; return 1; }
    done

    # A relative PATH entry named "-" must resolve to ./- rather than jumping to OLDPWD.
    local real_zipinfo
    real_zipinfo=$(type -P zipinfo 2> /dev/null || type -P unzip)
    ln -sf "$real_zipinfo" "$work/caller-cwd/-/dash-zip-tool"
    # shellcheck disable=SC2016 # The child shell expands its positional arguments.
    run env PATH="-:$PATH" /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        cd -- "$2"
        cd -- "$3"
        source "$1"
        _installer_resolve_cmd_path "dash-zip-tool"
        printf "%s\n" "$_INSTALLER_CMD_PATH_REPLY"
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$work/oldpwd" "$work/caller-cwd"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local expected_dash_dir
    expected_dash_dir=$(cd -P -- "$work/caller-cwd/-" && pwd -P)
    [[ "$output" == "${expected_dash_dir}/dash-zip-tool" ]] || { echo "$output"; return 1; }
}

make_restore_image() {
    # Restore.plist can appear thousands of entries after the first disk image.
    local work="$BATS_TEST_TMPDIR/firmware"
    mkdir -p "$work"
    (
        cd "$work" || exit 1
        touch BuildManifest.plist 123-45678-001.dmg.aea part-{1..55}
        printf 'fixture-manifest' > Restore.plist
        zip -0q - BuildManifest.plist 123-45678-001.dmg.aea part-* Restore.plist > "$1"
    )
}

@test "installer finds downloaded Apple restore images with both manifests beyond the ordinary ZIP limit" {
    require_zip_support || return 0
    local image="$HOME/Downloads/UniversalMac_27.3.1_26C91_Restore.ipsw"
    make_restore_image "$image"
    local ipad="$HOME/Downloads/iPad14,1_18.0_22A000_Restore.IPSW"
    cp "$image" "$ipad"
    mkdir -p "$HOME/Downloads/Archive"
    cp "$image" "$HOME/Downloads/Archive/iPhone17,1_18.0_22A000_Restore.ipsw"
    cp "$image" "$HOME/Downloads/Personal.ipsw"
    cp "$image" "$HOME/Desktop/iPhone17,1_18.0_22A000_Restore.ipsw"
    cp "$image" "$image.download"
    ln -s "$image" "$HOME/Downloads/iPhone17,2_18.0_22A000_Restore.ipsw"
    cp "$image" "$HOME/pinned.ipsw"
    ln "$HOME/pinned.ipsw" "$HOME/Downloads/iPhone17,7_18.0_22A000_Restore.ipsw"
    printf broken > "$HOME/Downloads/iPhone17,3_18.0_22A000_Restore.ipsw"
    # Keep a complete directory but invalidate the CRC of Restore.plist.
    /usr/bin/perl -pe 's/fixture-manifest/damaged-manifest/' "$image" > "$HOME/Downloads/iPhone17,6_18.0_22A000_Restore.ipsw"
    (cd "$BATS_TEST_TMPDIR/firmware" && zip -q - BuildManifest.plist 123-45678-001.dmg.aea) > \
        "$HOME/Downloads/iPhone17,4_18.0_22A000_Restore.ipsw"
    (cd "$BATS_TEST_TMPDIR/firmware" && zip -q - BuildManifest.plist Restore.plist) > \
        "$HOME/Downloads/iPhone17,5_18.0_22A000_Restore.ipsw"

    local backend
    local -a paths=(/usr/bin:/bin:/usr/sbin:/sbin)
    if command -v fd > /dev/null 2>&1; then paths+=("$PATH"); fi
    for backend in "${paths[@]}"; do
        run env PATH="$backend" MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 /bin/bash -euo pipefail -s -- "$PROJECT_ROOT/bin/installer.sh" <<'EOF'
source "$1"
scan_all_installers() {
    scan_installers_in_path "$HOME/Downloads" "$1"
    scan_installers_in_path "$HOME/Desktop" "$1"
}
collect_installers
printf '%s\n' "${INSTALLER_PATHS[@]}"
EOF
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [ "$output" = "$image"$'\n'"$ipad" ] || { echo "$output"; return 1; }
    done
    [ -f "$image" ] && [ -f "$ipad" ]
}

@test "installer keeps a restore image if it becomes busy, changes format or its use cannot be checked" {
    require_zip_support || return 0
    local image="$HOME/Downloads/iPhone17,1_18.0_22A000_Restore.ipsw"
    make_restore_image "$image"
    run env MOLE_DRY_RUN=0 MOLE_TEST_MODE=1 /bin/bash -euo pipefail -s -- "$PROJECT_ROOT/bin/installer.sh" "$image" <<'EOF'
source "$1"
INSTALLER_PATHS=("$2")
INSTALLER_SIZES=("$(installer_file_size_bytes "$2")")
_MOLE_SAFE_REMOVE_FINAL_GUARD=outer_guard
outer_guard() {
    [[ "$scenario" != outer ]] || { touch "$HOME/outer-guard"; return 1; }
}
_installer_restore_image_open() {
    [[ "$1" == "${INSTALLER_PATHS[0]}" ]] || return 2
    probes=$((probes + 1))
    if [[ "$scenario" == outer ]]; then return 1; fi
    if [[ "$scenario" == late && $probes == 1 ]]; then return 1; fi
    if [[ "$scenario" == late ]]; then return 0; fi
    return "$scenario"
}
for scenario in 0 2 124 130 late outer 1; do
    probes=0
    reset_installer_delete_results
    build_installer_delete_plan 0
    rc=0
    execute_installer_delete_plan || rc=$?
    case "$scenario" in
        outer) [[ $rc == "$INSTALLER_EXIT_INCOMPLETE" && -f "$HOME/outer-guard" && -f "$2" ]] || exit 1 ;;
        130) [[ $rc == 130 && -f "$2" ]] || exit 1 ;;
        1) [[ $rc == 0 && ! -e "$2" && $total_deleted == 1 ]] || exit 1 ;;
        *) [[ $rc == "$INSTALLER_EXIT_INCOMPLETE" && -f "$2" && $total_deleted == 0 ]] || exit 1 ;;
    esac
    case "$scenario" in
        0 | late) [[ "${INSTALLER_DELETE_FAILURES[0]}" == *"image in use"* ]] || exit 1 ;;
        2 | 124) [[ "${INSTALLER_DELETE_FAILURES[0]}" == *"could not check image use"* ]] || exit 1 ;;
    esac
done
printf 'personal file' > "$2"
INSTALLER_SIZES=("$(installer_file_size_bytes "$2")")
reset_installer_delete_results
build_installer_delete_plan 0
rc=0
execute_installer_delete_plan || rc=$?
[[ $rc == "$INSTALLER_EXIT_INCOMPLETE" && -f "$2" && $total_deleted == 0 ]] || exit 1
[[ "${INSTALLER_DELETE_FAILURES[0]}" == *"check the download"* ]] || exit 1
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "installer deletes an idle restore image without a password and keeps an open one" {
    require_zip_support || return 0
    local image="$HOME/Downloads/iPhone17,1_18.0_22A000_Restore.ipsw"
    make_restore_image "$image"
    run env MOLE_DRY_RUN=0 MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash -euo pipefail -s -- "$PROJECT_ROOT/bin/installer.sh" "$image" <<'EOF'
source "$1"
INSTALLER_PATHS=("$2")
INSTALLER_SIZES=("$(installer_file_size_bytes "$2")")
attempt() {
    rc=0
    reset_installer_delete_results
    build_installer_delete_plan 0
    execute_installer_delete_plan || rc=$?
}
exec 9< "$2"
attempt
exec 9<&-
[[ $rc == "$INSTALLER_EXIT_INCOMPLETE" && -f "$2" ]] || { echo "open: $rc"; exit 1; }
[[ "${INSTALLER_DELETE_FAILURES[0]}" == *"image in use"* ]] || { echo "${INSTALLER_DELETE_FAILURES[0]}"; exit 1; }
attempt
[[ $rc == 0 && ! -e "$2" && $total_deleted == 1 ]] || { echo "idle: $rc ${INSTALLER_DELETE_FAILURES[*]-}"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

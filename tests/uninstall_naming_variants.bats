#!/usr/bin/env bats

load helpers/common

# Test naming variant detection for find_app_files (Issue #377)

setup_file() {
    mole_test_setup_home naming

    source "$PROJECT_ROOT/lib/core/base.sh"
    source "$PROJECT_ROOT/lib/core/log.sh"
    source "$PROJECT_ROOT/lib/core/app_protection.sh"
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
    find "$HOME" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2> /dev/null || true
    source "$PROJECT_ROOT/lib/core/base.sh"
    source "$PROJECT_ROOT/lib/core/log.sh"
    source "$PROJECT_ROOT/lib/core/app_protection.sh"
}

@test "uninstall name folding skips tr in the C locale and preserves UTF-8 case mapping" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" LC_ALL=C /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
sample=$'ABCDEFGHIJKLMNOPQRSTUVWXYZ-_.%\200\377Z'
expected=$(printf '%s' "$sample" | /usr/bin/tr '[:upper:]' '[:lower:]')
[[ "$(_mole_uninstall_lower "$sample")" == "$expected" ]] || exit 1
# Trace the call because the absolute /usr/bin/tr path bypasses a PATH shim.
(
    set -x
    _mole_uninstall_lower 'ÉCRIVAIN Pro'
) 2> "$HOME/fold.trace"
[[ "$(<"$HOME/fold.trace")" != *"/usr/bin/tr "* ]] || { cat "$HOME/fold.trace"; exit 1; }
printf '\n'
LC_ALL=en_US.UTF-8 _mole_uninstall_lower 'ÉCRIVAIN Pro'
printf '\n'
unset LC_ALL LC_CTYPE
LANG=en_US.UTF-8 _mole_uninstall_lower 'ÉCRIVAIN Pro'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = $'Écrivain pro\nécrivain pro\nécrivain pro' ]
}

@test "find_app_files detects lowercase-hyphen variant (maestro-studio)" {
    mkdir -p "$HOME/.config/maestro-studio"
    echo "test" > "$HOME/.config/maestro-studio/config.json"

    result=$(find_app_files "com.maestro.studio" "Maestro Studio")

    [[ "$result" =~ .config/maestro-studio ]]
}

@test "find_app_files detects no-space variant (MaestroStudio)" {
    mkdir -p "$HOME/Library/Application Support/MaestroStudio"
    echo "test" > "$HOME/Library/Application Support/MaestroStudio/data.db"

    result=$(find_app_files "com.maestro.studio" "Maestro Studio")

    [[ "$result" =~ "Library/Application Support/MaestroStudio" ]]
}

@test "find_app_files detects Maestro Studio auth directory (.mobiledev)" {
    mkdir -p "$HOME/.mobiledev"
    echo "token" > "$HOME/.mobiledev/authtoken"

    result=$(find_app_files "com.maestro.studio" "Maestro Studio")

    [[ "$result" =~ .mobiledev ]]
}

@test "find_app_files extracts base name from version suffix (Zed Nightly -> zed)" {
    mkdir -p "$HOME/.config/zed"
    mkdir -p "$HOME/Library/Application Support/Zed"
    echo "test" > "$HOME/.config/zed/settings.json"
    echo "test" > "$HOME/Library/Application Support/Zed/cache.db"

    # An empty app root, so a Zed installed on the test machine cannot count as a sibling.
    mkdir -p "$HOME/apps"
    result=$(MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$HOME/apps" find_app_files "dev.zed.Zed-Nightly" "Zed Nightly")

    [[ "$result" =~ .config/zed ]] || return 1
    [[ "$result" =~ "Library/Application Support/Zed" ]]
}

@test "find_app_files detects Zed channel variants in HTTPStorages only" {
    mkdir -p "$HOME/Library/HTTPStorages/dev.zed.Zed-Preview"
    mkdir -p "$HOME/Library/Application Support/Firefox/Profiles/default/storage/default/https+++zed.dev"
    echo "test" > "$HOME/Library/HTTPStorages/dev.zed.Zed-Preview/data"
    echo "test" > "$HOME/Library/Application Support/Firefox/Profiles/default/storage/default/https+++zed.dev/data"

    result=$(find_app_files "dev.zed.Zed-Nightly" "Zed Nightly")

    [[ "$result" =~ Library/HTTPStorages/dev\.zed\.Zed-Preview ]] || return 1
    [[ ! "$result" =~ storage/default/https\+\+\+zed\.dev ]]
}

@test "find_app_files detects multiple naming variants simultaneously" {
    mkdir -p "$HOME/.config/maestro-studio"
    mkdir -p "$HOME/.cache/maestro-studio"
    mkdir -p "$HOME/Library/Application Support/MaestroStudio"
    mkdir -p "$HOME/Library/Application Support/Maestro-Studio"
    mkdir -p "$HOME/Library/Preferences"
    mkdir -p "$HOME/Library/Saved Application State/MaestroStudio.savedState"
    mkdir -p "$HOME/.local/share/maestrostudio"

    echo "test" > "$HOME/.config/maestro-studio/config.json"
    echo "test" > "$HOME/.cache/maestro-studio/cache.db"
    echo "test" > "$HOME/Library/Application Support/MaestroStudio/data.db"
    echo "test" > "$HOME/Library/Application Support/Maestro-Studio/prefs.json"
    echo "test" > "$HOME/Library/Preferences/Maestro-Studio.plist"
    echo "test" > "$HOME/.local/share/maestrostudio/cache.db"

    result=$(find_app_files "com.maestro.studio" "Maestro Studio")

    [[ "$result" =~ .config/maestro-studio ]] || return 1
    [[ "$result" =~ .cache/maestro-studio ]] || return 1
    [[ "$result" =~ "Library/Application Support/MaestroStudio" ]] || return 1
    [[ "$result" =~ "Library/Application Support/Maestro-Studio" ]] || return 1
    [[ "$result" =~ Library/Preferences/Maestro-Studio\.plist ]] || return 1
    [[ "$result" =~ Library/Saved\ Application\ State/MaestroStudio\.savedState ]] || return 1
    [[ "$result" =~ .local/share/maestrostudio ]]
}

@test "find_app_files handles multi-word version suffix (Firefox Developer Edition)" {
    mkdir -p "$HOME/.local/share/firefox"
    echo "test" > "$HOME/.local/share/firefox/profiles.ini"

    result=$(find_app_files "org.mozilla.firefoxdeveloperedition" "Firefox Developer Edition")

    [[ "$result" =~ .local/share/firefox ]]
}

@test "find_app_files detects bundle-id-derived extension leftovers" {
    mkdir -p "$HOME/Library/Application Support/FileProvider/com.tencent.xinWeChat.WeChatFileProviderExtension"
    mkdir -p "$HOME/Library/Application Scripts/com.tencent.xinWeChat.WeChatMacShare"
    mkdir -p "$HOME/Library/Application Scripts/5A4RE8SF68.com.tencent.xinWeChat"
    mkdir -p "$HOME/Library/Containers/com.tencent.xinWeChat.WeChatFileProviderExtension"
    mkdir -p "$HOME/Library/Group Containers/5A4RE8SF68.com.tencent.xinWeChat"
    mkdir -p "$HOME/Library/Containers/com.tencent.otherapp.Helper"

    result=$(find_app_files "com.tencent.xinWeChat" "WeChat")

    [[ "$result" =~ Library/Application\ Support/FileProvider/com.tencent.xinWeChat.WeChatFileProviderExtension ]] || return 1
    [[ "$result" =~ Library/Application\ Scripts/com.tencent.xinWeChat.WeChatMacShare ]] || return 1
    [[ "$result" =~ Library/Application\ Scripts/5A4RE8SF68.com.tencent.xinWeChat ]] || return 1
    [[ "$result" =~ Library/Containers/com.tencent.xinWeChat.WeChatFileProviderExtension ]] || return 1
    [[ "$result" =~ Library/Group\ Containers/5A4RE8SF68.com.tencent.xinWeChat ]] || return 1
    [[ ! "$result" =~ Library/Containers/com.tencent.otherapp.Helper ]]
}

@test "find_app_files takes the release-channel data folder named by the bundle id (#2603)" {
    local support="$HOME/Library/Application Support"
    mkdir -p "$support/com.qoder.app.stable" "$support/com.qoder.app.nightly" \
        "$support/com.qoder.application" "$support/com.qoder.app2.stable" \
        "$support/com.qoder.app.ce" "$support/com.qoder.app.stable.backup" \
        "$support/com.qoder.other.stable" "$HOME/Library/Preferences"
    touch "$HOME/Library/Preferences/com.qoder.app.stable.plist"

    result=$(find_app_files "com.qoder.app" "Qoder")

    grep -Fxq -- "$support/com.qoder.app.stable" <<< "$result" || return 1
    grep -Fxq -- "$support/com.qoder.app.nightly" <<< "$result" || return 1
    # A longer id, a suffix that is not a release channel (another product can
    # sit there, as com.jetbrains.intellij.ce does), a copy, another app of the
    # same vendor and preference domains all stay.
    local kept
    for kept in "$support/com.qoder.application" "$support/com.qoder.app2.stable" \
        "$support/com.qoder.app.ce" "$support/com.qoder.app.stable.backup" \
        "$support/com.qoder.other.stable" "$HOME/Library/Preferences/com.qoder.app.stable.plist"; do
        ! grep -Fxq -- "$kept" <<< "$result" || { echo "claimed: $kept"; return 1; }
    done
    # The sibling guard demotes a shared bundle id to unknown; nothing is
    # derived from it then.
    result=$(find_app_files "unknown" "Qoder")
    [[ "$result" != *"com.qoder.app."* ]]
}

@test "find_app_files handles the first derived bundle match under bash 3.2 set -u" {
    mkdir -p "$HOME/Library/Containers/com.example.Widget.Helper"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/base.sh"
source "$PROJECT_ROOT/lib/core/log.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"
find_app_files "com.example.Widget" "Widget"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Library/Containers/com.example.Widget.Helper"* ]] || return 1
    [[ "$output" != *"unbound variable"* ]]
}

@test "find_app_files emits embedded extension leftovers once" {
    local app="$HOME/Applications/Developer.app"
    local widget="$app/Contents/PlugIns/Developer Widget.appex/Contents"
    local app_scripts="$HOME/Library/Application Scripts/developer.apple.wwdc-Release.Developer-Widget"
    local container="$HOME/Library/Containers/developer.apple.wwdc-Release.Developer-Widget"
    mkdir -p "$widget" "$app_scripts" "$container"
    cat > "$widget/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>developer.apple.wwdc-Release.Developer-Widget</string>
</dict></plist>
PLIST

    result=$(
        HOME="$HOME" APP="$app" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
find_app_files "developer.apple.wwdc-Release" "Developer" "$APP"
EOF
    )

    [ "$(printf '%s\n' "$result" | awk -v path="$app_scripts" '$0 == path { count++ } END { print count + 0 }')" -eq 1 ] || return 1
    [ "$(printf '%s\n' "$result" | awk -v path="$container" '$0 == path { count++ } END { print count + 0 }')" -eq 1 ]
}

@test "embedded bundle discovery folds extension case without forking tr" {
    local app="$HOME/Applications/Folding.app"
    local id
    for id in Widget.APPEX Service.Xpc Ignored.Bundle; do
        mkdir -p "$app/Contents/PlugIns/$id/Contents"
        printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.folding.%s</string></dict></plist>\n' \
            "${id%%.*}" > "$app/Contents/PlugIns/$id/Contents/Info.plist"
    done

    run env HOME="$HOME" APP="$app" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
tr() { printf 'tr\n' >> "$HOME/embedded-tr.trace"; command tr "$@"; }
rm -f "$HOME/embedded-tr.trace"
_mole_uninstall_embedded_bundle_ids "$APP" "com.example.folding" | LC_ALL=C sort
[[ ! -e "$HOME/embedded-tr.trace" ]] || echo "tr forked"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"com.example.folding.Widget"* ]] || return 1
    [[ "$output" == *"com.example.folding.Service"* ]] || return 1
    [[ "$output" != *"com.example.folding.Ignored"* ]] || return 1
    [[ "$output" != *"tr forked"* ]]
}

@test "find_app_files takes the app's own helper data and no other embedded app's" {
    local app="$HOME/Applications/Helped.app" id
    for id in com.example.helped.helper com.example.helped.Helper.GPU com.example.helped.other com.other.product; do
        mkdir -p "$app/Contents/Frameworks/$id.app/Contents"
        printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string></dict></plist>\n' \
            "$id" > "$app/Contents/Frameworks/$id.app/Contents/Info.plist"
        mkdir -p "$HOME/Library/Caches/$id" "$HOME/Library/HTTPStorages/$id" "$HOME/darwin/C/$id"
        mkdir -p "$HOME/Library/Preferences"
        : > "$HOME/Library/Preferences/$id.plist"
    done
    # A name alone proves nothing: this helper is not in the bundle.
    mkdir -p "$HOME/Library/Caches/com.example.helped.helper.absent"

    run env HOME="$HOME" APP="$app" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
mole_darwin_user_cache_root() { printf '%s\n' "$HOME/darwin/C"; }
find_app_files "com.example.helped" "Helped" "$APP"
EOF

    [ "$status" -eq 0 ] || return 1
    for id in com.example.helped.helper com.example.helped.Helper.GPU; do
        grep -Fxq "$HOME/Library/Caches/$id" <<< "$output" || return 1
        grep -Fxq "$HOME/Library/HTTPStorages/$id" <<< "$output" || return 1
        grep -Fxq "$HOME/Library/Preferences/$id.plist" <<< "$output" || return 1
        grep -Fxq "$HOME/darwin/C/$id" <<< "$output" || return 1
    done
    [[ "$output" != *"com.example.helped.other"* ]] || return 1
    [[ "$output" != *"com.other.product"* ]] || return 1
    [[ "$output" != *"helper.absent"* ]]
}

@test "find_app_files detects vendor-nested Application Support directories" {
    mkdir -p "$HOME/Library/Application Support/Avid/Sibelius"
    mkdir -p "$HOME/Library/Application Support/OtherVendor/Sibelius"
    echo "test" > "$HOME/Library/Application Support/Avid/Sibelius/settings.db"
    echo "test" > "$HOME/Library/Application Support/OtherVendor/Sibelius/settings.db"

    result=$(find_app_files "com.avid.sibelius" "Sibelius")

    [[ "$result" =~ Library/Application\ Support/Avid/Sibelius ]] || return 1
    [[ ! "$result" =~ Library/Application\ Support/OtherVendor/Sibelius ]]
}

@test "find_app_files leaves a longer-named product's vendor folder alone" {
    local root
    for root in "Application Support" Caches Logs; do
        mkdir -p "$HOME/Library/$root/appsolute/MAMP" "$HOME/Library/$root/appsolute/MAMP PRO" \
            "$HOME/Library/$root/Google/Chrome" "$HOME/Library/$root/Google/Chrome Beta" \
            "$HOME/Library/$root/Google/Chrome-Canary" "$HOME/Library/$root/Google/Chrome_Dev" \
            "$HOME/Library/$root/Google/Chrome.old" "$HOME/Library/$root/Google/Google Chrome 2"
    done

    # Neither sibling app is installed: a removed app's kept data stays too.
    result=$(find_app_files "de.appsolute.MAMP" "MAMP"
        find_app_files "com.google.Chrome" "Google Chrome")

    for root in "Application Support" Caches Logs; do
        grep -Fxq -- "$HOME/Library/$root/appsolute/MAMP" <<< "$result" || return 1
        grep -Fxq -- "$HOME/Library/$root/Google/Chrome" <<< "$result" || return 1
    done
    for root in "MAMP PRO" "Chrome Beta" "Chrome-Canary" "Chrome_Dev" "Chrome.old" "Google Chrome 2"; do
        [[ "$result" != *"/$root"* ]] || { echo "claimed: $root"; return 1; }
    done
}

@test "find_app_files does not match empty app name" {
    mkdir -p "$HOME/Library/Application Support/test"
    mkdir -p "$HOME/Library/Preferences"
    mkdir -p "$HOME/.config" "$HOME/.cache" "$HOME/.local/share"

    result=$(find_app_files "com.test" "" 2> /dev/null || true)

    [[ ! "$result" =~ "Library/Application Support"$ ]] || return 1
    [[ ! "$result" =~ "Library/Preferences"$ ]] || return 1
    [[ ! "$result" =~ "$HOME/."$ ]] || return 1
    [[ ! "$result" =~ ".config"$ ]] || return 1
    [[ ! "$result" =~ ".cache"$ ]] || return 1
    [[ ! "$result" =~ ".local/share"$ ]]
}

# Regression: with an invalid bundle id AND an empty app name, no pattern
# block fires, leaving user_patterns empty. macOS /bin/bash 3.2 under set -u
# treats expanding an empty array as an unbound variable, so the scan must
# use the +-guard idiom instead of crashing.
@test "find_app_files survives empty pattern list under bash 3.2 set -u" {
    run /bin/bash -c "set -u
source '$PROJECT_ROOT/lib/core/base.sh'
source '$PROJECT_ROOT/lib/core/log.sh'
source '$PROJECT_ROOT/lib/core/app_protection.sh'
find_app_files 'invalid_bundle' ''"

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"unbound variable"* ]] || return 1
}

@test "find_app_files detects VS Code stable Application Support folder (#850)" {
    mkdir -p "$HOME/Library/Application Support/Code"
    mkdir -p "$HOME/Library/Application Support/Code - Insiders"
    mkdir -p "$HOME/.vscode"

    result=$(find_app_files "com.microsoft.VSCode" "Visual Studio Code")

    [[ "$result" =~ Library/Application\ Support/Code$'\n' ]] || [[ "$result" == *"Library/Application Support/Code"* ]] || return 1
    [[ "$result" == *"/.vscode"* ]] || return 1
    [[ "$result" != *"Code - Insiders"* ]]
}

@test "find_app_files detects VS Code Insiders Application Support folder (#850)" {
    mkdir -p "$HOME/Library/Application Support/Code"
    mkdir -p "$HOME/Library/Application Support/Code - Insiders"
    mkdir -p "$HOME/.vscode-insiders"

    result=$(find_app_files "com.microsoft.VSCodeInsiders" "Visual Studio Code - Insiders")

    [[ "$result" == *"Library/Application Support/Code - Insiders"* ]] || return 1
    [[ "$result" == *"/.vscode-insiders"* ]] || return 1
    [[ ! "$result" =~ Library/Application\ Support/Code$'\n' ]]
}

@test "find_app_files detects Anki support files but preserves user profile data (#1145)" {
    mkdir -p "$HOME/Library/Application Support/Anki2"
    mkdir -p "$HOME/Library/Application Support/AnkiProgramFiles"

    result=$(find_app_files "net.ankiweb.anki" "Anki")

    [[ "$result" != *"Library/Application Support/Anki2"* ]] || return 1
    [[ "$result" == *"Library/Application Support/AnkiProgramFiles"* ]]
}

@test "find_app_files detects Claude Desktop third-party provider folders" {
    mkdir -p "$HOME/Library/Application Support/Claude-3p/claude-code"
    mkdir -p "$HOME/Library/Logs/Claude-3p"
    mkdir -p "$HOME/.local/share/claude"

    result=$(find_app_files "com.anthropic.claudefordesktop" "Claude")

    [[ "$result" == *"Library/Application Support/Claude-3p"* ]] || return 1
    [[ "$result" == *"Library/Logs/Claude-3p"* ]] || return 1
    [[ "$result" != *".local/share/claude"* ]] || return 1

    other=$(find_app_files "com.example.other" "Other")
    [[ "$other" != *"Claude-3p"* ]] || return 1

    sibling=$(MOLE_UNINSTALL_SIBLING_SURVIVES=1 find_app_files "com.anthropic.claudefordesktop" "Claude")
    [[ "$sibling" != *"Claude-3p"* ]]
}

@test "find_app_files takes the bilibili folders for its exact bundle id only" {
    local support="$HOME/Library/Application Support" logs="$HOME/Library/Logs" id result
    mkdir -p "$support/bilibili" "$support/bilibili-other" "$logs/bilibili" "$logs/bilibili-other"

    result=$(find_app_files "com.bilibili.bilibiliPC" "哔哩哔哩")
    grep -Fxq -- "$support/bilibili" <<< "$result" || return 1
    grep -Fxq -- "$logs/bilibili" <<< "$result" || return 1
    [[ "$result" != *bilibili-other* ]] || return 1

    for id in com.bilibili.live com.bilibili.bilibiliPC.helper com.typcn.bilibili unknown; do
        result=$(find_app_files "$id" "哔哩哔哩")
        [[ "$result" != *"/bilibili"* ]] || { echo "$id took $result"; return 1; }
    done

    result=$(MOLE_UNINSTALL_SIBLING_SURVIVES=1 find_app_files "com.bilibili.bilibiliPC" "哔哩哔哩")
    [[ "$result" != *"/bilibili"* ]] || return 1

    mv "$support/bilibili" "$HOME/elsewhere"
    ln -s "$HOME/elsewhere" "$support/bilibili"
    result=$(find_app_files "com.bilibili.bilibiliPC" "哔哩哔哩")
    [[ "$result" != *"$support/bilibili"* ]] || return 1
}

@test "find_app_files takes each Feishu and Lark build's own data folder and no other build's" {
    local support="$HOME/Library/Application Support" caches="$HOME/Library/Caches" folder result
    for folder in LarkShell LarkInternational LarkShell-ka-acme1 LarkShell-ka-other2 LarkShell-PRIVATE-BOE; do
        mkdir -p "$support/$folder/sdk_storage" "$caches/$folder"
    done
    mkdir -p "$support/com.electron.lark.font_workaround"

    local id name own
    while IFS='|' read -r id name own; do
        result=$(find_app_files "$id" "$name")
        for folder in LarkShell LarkInternational LarkShell-ka-acme1 LarkShell-ka-other2 LarkShell-PRIVATE-BOE; do
            if [[ "$folder" == "$own" ]]; then
                grep -Fxq -- "$support/$folder" <<< "$result" || { echo "$id lost $folder"; return 1; }
                grep -Fxq -- "$caches/$folder" <<< "$result" || { echo "$id lost cache $folder"; return 1; }
            elif grep -Eq -- "/$folder\$" <<< "$result"; then
                echo "$id took $folder"
                return 1
            fi
        done
        if [[ "$own" == LarkShell ]]; then
            grep -Fxq -- "$support/com.electron.lark.font_workaround" <<< "$result" || return 1
        else
            [[ "$result" != *font_workaround* ]] || return 1
        fi
    done << 'EOF'
com.electron.lark|Feishu|LarkShell
com.electron.lark|Lark|LarkShell
com.larksuite.larkApp|Lark|LarkInternational
com.dancesuite.dance.ka.acme1.mac|Acme|LarkShell-ka-acme1
com.dancesuite.dance.ka.acme1.mac.helper|Acme Helper|none
com.dancesuite.dance.ka.*.mac|Acme|none
com.dancesuite.dance.ka.acme1.other2.mac|Acme|none
com.bytedance.macos.feishu|Feishu|none
com.example.feishu|Feishu|none
unknown|Feishu|none
EOF

    result=$(MOLE_UNINSTALL_SIBLING_SURVIVES=1 find_app_files "com.electron.lark" "Feishu")
    [[ "$result" != *LarkShell* ]] || return 1

    rm -rf "$support/LarkShell"
    mkdir -p "$HOME/elsewhere"
    ln -s "$HOME/elsewhere" "$support/LarkShell"
    result=$(find_app_files "com.electron.lark" "Feishu")
    if grep -Fxq -- "$support/LarkShell" <<< "$result"; then return 1; fi
}

@test "find_app_files detects the Antigravity extension directory (#2165)" {
    mkdir -p "$HOME/Library/Caches/antigravity-updater"
    mkdir -p "$HOME/.antigravity"

    result=$(find_app_files "com.google.antigravity" "Antigravity")

    grep -Fxq -- "$HOME/Library/Caches/antigravity-updater" <<< "$result" || return 1
    grep -Fxq -- "$HOME/.antigravity" <<< "$result" || return 1

    other=$(find_app_files "com.example.other" "Other")
    [[ "$other" != *"/.antigravity"* ]] || return 1

    sibling=$(MOLE_UNINSTALL_SIBLING_SURVIVES=1 find_app_files "com.google.antigravity" "Antigravity")
    [[ "$sibling" != *"/.antigravity"* ]]
}

# Independent CLI dotdir protection, issue #993.
# Uninstalling a GUI app named "Claude" / "OpenCode" / etc. must not delete
# the same-named standalone CLI tool's state directory.

@test "find_app_files preserves ~/.claude when uninstalling Claude.app (#993)" {
    mkdir -p "$HOME/.claude/projects"
    mkdir -p "$HOME/Library/Application Support/Claude"
    echo "memory" > "$HOME/.claude/projects/sample"

    result=$(find_app_files "com.anthropic.claudefordesktop" "Claude")

    [[ "$result" == *"Library/Application Support/Claude"* ]] || return 1
    [[ "$result" != *"$HOME/.claude"* ]] || return 1
    [[ "$result" != *"$HOME/.Claude"* ]]
}

@test "find_app_files preserves ~/.local/share/opencode when uninstalling OpenCode.app (#993)" {
    mkdir -p "$HOME/.local/share/opencode/snapshot"
    mkdir -p "$HOME/.config/opencode"
    mkdir -p "$HOME/.opencode"
    mkdir -p "$HOME/Library/Application Support/opencode"

    result=$(find_app_files "ai.opencode.desktop" "opencode")

    [[ "$result" == *"Library/Application Support/opencode"* ]] || return 1
    [[ "$result" != *".local/share/opencode"* ]] || return 1
    [[ "$result" != *".config/opencode"* ]] || return 1
    [[ "$result" != *"$HOME/.opencode"* ]]
}

@test "find_app_files preserves ~/.codex when uninstalling Codex.app (#993)" {
    mkdir -p "$HOME/.codex"
    mkdir -p "$HOME/.config/codex"
    mkdir -p "$HOME/Library/Application Support/Codex"

    result=$(find_app_files "com.openai.codex" "Codex")

    [[ "$result" == *"Library/Application Support/Codex"* ]] || return 1
    [[ "$result" != *"$HOME/.codex"* ]] || return 1
    [[ "$result" != *".config/codex"* ]]
}

@test "find_app_files preserves shared Kiro dotdirs when uninstalling Kiro.app" {
    mkdir -p "$HOME/.kiro/crew"
    mkdir -p "$HOME/.config/kiro"
    mkdir -p "$HOME/.cache/kiro"
    mkdir -p "$HOME/.local/share/kiro"
    mkdir -p "$HOME/Library/Application Support/Kiro"

    result=$(find_app_files "dev.kiro.desktop" "Kiro")

    [[ "$result" == *"Library/Application Support/Kiro"* ]] || return 1
    [[ "$result" != *"$HOME/.kiro"* ]] || return 1
    [[ "$result" != *".config/kiro"* ]] || return 1
    [[ "$result" != *".cache/kiro"* ]] || return 1
    [[ "$result" != *".local/share/kiro"* ]]
}

@test "find_app_files still removes Zed XDG state (independent-CLI list must not over-protect)" {
    # Sanity check that the deny-list does not break legitimate GUI-app XDG
    # cleanup added for #377. Zed is a GUI app that owns ~/.config/zed and
    # ~/.local/share/zed and must still be picked up on uninstall.
    mkdir -p "$HOME/.config/zed"
    mkdir -p "$HOME/.local/share/zed"

    result=$(find_app_files "dev.zed.Zed-Nightly" "Zed Nightly")

    [[ "$result" == *".config/zed"* ]] || [[ "$result" == *".local/share/zed"* ]]
}

@test "find_app_files keeps Raycast v2 data when uninstalling Raycast v1 (#1202)" {
    # Raycast v2 is a separate app (com.raycast-x.macos); the v1 "*raycast*"
    # sweeps must not collect any of its directories.
    mkdir -p "$HOME/Library/Application Support/com.raycast.macos"
    mkdir -p "$HOME/Library/Application Support/com.raycast-x.macos"
    mkdir -p "$HOME/Library/Containers/com.raycast.macos"
    mkdir -p "$HOME/Library/Containers/com.raycast-x.macos"
    mkdir -p "$HOME/Library/Caches/com.raycast.macos"
    mkdir -p "$HOME/Library/Caches/Raycast-X"
    mkdir -p "$HOME/Library/Application Support/Code/User/globalStorage/raycast-x.raycast"

    result=$(find_app_files "com.raycast.macos" "Raycast")

    [[ "$result" == *"Application Support/com.raycast.macos"* ]] || return 1
    [[ "$result" == *"Containers/com.raycast.macos"* ]] || return 1
    [[ "$result" == *"Caches/com.raycast.macos"* ]] || return 1
    [[ "$result" != *"com.raycast-x.macos"* ]] || return 1
    [[ "$result" != *"Caches/Raycast-X"* ]] || return 1
    [[ "$result" != *"raycast-x.raycast"* ]] || return 1
}

@test "find_app_files takes Raycast's folders and leaves Raycast Agents' when uninstalling Raycast" {
    # Both lists come from the Homebrew casks, plus the RaycastAppIntents container.
    local -a own=(
        "Application Scripts/com.raycast.macos.BrowserExtension"
        "Application Scripts/SY64MV22J9.com.raycast.macos.shared"
        "Application Support/.com.raycast.macos.backups"
        "Application Support/com.raycast.macos"
        "Application Support/com.raycast.shared"
        "Caches/com.raycast.macos"
        "Caches/com.raycast.macos.accessibility"
        "Caches/com.raycast.macos.pasteboard"
        "Caches/SentryCrash/Raycast Accessibility"
        "Caches/SentryCrash/Raycast"
        "Containers/com.raycast.macos.BrowserExtension"
        "Containers/com.raycast.macos.RaycastAppIntents"
        "Group Containers/SY64MV22J9.com.raycast.macos.shared"
        "HTTPStorages/com.raycast.macos"
        "Logs/com.raycast.macos"
        "WebKit/com.raycast.macos"
    )
    local -a other=(
        "Application Support/com.raycast.agents"
        "Caches/com.raycast.agents"
        "Caches/com.raycast.agents.updater"
        "Caches/Raycast Agents Updater"
        "Caches/SentryCrash/Raycast Agents Updater"
        "Caches/SentryCrash/Raycast Agents"
        "Logs/com.raycast.agents"
        "WebKit/com.raycast.agents"
    )
    local path
    for path in "${own[@]}" "${other[@]}"; do
        mkdir -p "$HOME/Library/$path"
    done

    result=$(find_app_files "com.raycast.macos" "Raycast")

    for path in "${own[@]}"; do
        grep -Fxq -- "$HOME/Library/$path" <<< "$result" || return 1
    done
    for path in "${other[@]}"; do
        if grep -Fxq -- "$HOME/Library/$path" <<< "$result"; then
            return 1
        fi
    done
}

@test "find_app_system_files leaves Raycast Agents' system folder when uninstalling Raycast" {
    local fake_support="$HOME/system-support"
    mkdir -p "$fake_support/com.raycast.macos" "$fake_support/com.raycast.agents" \
        "$fake_support/Raycast Agents"
    # Redirect the system root, not the find predicates, to match real names.
    _mole_uninstall_materialize_find0() {
        local out="$1" base="$2"
        shift 2
        case "$base" in
            "/Library/Application Support") /usr/bin/find "$fake_support" "$@" > "$out" ;;
            *) : > "$out" ;;
        esac
    }

    result=$(find_app_system_files "com.raycast.macos" "Raycast")

    [[ "$result" == *"/com.raycast.macos"* ]] || return 1
    [[ "$result" != *"com.raycast.agents"* ]] || return 1
    [[ "$result" != *"Raycast Agents"* ]] || return 1
}

@test "find_app_files derives a camel-split data dir from the bundle leaf (AyuGram Desktop)" {
    # tdesktop forks: display name "AyuGram", bundle one.ayugram.AyuGramDesktop,
    # data at "Application Support/AyuGram Desktop". No display-name variant
    # reaches it; the bundle leaf does.
    mkdir -p "$HOME/Library/Application Support/AyuGram Desktop"
    echo "tdata" > "$HOME/Library/Application Support/AyuGram Desktop/settings"

    result=$(find_app_files "one.ayugram.AyuGramDesktop" "AyuGram")

    [[ "$result" =~ "Library/Application Support/AyuGram Desktop" ]] || return 1
}

@test "find_app_files also takes the raw bundle leaf as an exact dir name" {
    mkdir -p "$HOME/Library/Application Support/AyuGramDesktop"
    echo "tdata" > "$HOME/Library/Application Support/AyuGramDesktop/settings"

    result=$(find_app_files "one.ayugram.AyuGramDesktop" "AyuGram")

    [[ "$result" =~ "Library/Application Support/AyuGramDesktop" ]] || return 1
}

@test "bundle-leaf variants need eight characters and a camel transition" {
    # A short or single-word leaf ("app", "desktop", "helper") must derive
    # nothing: exact-path or not, those names collide with unrelated dirs.
    mkdir -p "$HOME/Library/Application Support/app"
    mkdir -p "$HOME/Library/Application Support/desktop"
    mkdir -p "$HOME/Library/Application Support/Whatsapp"

    result=$(find_app_files "com.example.app" "Example")
    [[ "$result" != *"Application Support/app"* ]] || return 1

    result=$(find_app_files "com.example.desktop" "Example")
    [[ "$result" != *"Application Support/desktop"* ]] || return 1

    # 8+ chars but no lower-to-upper transition: no derivation either.
    result=$(find_app_files "com.example.Whatsapp" "Example")
    [[ "$result" != *"Application Support/Whatsapp"* ]] || return 1
}

@test "bundle-leaf variants stay quiet when the leaf equals the display name" {
    # When leaf and display name agree, the ordinary app-name patterns
    # already cover the dir; the derivation must not add anything, and an
    # invalid bundle id must never reach the derivation at all.
    mkdir -p "$HOME/Library/Application Support/CamelCaseApp"

    result=$(find_app_files "com.example.CamelCaseApp" "CamelCaseApp")
    [[ "$result" =~ "Application Support/CamelCaseApp" ]] || return 1

    result=$(find_app_files "unknown" "Other")
    [[ "$result" != *"CamelCaseApp"* ]] || return 1
}

@test "bundle-leaf variants refuse a leaf that does not extend the display name" {
    # Safety review collision classes: a wrapper or fork whose bundle leaf
    # names ANOTHER product must derive nothing, even though the leaf clears
    # every size floor. The dirs exist here, so a miss is a real exclusion.
    mkdir -p "$HOME/Library/Application Support/Google Chrome"
    mkdir -p "$HOME/Library/Application Support/GoogleChrome"
    mkdir -p "$HOME/Library/Application Support/Telegram Desktop"
    mkdir -p "$HOME/Library/Application Support/AddressBook"
    mkdir -p "$HOME/Library/Application Support/AyuGram Desktop"

    result=$(find_app_files "com.wrapper.GoogleChrome" "My Chrome SSB")
    [[ "$result" != *"Google Chrome"* ]] || return 1
    [[ "$result" != *"GoogleChrome"* ]] || return 1

    result=$(find_app_files "org.acmefork.TelegramDesktop" "64Gram")
    [[ "$result" != *"Telegram Desktop"* ]] || return 1

    result=$(find_app_files "com.acme.AddressBook" "Acme Contacts Sync")
    [[ "$result" != *"Application Support/AddressBook"* ]] || return 1

    # Positive control in the same world: the leaf that extends its own
    # display name still derives, so the negatives above are not vacuous.
    result=$(find_app_files "one.ayugram.AyuGramDesktop" "AyuGram")
    [[ "$result" =~ "Application Support/AyuGram Desktop" ]] || return 1
}

@test "find_app_files adds PlayCover's exact per-app files and alias, never PlayChain (#1715)" {
    local root="$HOME/Library/Containers/io.playcover.PlayCover"
    local bundle="$root/Applications/fit.mole.probe.app"
    mkdir -p "$bundle" "$root/App Settings" "$root/Keymapping" "$root/Entitlements" \
        "$root/PlayChain" "$HOME/Applications/PlayCover/Mole Probe.app" \
        "$HOME/Applications/PlayCover/Other.app"
    printf '%s\n' '<plist><dict><key>CFBundleIdentifier</key><string>fit.mole.probe</string></dict></plist>' > "$bundle/Info.plist"
    : > "$bundle/MoleProbe"
    ln -s "$bundle/Info.plist" "$HOME/Applications/PlayCover/Mole Probe.app/Info.plist"
    ln -s "$bundle/MoleProbe" "$HOME/Applications/PlayCover/Mole Probe.app/MoleProbe"
    # Points at the bundle, but holds a real file too: not a PlayCover alias.
    ln -s "$bundle/Info.plist" "$HOME/Applications/PlayCover/Other.app/Info.plist"
    : > "$HOME/Applications/PlayCover/Other.app/Notes.txt"
    local f
    for f in "App Settings/fit.mole.probe.plist" "Keymapping/fit.mole.probe.plist" \
        "Entitlements/fit.mole.probe.plist" "PlayChain/fit.mole.probe" \
        "PlayChain/fit.mole.probe.keyCover" "App Settings/fit.mole.probe.other.plist"; do
        : > "$root/$f"
    done

    mkdir -p "$root/Keymapping/fit.mole.probe" "$root/Keymapping/fit.mole.probex"
    : > "$root/Keymapping/fit.mole.probe/default.plist"
    # Since PlayCover's macOS 27 change the alias holds a copy of Info.plist.
    mkdir -p "$HOME/Applications/PlayCover/Mole Probe Copy.app" "$HOME/Applications/PlayCover/Forged.app"
    cp "$bundle/Info.plist" "$HOME/Applications/PlayCover/Mole Probe Copy.app/Info.plist"
    ln -s "$bundle/MoleProbe" "$HOME/Applications/PlayCover/Mole Probe Copy.app/MoleProbe"
    # A copied plist naming another app is not this bundle's alias.
    printf '%s\n' '<plist><dict><key>CFBundleIdentifier</key><string>fit.mole.other</string></dict></plist>' \
        > "$HOME/Applications/PlayCover/Forged.app/Info.plist"
    ln -s "$bundle/MoleProbe" "$HOME/Applications/PlayCover/Forged.app/MoleProbe"

    result=$(find_app_files "fit.mole.probe" "Mole Probe" "$bundle")

    [[ "$result" == *"$root/Keymapping/fit.mole.probe"$'\n'* || "$result" == *"$root/Keymapping/fit.mole.probe" ]] || return 1
    [[ "$result" != *"fit.mole.probex"* ]] || return 1
    [[ "$result" == *"$HOME/Applications/PlayCover/Mole Probe Copy.app"* ]] || return 1
    [[ "$result" != *"Forged.app"* ]] || return 1
    [[ "$result" == *"$root/App Settings/fit.mole.probe.plist"* ]] || return 1
    [[ "$result" == *"$root/Keymapping/fit.mole.probe.plist"* ]] || return 1
    [[ "$result" == *"$root/Entitlements/fit.mole.probe.plist"* ]] || return 1
    [[ "$result" == *"$HOME/Applications/PlayCover/Mole Probe.app"* ]] || return 1
    [[ "$result" != *"PlayChain"* ]] || return 1
    [[ "$result" != *"fit.mole.probe.other.plist"* ]] || return 1
    [[ "$result" != *"Other.app"* ]] || return 1

    # The same bundle id from any other app path gets none of these.
    result=$(find_app_files "fit.mole.probe" "Mole Probe" "$HOME/Applications/Mole Probe.app")
    [[ "$result" != *"io.playcover.PlayCover"* ]] || return 1
    [[ "$result" != *"Applications/PlayCover"* ]]
}

@test "force_kill_app matches a PlayCover bundle by its executable, not its display name (#1715)" {
    local bundle="$HOME/Library/Containers/io.playcover.PlayCover/Applications/fit.mole.probe.app"
    mkdir -p "$bundle"
    printf '%s\n' '<plist><dict><key>CFBundleIdentifier</key><string>fit.mole.probe</string><key>CFBundleExecutable</key><string>MoleProbe</string></dict></plist>' > "$bundle/Info.plist"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/base.sh"
source "$PROJECT_ROOT/lib/core/log.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"
# force_kill_app silences pgrep, so the stub records its arguments in a file.
pgrep() { echo "PGREP:$*" >> "$HOME/pgrep.log"; return 1; }
force_kill_app "Mole Probe" "$HOME/Library/Containers/io.playcover.PlayCover/Applications/fit.mole.probe.app"
cat "$HOME/pgrep.log"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PGREP:-x MoleProbe"* ]] || return 1
    [[ "$output" != *"PGREP:-x Mole Probe"* ]]
}

@test "find_app_files finds the crash reporter and Darwin cache folders named by the exact bundle id (#1736)" {
    local id="com.example.starry.proplus.8.osx"
    local reporter="$HOME/Library/Caches/com.plausiblelabs.crashreporter.data"
    mkdir -p "$reporter/$id" "$reporter/com.example.other" "$HOME/darwin-cache/C/$id" "$HOME/darwin-cache/C/com.example.other"
    echo x > "$reporter/$id/report"
    echo x > "$HOME/darwin-cache/C/$id/data"
    mole_darwin_user_cache_root() { printf '%s\n' "$HOME/darwin-cache/C"; }

    result=$(find_app_files "$id" "Starry Night")

    [[ "$result" == *"$reporter/$id"* ]] || return 1
    [[ "$result" == *"$HOME/darwin-cache/C/$id"* ]] || return 1
    # Exact id only: a neighbor of the same vendor and the shared roots stay.
    [[ "$result" != *"com.example.other"* ]] || return 1
    [[ "$result" != *"$reporter"$'\n'* ]] || return 1
    [[ "$result" != *"darwin-cache/C"$'\n'* ]] || return 1
}

@test "find_app_files takes only the app's exact Darwin and WebKit directories" {
    local id="app.hatoba.desktop" root helper result
    local -a expected=()
    mole_darwin_user_cache_root() { printf '%s\n' "$HOME/darwin/C"; }
    _mole_darwin_user_temp_dir() { printf '%s/\n' "$HOME/darwin/T"; }
    for root in "$HOME/darwin/C" "$HOME/darwin/T"; do
        expected+=("$root/$id")
        mkdir -p "$root/$id.beta" "$root/com.apple.WebKit.Other+$id"
        for helper in GPU Networking WebContent; do
            expected+=("$root/com.apple.WebKit.$helper+$id")
            mkdir -p "$root/com.apple.WebKit.$helper" "$root/com.apple.WebKit.$helper+$id.beta" \
                "$root/com.apple.WebKit.$helper+app.hatoba.other"
        done
    done
    mkdir -p "${expected[@]}" "$HOME/Documents/$id"
    result=$(find_app_files "$id" Hatoba)
    diff -u <(printf '%s\n' "${expected[@]}" | sort) <(printf '%s\n' "$result" | sort) || return 1

    # A bundle claiming a WebKit service's own id cannot take the shared root.
    result=$(find_app_files com.apple.WebKit.GPU Example)
    [[ -z "$result" ]] || return 1
}

@test "find_app_files skips uncertain Darwin roots and rejects linked or non-directory leaves" {
    local id="app.hatoba.desktop" result rc=0
    mkdir -p "$HOME/darwin/C/$id" "$HOME/darwin/T/$id" "$HOME/other"
    ln -s "$HOME/other" "$HOME/darwin/T/com.apple.WebKit.GPU+$id"
    touch "$HOME/darwin/T/com.apple.WebKit.Networking+$id"
    mole_darwin_user_cache_root() { printf '%s\n' "$HOME/darwin/C"; return 124; }
    _mole_darwin_user_temp_dir() { printf '%s\n' "$HOME/darwin/T"; }
    result=$(find_app_files "$id" Hatoba)
    [[ "$result" == "$HOME/darwin/T/$id" ]] || return 1

    # Failed probes can still have written a path. Never use it or fall back to TMPDIR.
    mole_darwin_user_cache_root() { printf '%s\n' "$HOME/darwin/C"; }
    _mole_darwin_user_temp_dir() { printf '%s\n' "$HOME/darwin/T"; return 1; }
    result=$(TMPDIR="$HOME/darwin/T" find_app_files "$id" Hatoba)
    [[ "$result" == "$HOME/darwin/C/$id" ]] || return 1
    _mole_darwin_user_temp_dir() { return 130; }
    result=$(find_app_files "$id" Hatoba) || rc=$?
    [[ "$rc" == 130 && -z "$result" ]] || return 1
}

@test "find_app_files skips the Darwin cache folder when its root cannot be resolved (#1736)" {
    local id="com.example.starry.proplus.8.osx"
    mkdir -p "$HOME/darwin-cache/C/$id"
    mole_darwin_user_cache_root() { return 1; }

    result=$(find_app_files "$id" "Starry Night")

    [[ "$result" != *"darwin-cache"* ]] || return 1
}

# Mole Mac markingDefaultSelectableData: a family's name-derived folders are
# every installed build's data. The CLI removes everything it lists, so it
# leaves them out of the list while another build of the family is installed.
@test "find_app_files leaves the stable app's base-name folders to it while it is installed" {
    local apps="$HOME/apps"
    mkdir -p "$apps/Zed.app" "$apps/Zed Nightly.app"
    mkdir -p "$HOME/.config/zed" "$HOME/Library/Application Support/Zed" "$HOME/Library/Caches/dev.zed.Zed-Nightly"

    result=$(MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$apps" find_app_files "dev.zed.Zed-Nightly" "Zed Nightly" "$apps/Zed Nightly.app")

    [[ "$result" != *"Application Support/Zed"* ]] || return 1
    [[ "$result" != *".config/zed"* ]] || return 1
    [[ "$result" == *"Caches/dev.zed.Zed-Nightly"* ]]
}

@test "find_app_files leaves the family's name folders to a channel build still installed" {
    local apps="$HOME/apps"
    mkdir -p "$apps/Zed.app" "$apps/Zed Preview.app"
    mkdir -p "$HOME/.config/zed" "$HOME/Library/Application Support/Zed" "$HOME/Library/Caches/dev.zed.Zed" "$HOME/Library/Preferences"
    touch "$HOME/Library/Preferences/Zed.plist"

    result=$(MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$apps" find_app_files "dev.zed.Zed" "Zed" "$apps/Zed.app")

    [[ "$result" != *"Application Support/Zed"* ]] || return 1
    [[ "$result" != *".config/zed"* ]] || return 1
    [[ "$result" != *"Preferences/Zed.plist"* ]] || return 1
    [[ "$result" == *"Caches/dev.zed.Zed"* ]]
}

@test "find_app_files accepts an empty family-filtered result under Bash 3.2 nounset" {
    local apps="$HOME/apps"
    mkdir -p "$apps/Zed.app" "$apps/Zed Nightly.app" "$HOME/Library/Application Support/Zed"

    # shellcheck disable=SC2016 # Expand fixture paths in the Bash 3.2 child.
    run env MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$apps" /bin/bash -u -c '
        source "$PROJECT_ROOT/lib/core/base.sh"
        source "$PROJECT_ROOT/lib/core/log.sh"
        source "$PROJECT_ROOT/lib/core/app_protection.sh"
        find_app_files dev.zed.Zed-Nightly "Zed Nightly" "$HOME/apps/Zed Nightly.app"
    '
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ -d "$HOME/Library/Application Support/Zed" ]
}

@test "find_app_files still takes the family's folders when no other build is installed" {
    local apps="$HOME/apps"
    mkdir -p "$apps/Zed Nightly.app" "$apps/Zedit.app"
    mkdir -p "$HOME/.config/zed" "$HOME/Library/Application Support/Zed"

    result=$(MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$apps" find_app_files "dev.zed.Zed-Nightly" "Zed Nightly" "$apps/Zed Nightly.app")

    [[ "$result" == *"Application Support/Zed"* ]] || return 1
    [[ "$result" == *".config/zed"* ]]
}

_naming_write_bundle_name() {
    mkdir -p "$1/Contents"
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleName</key><string>%s</string></dict></plist>\n' "$2" > "$1/Contents/Info.plist"
}

@test "find_app_files takes a numbered app's folders under its CFBundleName (#2027)" {
    local app="$HOME/apps/Alfred 4.app"
    _naming_write_bundle_name "$app" "Alfred"
    mkdir -p "$HOME/Library/Application Support/Alfred"

    result=$(MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$HOME/apps" find_app_files com.runningwithcrayons.Alfred "Alfred 4" "$app")
    [[ "$result" == *"/Application Support/Alfred"* ]]
}

@test "find_app_files keeps a numbered app's short-name folder without CFBundleName agreeing (#2027)" {
    local app="$HOME/apps/Studio 3.app"
    mkdir -p "$HOME/Library/Application Support/Studio"

    _naming_write_bundle_name "$app" "Studio 3"
    result=$(MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$HOME/apps" find_app_files com.example.studio3 "Studio 3" "$app")
    [[ "$result" != *"/Application Support/Studio"* ]] || return 1

    rm -f "$app/Contents/Info.plist"
    result=$(MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$HOME/apps" find_app_files com.example.studio3 "Studio 3" "$app")
    [[ "$result" != *"/Application Support/Studio"* ]]
}

@test "find_app_files never derives a common word from a numbered app's CFBundleName (#2027)" {
    local app="$HOME/apps/Helper 2.app"
    _naming_write_bundle_name "$app" "Helper"
    mkdir -p "$HOME/Library/Application Support/Helper"

    result=$(MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$HOME/apps" find_app_files com.example.helper2 "Helper 2" "$app")
    [[ "$result" != *"/Application Support/Helper"* ]]
}

@test "find_app_files leaves Alfred's folder to Alfred 5 while it is installed (#2027)" {
    local app="$HOME/apps/Alfred 4.app"
    _naming_write_bundle_name "$app" "Alfred"
    _naming_write_bundle_name "$HOME/apps/Alfred 5.app" "Alfred"
    mkdir -p "$HOME/Library/Application Support/Alfred"

    result=$(MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$HOME/apps" find_app_files com.runningwithcrayons.Alfred4 "Alfred 4" "$app")
    [[ "$result" != *"/Application Support/Alfred"* ]]
}

@test "find_shared_app_paths reaches a localized short name's folder through the bundle product token" {
    local shared="$HOME/Shared"
    mkdir -p "$shared/UURemote" "$shared/UURemote Data" "$shared/UUPlayer" "$shared/Other"

    # Under the C locale Bash counts bytes, and the 8-byte name passed the old
    # gate; the reported failure is a UTF-8 terminal, where it is 4 characters.
    result=$(export LC_ALL=en_US.UTF-8; find_shared_app_paths "com.netease.uuremote" "UU远程" "$shared")

    [[ "$result" == *"/Shared/UURemote"* ]] || return 1
    [[ "$result" != *"UURemote Data"* ]] || return 1
    [[ "$result" != *"UUPlayer"* ]] || return 1
    [[ "$result" != *"Other"* ]]
}

@test "find_shared_app_paths stays silent for a short name whose product token is short or generic" {
    local shared="$HOME/Shared"
    mkdir -p "$shared/Line" "$shared/Browser" "$shared/Helper Data"

    result=$(find_shared_app_paths "jp.naver.line.mac" "LINE" "$shared")
    [[ -z "$result" ]] || return 1
    result=$(find_shared_app_paths "com.thebrowser.Browser" "Arc" "$shared")
    [[ -z "$result" ]] || return 1
    result=$(find_shared_app_paths "com.vendor.helper" "Hlp" "$shared")
    [[ -z "$result" ]]
}

@test "find_shared_app_paths stays silent for a common display name even with a usable product token" {
    local shared="$HOME/Shared"
    mkdir -p "$shared/Audio" "$shared/Projects"

    # The product token only stands in for a short name; a common word such
    # as "Music" must not reach /Users/Shared/Audio through com.vendor.audio.
    result=$(find_shared_app_paths "com.vendor.audio" "Music" "$shared")
    [[ -z "$result" ]] || return 1
    result=$(find_shared_app_paths "com.acme.projects" "Files" "$shared")
    [[ -z "$result" ]]
}

# Folders the toolchain rules collect, one per product.
make_toolchain_leftovers() {
    mkdir -p "$HOME/Library/Application Support/Godot/app_userdata/Example Game" \
        "$HOME/.docker/buildx" "$HOME/.docker/scan" \
        "$HOME/.android/cache" "$HOME/Library/Application Support/Google/AndroidStudio2026.1" \
        "$HOME/Library/Caches/Huawei/DevEcoStudio5.0" \
        "$HOME/Library/Caches/JetBrains/PyCharm2026.2" \
        "$HOME/.mobiledev" "$HOME/Library/Application Support/AnkiProgramFiles" \
        "$HOME/.vscode" "$HOME/Library/Application Support/Code"
}

@test "find_app_files gives toolchain folders to the product's bundle id, never to a name that contains it" {
    make_toolchain_leftovers
    local row
    # Third-party apps whose name carries the product's word, a few of them the
    # product's exact name.
    for row in "org.godots.launcher|Godots" "com.example.launcher|Godot Launcher" \
        "com.example.dockerbar|DockerBar" "com.example.docker|Docker" \
        "com.example.helper|Helper for Android Studio" \
        "com.example.deveco|DevEco Themes" "com.huawei.deveco-device-tool|DevEco Device Tool" \
        "com.example.pycharm|PyCharm" "com.example.jetbrains.tools|PyCharm" \
        "com.example.maestro|My Maestro Studio Runner" "com.example.flashcards|Anki" \
        "com.microsoft.VSCodeExploration|VS Code Exploration"; do
        result=$(find_app_files "${row%%|*}" "${row#*|}")
        [[ -z "$result" ]] || { echo "$row claimed: $result"; return 1; }
    done
}

@test "find_app_files keeps each toolchain product's own leftovers" {
    make_toolchain_leftovers
    local row id name path
    for row in "org.godotengine.godot|Godot|Library/Application Support/Godot" \
        "org.godotengine.godot|Godot_mono|Library/Application Support/Godot" \
        "com.docker.docker|Docker|.docker/buildx" "com.docker.docker|Docker|.docker/scan" \
        "com.google.android.studio|Android Studio|.android/cache" \
        "com.google.android.studio|Android Studio Preview Canary|Library/Application Support/Google/AndroidStudio2026.1" \
        "com.huawei.devecostudio.ds|DevEco-Studio|Library/Caches/Huawei/DevEcoStudio5.0" \
        "com.jetbrains.pycharm|PyCharm|Library/Caches/JetBrains/PyCharm2026.2" \
        "COM.JETBRAINS.PyCharm|PyCharm|Library/Caches/JetBrains/PyCharm2026.2" \
        "com.maestro.studio|Maestro Studio|.mobiledev" "unknown|Maestro Studio|.mobiledev" \
        "net.ankiweb.anki|Anki|Library/Application Support/AnkiProgramFiles" \
        "net.ankiweb.launcher|Anki|Library/Application Support/AnkiProgramFiles" \
        "com.microsoft.VSCode|Visual Studio Code|.vscode"; do
        IFS='|' read -r id name path <<< "$row"
        result=$(find_app_files "$id" "$name")
        grep -Fxq "$HOME/$path" <<< "$result" || { echo "$row missed: $result"; return 1; }
        # Another install of the product still uses the folder. VS Code is not
        # in this set: its rule relies on the batch demoting the shared id.
        [[ "$id" != com.microsoft.* ]] || continue
        result=$(MOLE_UNINSTALL_SIBLING_SURVIVES=1 find_app_files "$id" "$name")
        ! grep -Fxq "$HOME/$path" <<< "$result" || [[ "$path" == "Library/Application Support/$name" ]] || {
            echo "$row taken from the surviving install: $result"
            return 1
        }
    done
}

@test "find_app_files leaves the other VS Code channel's updater cache" {
    # Only paths under the fixture HOME count: the host's own Darwin cache
    # folder for the same id is listed too when the machine has the app.
    mkdir -p "$HOME/Library/Caches/com.microsoft.VSCode" "$HOME/Library/Caches/com.microsoft.VSCode.ShipIt" \
        "$HOME/Library/Caches/com.microsoft.VSCodeInsiders" "$HOME/Library/Caches/com.microsoft.VSCodeInsiders.ShipIt"
    result=$(find_app_files "com.microsoft.VSCode" "Visual Studio Code" | grep "^$HOME/" | sort)
    [ "$result" = "$HOME/Library/Caches/com.microsoft.VSCode
$HOME/Library/Caches/com.microsoft.VSCode.ShipIt" ] || { echo "$result"; return 1; }
    result=$(find_app_files "com.microsoft.VSCodeInsiders" "Visual Studio Code - Insiders" | grep "^$HOME/" | sort)
    [ "$result" = "$HOME/Library/Caches/com.microsoft.VSCodeInsiders
$HOME/Library/Caches/com.microsoft.VSCodeInsiders.ShipIt" ] || { echo "$result"; return 1; }
}

@test "find_app_files takes only Raycast's own VS Code extension storage" {
    local storage="$HOME/Library/Application Support/Code/User/globalStorage"
    mkdir -p "$storage/raycast.raycast" "$storage/tonka3000.raycast" \
        "$storage/acme.raycast-agents" "$storage/jun.vscode-raycast-bridge" "$storage/raycast-x.raycast"
    result=$(find_app_files "com.raycast.macos" "Raycast" | grep "^$HOME/" | sort)
    [ "$result" = "$storage/raycast.raycast
$storage/tonka3000.raycast" ] || { echo "$result"; return 1; }
}

@test "find_app_files never lets a look-alike name claim a sibling product's folders" {
    # shellcheck disable=SC2030 # Bats runs each test in its own subshell.
    export MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$HOME/apps"
    mkdir -p "$HOME/apps"
    local support="$HOME/Library/Application Support"
    mkdir -p "$support/Code" "$support/Code - Insiders" "$support/Cleaner for Xcode" \
        "$support/Xcodes" "$support/Thunderbird" "$support/login" "$support/Logic"

    result=$(find_app_files "com.microsoft.VSCode" "Visual Studio Code")
    [[ "$result" == *"/Application Support/Code"* ]] || return 1
    [[ "$result" != *"Code - Insiders"* ]] || return 1
    result=$(find_app_files "com.microsoft.VSCodeInsiders" "Visual Studio Code - Insiders")
    [[ "$result" == *"Code - Insiders"* ]] || return 1
    [[ "$result" != *"/Application Support/Code"$'\n'* && "$result" != *"/Application Support/Code" ]] || return 1
    result=$(find_app_files "com.apple.dt.Xcode" "Xcode")
    [[ "$result" != *"Cleaner for Xcode"* && "$result" != *"Xcodes"* ]] || return 1
    result=$(find_app_files "org.mozilla.firefox" "Firefox")
    [[ "$result" != *"Thunderbird"* ]] || return 1
    result=$(find_app_files "com.logi.optionsplus" "Logi Options+")
    [[ "$result" != *"login"* && "$result" != *"Logic"* ]]
}

@test "find_app_files takes Xcode's toolchain caches by bundle id, not by a name holding Xcode" {
    local developer="$HOME/Library/Developer"
    mkdir -p "$developer/Xcode/DerivedData" "$developer/CoreSimulator/Caches" "$HOME/.Xcode"

    # A renamed copy keeps Xcode's bundle id.
    local name expected
    for name in "Xcode" "Xcode-beta" "Xcode-16.2"; do
        result=$(find_app_files "com.apple.dt.Xcode" "$name")
        for expected in "$developer/Xcode/DerivedData" "$developer/CoreSimulator/Caches" "$HOME/.Xcode"; do
            grep -Fxq -- "$expected" <<< "$result" || return 1
        done
    done

    # Other apps with Xcode in their name, and an app whose id could not be read.
    local app
    for app in "com.xcodesorg.xcodesapp|Xcodes" "com.github.CopilotForXcode|Copilot for Xcode" "unknown|Xcode"; do
        result=$(find_app_files "${app%|*}" "${app#*|}")
        [[ "$result" != *"$developer/"* && "$result" != *"$HOME/.Xcode"* ]] || {
            echo "$app claimed: $result"
            return 1
        }
    done
}

@test "find_app_system_files leaves the family's system folders to another installed build" {
    [[ -d "/Library/Application Support/Apple" ]] || skip "needs /Library/Application Support/Apple"
    # shellcheck disable=SC2031 # No export from another Bats test reaches this test.
    export MOLE_TEST_MODE=1 MOLE_TEST_APP_FAMILY_ROOT="$HOME/apps"
    mkdir -p "$HOME/apps"

    result=$(find_app_system_files "com.example.apple" "Apple" "/Applications/Apple.app")
    [[ "$result" == *"/Library/Application Support/Apple"* ]] || return 1

    mkdir -p "$HOME/apps/Apple Beta.app"
    result=$(find_app_system_files "com.example.apple" "Apple" "/Applications/Apple.app")
    [[ "$result" != *"/Library/Application Support/Apple"* ]]
}

# Write an app declaring the given SMPrivilegedExecutables labels.
write_helper_app() {
    local app="$1" label
    shift
    mkdir -p "$app/Contents"
    {
        printf '%s' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
        printf '%s' '<key>CFBundleIdentifier</key><string>com.vendor.fanapp</string>'
        printf '%s' '<key>SMPrivilegedExecutables</key><dict>'
        for label in "$@"; do
            printf '<key>%s</key><string>anchor apple generic</string>' "$label"
        done
        printf '%s\n' '</dict></dict></plist>'
    } > "$app/Contents/Info.plist"
}

@test "declared privileged helpers are found when the label matches neither bundle id nor app name" {
    local root="$HOME/library-root" app="$HOME/Fan App.app"
    mkdir -p "$root/LaunchDaemons" "$root/PrivilegedHelperTools"
    : > "$root/LaunchDaemons/com.vendor.XFanHelper.plist"
    : > "$root/PrivilegedHelperTools/com.vendor.XFanHelper"
    # Same vendor, not declared by this app.
    : > "$root/LaunchDaemons/com.vendor.OtherHelper.plist"
    : > "$root/PrivilegedHelperTools/com.vendor.XFanHelper2"
    write_helper_app "$app" com.vendor.XFanHelper com.vendor.NotInstalled

    result=$(_mole_uninstall_declared_helper_files "$app" "$root")
    [[ "$result" == "$root/LaunchDaemons/com.vendor.XFanHelper.plist
$root/PrivilegedHelperTools/com.vendor.XFanHelper" ]] || { echo "$result"; return 1; }
}

@test "declared privileged helpers reject labels that are not plain reverse-DNS names" {
    local root="$HOME/library-root" app="$HOME/Fan App.app"
    mkdir -p "$root/LaunchDaemons" "$root/PrivilegedHelperTools"
    : > "$root/LaunchDaemons/com.other.victim.plist"
    : > "$root/PrivilegedHelperTools/com.other.victim"
    : > "$root/PrivilegedHelperTools/com.apple.victim"
    write_helper_app "$app" '../LaunchDaemons/com.other.victim' '*' 'com.other.*' '' \
        com.apple.victim COM.APPLE.victim

    result=$(_mole_uninstall_declared_helper_files "$app" "$root")
    [[ -z "$result" ]] || { echo "$result"; return 1; }

    # No declaration, no plist and no app path are all an empty, successful answer.
    printf '%s\n' '<plist version="1.0"><dict></dict></plist>' > "$app/Contents/Info.plist"
    result=$(_mole_uninstall_declared_helper_files "$app" "$root") || return 1
    [[ -z "$result" ]] || return 1
    result=$(_mole_uninstall_declared_helper_files "$HOME/Missing.app" "$root") || return 1
    [[ -z "$result" ]] || return 1
    result=$(_mole_uninstall_declared_helper_files "" "$root") || return 1
    [[ -z "$result" ]]
}

# Write a launch job holding the given extra plist XML.
write_launch_job() {
    mkdir -p "${1%/*}"
    printf '%s\n' "<plist version=\"1.0\"><dict><key>Label</key><string>job</string>$2</dict></plist>" > "$1"
}

@test "launch jobs that name only this app as their owner are found under any label" {
    local root="$HOME/library-root" key='<key>AssociatedBundleIdentifiers</key>'
    rm -rf "$root"
    write_launch_job "$root/LaunchAgents/com.vendor.updater.plist" "$key<array><string>com.vendor.XApp</string></array>"
    write_launch_job "$root/LaunchDaemons/vendor-daemon.plist" "$key<string>com.Vendor.xapp</string>"
    write_launch_job "$root/LaunchDaemons/com.vendor.binary.plist" "$key<array><string>com.vendor.XApp</string></array>"
    /usr/bin/plutil -convert binary1 "$root/LaunchDaemons/com.vendor.binary.plist"
    # Another app shares this job, so it is not this app's alone.
    write_launch_job "$root/LaunchAgents/com.vendor.shared.plist" \
        "$key<array><string>com.vendor.XApp</string><string>com.vendor.Suite</string></array>"
    write_launch_job "$root/LaunchAgents/com.vendor.longer.plist" "$key<string>com.vendor.XAppPro</string>"
    # The id appears, but not as the owner.
    write_launch_job "$root/LaunchAgents/com.vendor.mention.plist" "<key>Program</key><string>com.vendor.XApp</string>"
    write_launch_job "$root/LaunchDaemons/com.apple.thing.plist" "$key<string>com.vendor.XApp</string>"
    printf 'com.vendor.XApp but not a plist\n' > "$root/LaunchDaemons/com.vendor.broken.plist"

    result=$(_mole_uninstall_associated_launch_jobs com.vendor.XApp "$root" | sort)
    [[ "$result" == "$root/LaunchAgents/com.vendor.updater.plist
$root/LaunchDaemons/com.vendor.binary.plist
$root/LaunchDaemons/vendor-daemon.plist" ]] || { echo "$result"; return 1; }

    # An unknown id, an unclaimed id and a missing folder are empty, successful answers.
    result=$(_mole_uninstall_associated_launch_jobs unknown "$root") || return 1
    [[ -z "$result" ]] || return 1
    result=$(_mole_uninstall_associated_launch_jobs com.vendor.Nobody "$root") || return 1
    [[ -z "$result" ]] || return 1
    result=$(_mole_uninstall_associated_launch_jobs com.vendor.XApp "$HOME/missing") || return 1
    [[ -z "$result" ]]
}

@test "find_app_system_files reports declared helpers and owned jobs unless the sibling guard demoted the bundle id" {
    # shellcheck disable=SC2329 # Called by find_app_system_files.
    _mole_uninstall_declared_helper_files() { printf '%s\n' "/Library/DECLARED:$1"; }
    # shellcheck disable=SC2329 # Called by find_app_system_files.
    _mole_uninstall_associated_launch_jobs() { printf '%s\n' "/Library/OWNED:$1"; }

    result=$(find_app_system_files "com.vendor.fanapp" "Fan App" "$HOME/Fan App.app")
    [[ "$result" == *"/Library/DECLARED:$HOME/Fan App.app"* ]] || { echo "$result"; return 1; }
    [[ "$result" == *"/Library/OWNED:com.vendor.fanapp"* ]] || { echo "$result"; return 1; }

    result=$(find_app_system_files "unknown" "Fan App" "$HOME/Fan App.app")
    [[ "$result" != *"DECLARED"* && "$result" != *"OWNED"* ]]
}

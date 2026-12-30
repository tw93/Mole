#!/bin/bash
# Whitelist management functionality
# Shows actual files that would be deleted by dry-run

set -euo pipefail

optimize_whitelist_pattern_is_retired() {
    case "$1" in
        dock_refresh | memory_pressure_relief | launch_services_rebuild) return 0 ;;
        *) return 1 ;;
    esac
}

# Get script directory and source dependencies
_MOLE_MANAGE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$_MOLE_MANAGE_DIR/../core/common.sh"
source "$_MOLE_MANAGE_DIR/../ui/menu_simple.sh"
source "$_MOLE_MANAGE_DIR/../optimize/catalog.sh"

# Config file paths
readonly WHITELIST_CONFIG_CLEAN="$HOME/.config/mole/whitelist"
readonly WHITELIST_CONFIG_OPTIMIZE="$HOME/.config/mole/whitelist_optimize"
readonly WHITELIST_CONFIG_OPTIMIZE_LEGACY="$HOME/.config/mole/whitelist_checks"

# Default / safety whitelist patterns defined in lib/core/base.sh:
# - DEFAULT_WHITELIST_PATTERNS
# - SAFETY_WHITELIST_PATTERNS (always merged for clean mode)
# - FINDER_METADATA_SENTINEL (AppleDouble metadata, optional default)
# - DS_STORE_SENTINEL (optional default)

# Save whitelist patterns to config (defaults to "clean" for legacy callers)
save_whitelist_patterns() {
    local mode="clean"
    if [[ $# -gt 0 ]]; then
        case "$1" in
            clean | optimize)
                mode="$1"
                shift
                ;;
        esac
    fi

    local -a patterns
    patterns=("$@")

    local config_file
    local header_text

    if [[ "$mode" == "optimize" ]]; then
        config_file="$WHITELIST_CONFIG_OPTIMIZE"
        header_text="# Mole Optimization Whitelist - These checks will be skipped during optimization"
    else
        config_file="$WHITELIST_CONFIG_CLEAN"
        header_text="# Mole Whitelist - Protected paths won't be deleted\n${WHITELIST_CLEAN_FORMAT_PREFIX}${WHITELIST_CLEAN_FORMAT_VERSION}\n# Saved selections replace optional defaults; built-in safety protections still apply.\n# Add one pattern per line to keep items safe."
    fi

    # An empty file would override clean defaults or hide the legacy optimize
    # list if the first save failed before the rename.
    ensure_user_dir "${config_file%/*}"

    local -a unique_patterns=()
    if [[ ${#patterns[@]} -gt 0 ]]; then
        for pattern in "${patterns[@]}"; do
            # Optimize also accepts path patterns for diagnostic exclusions, so
            # migrate only task IDs that this release explicitly retired.
            if [[ "$mode" == "optimize" ]] && optimize_whitelist_pattern_is_retired "$pattern"; then
                continue
            fi
            local duplicate="false"
            if [[ ${#unique_patterns[@]} -gt 0 ]]; then
                for existing in "${unique_patterns[@]}"; do
                    if patterns_equivalent "$pattern" "$existing"; then
                        duplicate="true"
                        break
                    fi
                done
            fi
            [[ "$duplicate" == "true" ]] && continue
            unique_patterns+=("$pattern")
        done
    fi

    # An existing list replaces the defaults, so truncating it in place and
    # then failing a write (full disk, I/O error) left a partial list that the
    # next run trusted as complete. Write the whole list beside the final file
    # of any dotfile link chain and rename it into place.
    local target tmp_file original_mode
    target=$(mole_resolve_link_chain "$config_file") || return 1
    original_mode=$("$STAT_BSD" -f '%Lp' "$target" 2> /dev/null || true)
    tmp_file=$(mktemp "${target}.XXXXXX") || return 1
    # mktemp creates 0600; keep the mode the list already had.
    if [[ -n "$original_mode" ]]; then
        chmod "$original_mode" "$tmp_file" 2> /dev/null || true
    fi
    # Capture the write status directly instead of `! { ... }` because Bash 3.2
    # drops the negation on a brace-group redirect error, which would proceed to
    # mv and replace the live list with an empty file. Use >| for noclobber.
    local write_rc=0
    {
        echo -e "$header_text" &&
            if [[ ${#unique_patterns[@]} -gt 0 ]]; then
                printf '\n' && printf '%s\n' "${unique_patterns[@]}"
            fi
    } >| "$tmp_file" || write_rc=$?
    if [[ $write_rc -ne 0 ]] || ! mv -f "$tmp_file" "$target"; then
        rm -f "$tmp_file" # SAFE: exact mktemp-created whitelist scratch file
        return 1
    fi
}

# Get all cache items with their patterns
get_all_cache_items() {
    # Format: "display_name|pattern|category"
    # The Gradle build cache row stands for the default ~/.gradle/caches/*
    # protection, so it keeps that exact spelling: a narrower row never matches
    # the default and unchecking it changes nothing (#458). clean_dev_jvm only
    # lists the build-cache-* entries under this root.
    # Every other row follows the same rule: a cleanup must consult that exact
    # path, or ticking the row promises protection it cannot give. Drop a row
    # when its cleanup goes away. The Ollama default stays in
    # DEFAULT_WHITELIST_PATTERNS, which needs no menu row.
    cat << 'EOF'
Apple Mail cache|$HOME/Library/Caches/com.apple.mail/*|system_cache
Gradle build cache (Android Studio, Gradle projects)|$HOME/.gradle/caches/*|ide_cache
Gradle daemon processes cache|$HOME/.gradle/daemon/*|ide_cache
Gradle worker cache|$HOME/.gradle/workers/*|ide_cache
Xcode DerivedData (build outputs, indexes)|$HOME/Library/Developer/Xcode/DerivedData/*|ide_cache
Xcode internal cache files|$HOME/Library/Caches/com.apple.dt.Xcode/*|ide_cache
Xcode device support symbols|$HOME/Library/Developer/Xcode/* DeviceSupport/*/Symbols/System/Library/Caches/*|ide_cache
JetBrains IDEs data (IntelliJ, PyCharm, WebStorm, GoLand)|$HOME/Library/Application Support/JetBrains/*|ide_cache
JetBrains IDEs cache|$HOME/Library/Caches/JetBrains/*|ide_cache
Android Studio cache and indexes|$HOME/Library/Caches/Google/AndroidStudio*/*|ide_cache
Android build cache|$HOME/.android/build-cache/*|ide_cache
VS Code runtime cache|$HOME/Library/Application Support/Code/Cache/*|ide_cache
VS Code extension and update cache|$HOME/Library/Application Support/Code/CachedData/*|ide_cache
VS Code system cache (Cursor, VSCodium)|$HOME/Library/Caches/com.microsoft.VSCode/*|ide_cache
Cursor editor cache|$HOME/Library/Caches/com.todesktop.230313mzl4w4u92/*|ide_cache
LM Studio app cache|$HOME/Library/Caches/com.lmstudio.lmstudio/*|ai_ml_cache
Codex Desktop update staging|$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation|ai_ml_cache
Chrome on-device AI models|$HOME/Library/Application Support/Google/Chrome/OptGuideOnDevice*/*|ai_ml_cache
Chrome optimization guide models|$HOME/Library/Application Support/Google/Chrome/optimization_guide_model_store/*|ai_ml_cache
Bazel build cache|$HOME/.cache/bazel/*|compiler_cache
Rust Cargo registry cache|$HOME/.cargo/registry/cache/*|compiler_cache
Rustup toolchain downloads|$HOME/.rustup/downloads/*|compiler_cache
Turbo monorepo build cache|$HOME/.turbo/*|compiler_cache
Next.js build cache|$HOME/.next/*|compiler_cache
Vite build cache|$HOME/.vite/*|compiler_cache
Parcel bundler cache|$HOME/.parcel-cache/*|compiler_cache
pre-commit hooks cache|$HOME/.cache/pre-commit/*|compiler_cache
Ruff Python linter cache|$HOME/.cache/ruff/*|compiler_cache
MyPy type checker cache|$HOME/.cache/mypy/*|compiler_cache
Pytest test cache|$HOME/.pytest_cache/*|compiler_cache
PyInstaller binary cache|$HOME/Library/Application Support/pyinstaller/bincache*|compiler_cache
Swift Package Manager cache|$HOME/.cache/swift-package-manager/*|compiler_cache
Zig compiler cache|$HOME/.cache/zig/*|compiler_cache
CocoaPods cache (iOS dependencies)|$HOME/Library/Caches/CocoaPods/*|package_manager
npm package cache|$HOME/.npm/_cacache/*|package_manager
pip Python package cache|$HOME/Library/Caches/pip/*|package_manager
uv Python package cache|$HOME/.cache/uv/*|package_manager
tealdeer tldr pages cache|$HOME/Library/Caches/tealdeer/tldr-pages|package_manager
tlrc tldr pages cache|$HOME/Library/Caches/tlrc|package_manager
Homebrew downloaded packages|$HOME/Library/Caches/Homebrew/*|package_manager
Yarn v1 package cache|$HOME/Library/Caches/Yarn/*|package_manager
pnpm package store|$HOME/Library/pnpm/store/*|package_manager
Bun package cache|$HOME/.bun/install/cache/*|package_manager
Composer PHP dependencies cache (legacy)|$HOME/.composer/cache/*|package_manager
Composer PHP dependencies cache|$HOME/Library/Caches/composer/*|package_manager
RubyGems package cache|$HOME/.gem/ruby/*/cache/*.gem|package_manager
RubyGems spec cache|$HOME/.gem/specs/*|package_manager
Conda package metadata/tarball cache|$HOME/.conda/pkgs|package_manager
Anaconda package metadata/tarball cache|$HOME/anaconda3/pkgs|package_manager
Playwright browser binaries|$HOME/Library/Caches/ms-playwright|ai_ml_cache
Camoufox browser binaries|$HOME/Library/Caches/camoufox*|ai_ml_cache
Cypress test runner binaries|$HOME/Library/Caches/Cypress*|ai_ml_cache
Safari web browser cache|$HOME/Library/Caches/com.apple.Safari/*|browser_cache
Chrome browser cache|$HOME/Library/Caches/Google/Chrome/*|browser_cache
Firefox browser cache|$HOME/Library/Caches/Firefox/*|browser_cache
Brave browser cache|$HOME/Library/Caches/BraveSoftware/Brave-Browser/*|browser_cache
Surge proxy cache|$HOME/Library/Caches/com.nssurge.surge-mac/*|network_tools
Surge configuration and data|$HOME/Library/Application Support/com.nssurge.surge-mac/*|network_tools
Docker BuildX cache|$HOME/.docker/buildx/cache/*|container_cache
Docker build cache and dangling images|$HOME/Library/Containers/com.docker.docker/Data|container_cache
Podman container storage temp|$HOME/.local/share/containers/storage/tmp/*|container_cache
Tart OCI/IPSW cache|$HOME/.tart/cache|container_cache
Font cache|$HOME/Library/Caches/com.apple.FontRegistry/*|system_cache
Spotlight metadata cache|$HOME/Library/Caches/com.apple.spotlight/*|system_cache
CloudKit cache|$HOME/Library/Caches/CloudKit/*|system_cache
Trash|$HOME/.Trash|system_cache
iOS/iPadOS device firmware (.ipsw) from iTunes/Finder|$HOME/Library/iTunes/*Software Updates/*.ipsw|system_cache
Apple Configurator 2 device firmware (.ipsw)|$HOME/Library/Group Containers/*.group.com.apple.configurator/**/*.ipsw|system_cache
EOF
    local go_cache_root
    if go_cache_root=$(mole_go_cache_root GOCACHE); then
        printf 'Go build cache|%s/*|compiler_cache\n' "$go_cache_root"
    fi
    if go_cache_root=$(mole_go_cache_root GOMODCACHE); then
        printf 'Go module cache|%s/*|compiler_cache\n' "$go_cache_root"
    fi
    local github_cache_root
    if github_cache_root=$(mole_github_cli_cache_root); then
        printf 'GitHub CLI cache|%s/gh|network_tools\n' "$github_cache_root"
    fi
    local darwin_user_cache
    if darwin_user_cache=$(mole_darwin_user_cache_root); then
        printf 'Clang module cache|%s/clang/*|compiler_cache\n' "$darwin_user_cache"
    fi
    # Finder metadata and .DS_Store are independently optional in format 2.
    echo "Finder metadata|$FINDER_METADATA_SENTINEL|system_cache"
    echo ".DS_Store|$DS_STORE_SENTINEL|system_cache"
}

# Get all optimize items with their patterns
get_optimize_whitelist_items() {
    # Format: "display_name|pattern|category"
    local index
    for ((index = 0; index < ${#MOLE_OPTIMIZE_ACTIONS[@]}; index++)); do
        printf '%s|%s|optimize_task\n' \
            "${MOLE_OPTIMIZE_WHITELIST_NAMES[$index]}" \
            "${MOLE_OPTIMIZE_ACTIONS[$index]}"
    done
}

patterns_equivalent() {
    local first="${1/#~/$HOME}"
    local second="${2/#~/$HOME}"

    # Only exact string match, no glob expansion
    [[ "$first" == "$second" ]] && return 0
    return 1
}

load_whitelist() {
    local mode="${1:-clean}"
    local -a patterns=()
    local config_file
    local legacy_file=""

    if [[ "$mode" == "optimize" ]]; then
        config_file="$WHITELIST_CONFIG_OPTIMIZE"
        legacy_file="$WHITELIST_CONFIG_OPTIMIZE_LEGACY"
    else
        config_file="$WHITELIST_CONFIG_CLEAN"
    fi

    local using_legacy="false" config_state=0 unreadable_label="whitelist"
    [[ "$mode" != "optimize" ]] || unreadable_label="optimize whitelist"
    mole_whitelist_file_state "$config_file" "$unreadable_label" || config_state=$?
    [[ $config_state -ne 2 ]] || return 1
    if [[ $config_state -eq 1 && -n "$legacy_file" ]]; then
        config_state=0
        mole_whitelist_file_state "$legacy_file" "$unreadable_label" || config_state=$?
        [[ $config_state -ne 2 ]] || return 1
        if [[ $config_state -eq 0 ]]; then
            config_file="$legacy_file"
            using_legacy="true"
        fi
    fi

    local format_version=0
    if [[ $config_state -eq 0 ]]; then
        local detected
        while IFS= read -r line || [[ -n "$line" ]]; do
            # shellcheck disable=SC2295
            line="${line#"${line%%[![:space:]]*}"}"
            # shellcheck disable=SC2295
            line="${line%"${line##*[![:space:]]}"}"
            if [[ -z "$line" || "$line" =~ ^# ]]; then
                if [[ "$mode" == "clean" ]]; then
                    detected=$(mole_whitelist_format_from_comment "$line")
                    [[ -n "$detected" ]] && format_version="$detected"
                fi
                continue
            fi
            [[ "$mode" != "clean" ]] || mole_whitelist_drop_size_note line "$line"
            patterns+=("$line")
        done < "$config_file"
    else
        # bash 3.2 (default on macOS) raises "unbound variable" under set -u
        # when expanding "${arr[@]}" on an empty array, so gate each branch
        # on the array length. patterns stays the local empty default when a
        # default list is empty, which the downstream dedupe loop handles.
        if [[ "$mode" == "clean" ]]; then
            if [[ ${#DEFAULT_WHITELIST_PATTERNS[@]} -gt 0 ]]; then
                patterns=("${DEFAULT_WHITELIST_PATTERNS[@]}")
            fi
        elif [[ "$mode" == "optimize" ]]; then
            if [[ ${#DEFAULT_OPTIMIZE_WHITELIST_PATTERNS[@]} -gt 0 ]]; then
                patterns=("${DEFAULT_OPTIMIZE_WHITELIST_PATTERNS[@]}")
            fi
        fi
    fi

    if [[ ${#patterns[@]} -gt 0 ]]; then
        local -a unique_patterns=()
        for pattern in "${patterns[@]}"; do
            # Preserve custom diagnostic path patterns; only explicit retired
            # task IDs are migrated away.
            if [[ "$mode" == "optimize" ]] && optimize_whitelist_pattern_is_retired "$pattern"; then
                continue
            fi
            # The menu saved the Gradle build cache row as build-cache-*/*
            # after #845. Read that line as the row so it shows checked and
            # unchecking clears it; keeping it saves the wider default instead.
            if [[ "$mode" == "clean" ]] && patterns_equivalent "$pattern" "$HOME/.gradle/caches/build-cache-*/*"; then
                pattern="$HOME/.gradle/caches/*"
            fi
            # The menu saved the Xcode device support symbols row as iOS-only
            # before all DeviceSupport platforms were covered. Read that line as
            # the row so it shows checked and unchecking clears it; keeping it
            # saves the wider pattern instead.
            if [[ "$mode" == "clean" ]] && patterns_equivalent "$pattern" "$HOME/Library/Developer/Xcode/iOS DeviceSupport/*/Symbols/System/Library/Caches/*"; then
                pattern="$HOME/Library/Developer/Xcode/* DeviceSupport/*/Symbols/System/Library/Caches/*"
            fi
            # Playwright browser binaries used to be saved as ms-playwright*,
            # which also matched ms-playwright-mcp and hid its cache leaves
            # (#2199). Narrow the legacy row to the exact binaries folder.
            if [[ "$mode" == "clean" ]] && patterns_equivalent "$pattern" "$HOME/Library/Caches/ms-playwright*"; then
                pattern="$HOME/Library/Caches/ms-playwright"
            fi
            local duplicate="false"
            if [[ ${#unique_patterns[@]} -gt 0 ]]; then
                for existing in "${unique_patterns[@]}"; do
                    if patterns_equivalent "$pattern" "$existing"; then
                        duplicate="true"
                        break
                    fi
                done
            fi
            [[ "$duplicate" == "true" ]] && continue
            unique_patterns+=("$pattern")
        done
        if [[ ${#unique_patterns[@]} -gt 0 ]]; then
            CURRENT_WHITELIST_PATTERNS=("${unique_patterns[@]}")
            # is_path_whitelisted compares expanded paths, as the clean loader
            # in lib/core/base.sh provides; CURRENT_ keeps the saved spelling.
            WHITELIST_PATTERNS=()
            for pattern in "${unique_patterns[@]}"; do
                WHITELIST_PATTERNS+=("${pattern/#\~/$HOME}")
            done
        else
            CURRENT_WHITELIST_PATTERNS=()
            WHITELIST_PATTERNS=()
        fi

        # Migrate legacy optimize config to the new path automatically
        if [[ "$mode" == "optimize" && "$using_legacy" == "true" && "$config_file" != "$WHITELIST_CONFIG_OPTIMIZE" ]]; then
            if [[ ${#CURRENT_WHITELIST_PATTERNS[@]} -gt 0 ]]; then
                save_whitelist_patterns "$mode" "${CURRENT_WHITELIST_PATTERNS[@]}"
            else
                save_whitelist_patterns "$mode"
            fi
        fi
    else
        CURRENT_WHITELIST_PATTERNS=()
        WHITELIST_PATTERNS=()
    fi

    # Hard safety defaults always reach existing clean whitelist files (#1396).
    # Pre-split files also keep .DS_Store protection (#2214).
    if [[ "$mode" == "clean" ]]; then
        migrate_pre_split_ds_store_whitelist "$format_version"
        ensure_safety_whitelist_patterns
    fi
}

is_whitelisted() {
    local pattern="$1"
    local check_pattern="${pattern/#\~/$HOME}"

    if [[ ${#CURRENT_WHITELIST_PATTERNS[@]} -eq 0 ]]; then
        return 1
    fi

    for existing in "${CURRENT_WHITELIST_PATTERNS[@]}"; do
        local existing_expanded="${existing/#\~/$HOME}"
        # Only use exact string match to prevent glob expansion security issues
        if [[ "$check_pattern" == "$existing_expanded" ]]; then
            return 0
        fi
    done
    return 1
}

manage_whitelist() {
    local mode="${1:-clean}"
    manage_whitelist_categories "$mode"
}

manage_whitelist_categories() {
    local mode="$1"

    # Load currently enabled patterns from both sources. An unreadable file
    # stops here: saving the menu would replace what the user wrote.
    load_whitelist "$mode" || return 1

    # Build cache items list
    local -a cache_items=()
    local -a cache_patterns=()
    local -a menu_options=()
    local index=0

    # Choose source based on mode
    local items_source
    local menu_title
    local active_config_file

    if [[ "$mode" == "optimize" ]]; then
        items_source=$(get_optimize_whitelist_items)
        active_config_file="$WHITELIST_CONFIG_OPTIMIZE"
        local display_config
        display_config=$(mole_tilde_path "$active_config_file")
        menu_title="Whitelist Manager, Select optimize tasks to ignore
${GRAY}Edit: ${display_config}${NC}"
    else
        items_source=$(get_all_cache_items)
        active_config_file="$WHITELIST_CONFIG_CLEAN"
        local display_config
        display_config=$(mole_tilde_path "$active_config_file")
        # Naming the file was not enough: users read the category list as the
        # whole feature and did not know the file also takes arbitrary paths,
        # so a cache Mole cleans but does not list looked unprotectable
        # (discussion #1436). Say what the file accepts, not just where it is.
        menu_title="Whitelist Manager, Select caches to protect
${GRAY}Edit: ${display_config}, any path added there is protected too${NC}"
    fi

    while IFS='|' read -r display_name pattern _; do
        # Expand $HOME in pattern
        pattern="${pattern/\$HOME/$HOME}"

        cache_items+=("$display_name")
        cache_patterns+=("$pattern")
        menu_options+=("$display_name")

        index=$((index + 1))
    done <<< "$items_source"

    # Identify custom patterns (not in predefined list).
    #
    # Hard-safety entries have no inventory row on purpose: they are not
    # opt-in protections the user picks from a menu. Without this check they
    # fall through to custom_patterns, which both mislabels them as
    # user-added and writes them into the saved file as if the user had chosen
    # them, so a mandatory rule becomes an editable one on first save.
    local -a custom_patterns=()
    if [[ ${#CURRENT_WHITELIST_PATTERNS[@]} -gt 0 ]]; then
        for current_pattern in "${CURRENT_WHITELIST_PATTERNS[@]}"; do
            local is_predefined=false
            for predefined_pattern in "${cache_patterns[@]}"; do
                if patterns_equivalent "$current_pattern" "$predefined_pattern"; then
                    is_predefined=true
                    break
                fi
            done
            if [[ "$is_predefined" == "false" && ${#SAFETY_WHITELIST_PATTERNS[@]} -gt 0 ]]; then
                local safety_pattern
                for safety_pattern in "${SAFETY_WHITELIST_PATTERNS[@]}"; do
                    if patterns_equivalent "$current_pattern" "$safety_pattern"; then
                        is_predefined=true
                        break
                    fi
                done
            fi
            if [[ "$is_predefined" == "false" ]]; then
                custom_patterns+=("$current_pattern")
            fi
        done
    fi

    # Prioritize already-selected items to appear first
    local -a selected_cache_items=()
    local -a selected_cache_patterns=()
    local -a selected_menu_options=()
    local -a remaining_cache_items=()
    local -a remaining_cache_patterns=()
    local -a remaining_menu_options=()

    for ((i = 0; i < ${#cache_patterns[@]}; i++)); do
        if is_whitelisted "${cache_patterns[i]}"; then
            selected_cache_items+=("${cache_items[i]}")
            selected_cache_patterns+=("${cache_patterns[i]}")
            selected_menu_options+=("${menu_options[i]}")
        else
            remaining_cache_items+=("${cache_items[i]}")
            remaining_cache_patterns+=("${cache_patterns[i]}")
            remaining_menu_options+=("${menu_options[i]}")
        fi
    done

    cache_items=()
    cache_patterns=()
    menu_options=()
    if [[ ${#selected_cache_items[@]} -gt 0 ]]; then
        cache_items=("${selected_cache_items[@]}")
        cache_patterns=("${selected_cache_patterns[@]}")
        menu_options=("${selected_menu_options[@]}")
    fi
    if [[ ${#remaining_cache_items[@]} -gt 0 ]]; then
        cache_items+=("${remaining_cache_items[@]}")
        cache_patterns+=("${remaining_cache_patterns[@]}")
        menu_options+=("${remaining_menu_options[@]}")
    fi

    if [[ ${#selected_cache_patterns[@]} -gt 0 ]]; then
        local -a preselected_indices=()
        for ((i = 0; i < ${#selected_cache_patterns[@]}; i++)); do
            preselected_indices+=("$i")
        done
        local IFS=','
        export MOLE_PRESELECTED_INDICES="${preselected_indices[*]}"
    else
        unset MOLE_PRESELECTED_INDICES
    fi

    MOLE_SELECTION_RESULT=""
    local exit_code=0
    paginated_multi_select "$menu_title" "${menu_options[@]}" || exit_code=$?
    unset MOLE_PRESELECTED_INDICES

    if [[ $exit_code -ne 0 ]]; then
        echo -e "${GRAY}Cancelled, no changes saved${NC}"
        return 0
    fi

    # Convert selected indices to patterns
    local -a selected_patterns=()
    if [[ -n "$MOLE_SELECTION_RESULT" ]]; then
        local -a selected_indices
        IFS=',' read -ra selected_indices <<< "$MOLE_SELECTION_RESULT"
        for idx in "${selected_indices[@]}"; do
            if [[ $idx -ge 0 && $idx -lt ${#cache_patterns[@]} ]]; then
                local pattern="${cache_patterns[$idx]}"
                # Convert back to portable format with ~
                pattern=$(mole_tilde_path "$pattern")
                selected_patterns+=("$pattern")
            fi
        done
    fi

    # Merge custom patterns with selected patterns
    local -a all_patterns=()
    if [[ ${#selected_patterns[@]} -gt 0 ]]; then
        all_patterns=("${selected_patterns[@]}")
    fi
    if [[ ${#custom_patterns[@]} -gt 0 ]]; then
        for custom_pattern in "${custom_patterns[@]}"; do
            all_patterns+=("$custom_pattern")
        done
    fi

    # Save to whitelist config (bash 3.2 + set -u safe)
    if [[ ${#all_patterns[@]} -gt 0 ]]; then
        save_whitelist_patterns "$mode" "${all_patterns[@]}"
    else
        save_whitelist_patterns "$mode"
    fi

    local total_protected=$((${#selected_patterns[@]} + ${#custom_patterns[@]}))
    local -a summary_lines=()
    summary_lines+=("Whitelist Updated")
    if [[ ${#custom_patterns[@]} -gt 0 ]]; then
        summary_lines+=("Protected ${#selected_patterns[@]} predefined + ${#custom_patterns[@]} custom patterns")
    else
        summary_lines+=("Protected ${total_protected} caches")
    fi
    local display_config
    display_config=$(mole_tilde_path "$active_config_file")
    summary_lines+=("Config: ${GRAY}${display_config}${NC}")

    print_summary_block "${summary_lines[@]}"
    printf '\n'
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    manage_whitelist
fi

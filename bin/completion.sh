#!/bin/bash
set -euo pipefail

# User state and installed tools must never run with inherited root privileges.
# Individual maintenance operations request administrator access themselves.
if [[ "$EUID" -eq 0 ]]; then
    printf '%s\n' 'Run Mole without sudo; it requests administrator access when needed.' >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Every new shell prints one of these scripts, and printing needs none of the core.
case "${MO_DEBUG:-0}:$#:${1:-}" in
    0:1:bash | 0:1:zsh | 0:1:fish) ;;
    *) source "$ROOT_DIR/lib/core/common.sh" ;;
esac
source "$ROOT_DIR/lib/core/commands.sh"

command_names=()
for entry in "${MOLE_COMMANDS[@]}"; do
    command_names+=("${entry%%:*}")
done
command_words="${command_names[*]}"
clean_option_words="--dry-run -n --external --whitelist --debug --help -h"
analyze_option_words="--json --help -h"
history_option_words="--json --limit --help -h"
purge_option_words="--paths --dry-run -n --yes --include-empty --debug --help -h"
ai_option_words="scan clean ram discover mcp --tier --apps --dry-run -n --yes -y --quit-locked --kill-zombies --min-size --deep --json --help -h"

emit_zsh_subcommands() {
    for entry in "${MOLE_COMMANDS[@]}"; do
        printf "        '%s:%s'\n" "${entry%%:*}" "${entry#*:}"
    done
}

emit_fish_completions() {
    local cmd="$1"
    for entry in "${MOLE_COMMANDS[@]}"; do
        local name="${entry%%:*}"
        local desc="${entry#*:}"
        printf 'complete -f -c %s -n "__fish_mole_no_subcommand" -a %s -d "%s"\n' "$cmd" "$name" "$desc"
    done

    printf '\n'
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from clean" -l dry-run -s n -d "Preview cleanup without making changes"\n' "$cmd"
    printf 'complete -c %s -n "__fish_seen_subcommand_from clean" -l external -r -a "(__fish_complete_directories)" -d "Clean OS metadata from an external volume"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from clean" -l whitelist -d "Manage protected paths"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from clean" -l debug -d "Show detailed logs"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from clean" -l help -s h -d "Show help"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from analyze analyse" -l json -d "Output analysis as JSON"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from analyze analyse" -l help -s h -d "Show help"\n' "$cmd"
    printf 'complete -c %s -n "__fish_seen_subcommand_from analyze analyse; and not __fish_seen_argument -l json -l help -s h" -a "(__fish_complete_directories)" -d "Path to analyze"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from history" -l json -d "Output history as JSON"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from history" -l limit -r -d "Limit recent entries"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from history" -l help -s h -d "Show help"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l paths -d "Edit custom scan directories"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l dry-run -s n -d "Preview purge actions without making changes"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l include-empty -d "Show zero-size project artifact directories"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l yes -d "Confirm unattended cleanup of eligible artifacts"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l debug -d "Show detailed logs"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l help -s h -d "Show help"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -a "scan clean ram discover mcp" -d "AI cleaner subcommand"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l tier -r -d "Safety tiers (1, 2, 3)"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l apps -r -d "Comma-separated AI app IDs"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l dry-run -s n -d "Preview AI cleanup without making changes"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l yes -s y -d "Confirm non-interactive cleanup"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l quit-locked -d "Quit locked non-ancestor apps before cleaning"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l kill-zombies -d "Stop verified zombie AI processes"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l min-size -r -d "Minimum folder size for discover"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l deep -d "Include deeper inspection details"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l json -d "Output machine-readable JSON"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from ai" -l help -s h -d "Show help"\n' "$cmd"
    printf '\n'
    local shell_name
    for shell_name in bash zsh fish; do
        printf 'complete -f -c %s -n "__fish_seen_subcommand_from completion; and not __fish_seen_subcommand_from bash zsh fish" -a %s -d "generate %s completion"\n' \
            "$cmd" "$shell_name" "$shell_name"
    done
}

# One literal fish word; a plain path stays as it is.
fish_quote() {
    case "$1" in
        *[!A-Za-z0-9_@%+=:,./-]*) printf '%s' "$1" | sed -e "s/[\\']/\\\\&/g" -e "1s/^/'/" -e "\$s/\$/'/" ;;
        *) printf '%s' "$1" ;;
    esac
}

# A dotfile chain is followed to its final file; a broken link or a cycle
# leaves the config untouched and says what to fix.
_completion_rc_target() {
    mole_resolve_link_chain "$1" && return 0
    log_error "Could not follow the shell config link $1, so it was left unchanged. Fix or remove that link, then rerun mo completion"
    return 1
}

# Rewrite the resolved config $1 without Mole's completion lines. grep exits 1
# when no line is left, which is still a complete copy; any higher status means
# the copy is short (a full disk, for one), so the config is left as it was.
_completion_strip_mole_lines() {
    local target="$1" original_mode="" temp_file="" grep_rc=0
    original_mode="$("$STAT_BSD" -f '%Mp%Lp' "$target" 2> /dev/null || true)"
    # Beside the target, so the final mv is a rename within one file system.
    temp_file="$(mktemp "${target%/*}/.mole-completion.XXXXXX")" || {
        log_error "Could not create a temporary file, so $target was left unchanged"
        return 1
    }
    # >| because mktemp already created the file and noclobber may be set.
    grep -Ev "$MOLE_COMPLETION_LINE_PATTERN" "$target" >| "$temp_file" || grep_rc=$?
    # A redirect that cannot open the file also returns 1, like a grep that
    # kept no line, so 1 only counts when the target has nothing else to keep.
    if [[ $grep_rc -eq 1 ]] && grep -Eqv "$MOLE_COMPLETION_LINE_PATTERN" "$target"; then
        grep_rc=2
    fi
    if [[ $grep_rc -gt 1 ]]; then
        rm -f "$temp_file" || true # SAFE: exact mktemp-created scratch file
        log_error "Could not rewrite $target, so it was left unchanged"
        return 1
    fi
    if ! mv "$temp_file" "$target"; then
        rm -f "$temp_file" || true # SAFE: exact mktemp-created scratch file
        log_error "Could not replace $target, so it was left unchanged"
        return 1
    fi
    if [[ -n "$original_mode" ]]; then
        chmod "$original_mode" "$target" 2> /dev/null || true
    fi
}

remove_stale_completion_entries() {
    local config_file="$1"
    local success_message="$2"

    if [[ ! -f "$config_file" ]] || ! grep -Eq "$MOLE_COMPLETION_LINE_PATTERN" "$config_file" 2> /dev/null; then
        return 1
    fi

    local target
    target="$(_completion_rc_target "$config_file")" || return 1
    _completion_strip_mole_lines "$target" || return 1
    [[ -n "$success_message" ]] && echo -e "${GREEN}${ICON_SUCCESS}${NC} $success_message"
    return 0
}

if [[ $# -gt 0 ]]; then
    normalized_args=()
    while [[ $# -gt 0 ]]; do
        arg="$1"
        shift
        case "$arg" in
            --)
                case "${#normalized_args[@]}:$#:${1:-}" in
                    0:1:bash | 0:1:zsh | 0:1:fish) normalized_args+=("$1") ;;
                    1:0:) ;;
                    *)
                        printf '%s\n' 'Usage: mo completion [--dry-run] [bash|zsh|fish]' >&2
                        exit 1
                        ;;
                esac
                break
                ;;
            "--dry-run" | "-n")
                export MOLE_DRY_RUN=1
                ;;
            *)
                normalized_args+=("$arg")
                ;;
        esac
    done
    if [[ ${#normalized_args[@]} -gt 0 ]]; then
        set -- "${normalized_args[@]}"
    else
        set --
    fi
fi

# Auto-install mode when run without arguments
if [[ $# -eq 0 ]]; then
    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        echo -e "${YELLOW}${ICON_DRY_RUN} DRY RUN MODE${NC}, shell config files will not be modified"
        echo ""
    fi

    # Detect current shell
    current_shell="${SHELL##*/}"
    if [[ -z "$current_shell" ]]; then
        current_shell="$(ps -p "$PPID" -o comm= 2> /dev/null | awk '{print $1}')"
    fi

    completion_name=""
    if command -v mole > /dev/null 2>&1; then
        completion_name="mole"
    elif command -v mo > /dev/null 2>&1; then
        completion_name="mo"
    fi

    # Fish uses a separate install path: write to ~/.config/fish/completions/ so
    # both `mole` and `mo` load completions independently on terminal startup.
    if [[ "$current_shell" == "fish" ]]; then
        fish_dir="${HOME}/.config/fish/completions"
        mole_file="${fish_dir}/mole.fish"
        mo_file="${fish_dir}/mo.fish"
        config_fish="${HOME}/.config/fish/config.fish"

        if [[ -z "$completion_name" ]]; then
            # Clean up any stale config.fish entries even when mole is not in PATH
            if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
                remove_stale_completion_entries "$config_fish" "Removed stale completion entries from config.fish" || true
            fi
            log_error "mole not found in PATH, install Mole before enabling completion"
            exit 1
        fi

        if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
            echo -e "${GRAY}${ICON_REVIEW} [DRY RUN] Would write Fish completions to:${NC}"
            echo "  $mole_file"
            echo "  $mo_file"
            echo ""
            echo -e "${GREEN}${ICON_SUCCESS}${NC} Dry run complete, no changes made"
            exit 0
        fi

        # Remove stale config.fish source-based entries (previous install method)
        if remove_stale_completion_entries "$config_fish" "Removed stale source-based entries from config.fish"; then
            echo ""
        fi

        # Prompt only on first install; silently update if files exist
        if [[ ! -f "$mole_file" ]]; then
            echo ""
            echo -e "${GRAY}Will write Fish completions to:${NC}"
            echo "  $mole_file"
            echo "  $mo_file"
            echo ""
            echo -ne "${PURPLE}${ICON_ARROW}${NC} Enable completion for ${GREEN}fish${NC}? ${GRAY}Enter confirm / Q cancel${NC}: "
            if ! IFS= read -r -s -n1 key; then
                echo ""
                echo -e "${YELLOW}Cancelled${NC}"
                exit 1
            fi
            drain_pending_input
            echo ""

            case "$key" in
                $'\e' | [Qq] | [Nn])
                    echo -e "${YELLOW}Cancelled${NC}"
                    exit 0
                    ;;
                "" | $'\n' | $'\r' | [Yy]) ;;
                *)
                    log_error "Invalid key"
                    exit 1
                    ;;
            esac
        fi

        mkdir -p "$fish_dir"
        "$completion_name" completion fish >| "$mole_file"
        # mo.fish sources mole.fish so Fish loads mo completions on `mo<Tab>`
        printf '# Mole completions for mo (alias) -- auto-generated, do not edit\n' >| "$mo_file"
        printf 'source %s\n' "$(fish_quote "$mole_file")" >> "$mo_file"

        if [[ -f "$mole_file" ]]; then
            echo -e "${GREEN}${ICON_SUCCESS}${NC} Fish completions written to $fish_dir"
        fi
        echo ""
        exit 0
    fi

    case "$current_shell" in
        bash)
            config_file="${HOME}/.bashrc"
            [[ -f "${HOME}/.bash_profile" ]] && config_file="${HOME}/.bash_profile"
            # shellcheck disable=SC2016
            completion_line='if output="$('"$completion_name"' completion bash 2>/dev/null)"; then eval "$output"; fi'
            ;;
        zsh)
            config_file="${HOME}/.zshrc"
            # shellcheck disable=SC2016
            completion_line='if output="$('"$completion_name"' completion zsh 2>/dev/null)"; then eval "$output"; fi'
            ;;
        *)
            log_error "Unsupported shell: $current_shell"
            echo "  mole completion <bash|zsh|fish>"
            exit 1
            ;;
    esac

    if [[ -z "$completion_name" ]]; then
        if [[ -f "$config_file" ]] && grep -Eq "$MOLE_COMPLETION_LINE_PATTERN" "$config_file" 2> /dev/null; then
            if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
                echo -e "${GRAY}${ICON_REVIEW} [DRY RUN] Would remove stale completion entries from $config_file${NC}"
                echo ""
            else
                target="$(_completion_rc_target "$config_file")" || exit 1
                _completion_strip_mole_lines "$target" || exit 1
                echo -e "${GREEN}${ICON_SUCCESS}${NC} Removed stale completion entries from $config_file"
                echo ""
            fi
        fi
        log_error "mole not found in PATH, install Mole before enabling completion"
        exit 1
    fi

    # Check if already installed and normalize to latest line
    if [[ -f "$config_file" ]] && grep -Eq "$MOLE_COMPLETION_LINE_PATTERN" "$config_file" 2> /dev/null; then
        if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
            echo -e "${GRAY}${ICON_REVIEW} [DRY RUN] Would normalize completion entry in $config_file${NC}"
            echo ""
            exit 0
        fi

        target="$(_completion_rc_target "$config_file")" || exit 1
        _completion_strip_mole_lines "$target" || exit 1
        {
            echo ""
            echo "# Mole shell completion"
            echo "$completion_line"
        } >> "$config_file"
        echo ""
        echo -e "${GREEN}${ICON_SUCCESS}${NC} Shell completion updated in $config_file"
        echo ""
        exit 0
    fi

    # Prompt user for installation
    echo ""
    echo -e "${GRAY}Will add to ${config_file}:${NC}"
    echo "  $completion_line"
    echo ""
    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        echo -e "${GREEN}${ICON_SUCCESS}${NC} Dry run complete, no changes made"
        exit 0
    fi

    echo -ne "${PURPLE}${ICON_ARROW}${NC} Enable completion for ${GREEN}${current_shell}${NC}? ${GRAY}Enter confirm / Q cancel${NC}: "
    if ! IFS= read -r -s -n1 key; then
        echo ""
        echo -e "${YELLOW}Cancelled${NC}"
        exit 1
    fi
    drain_pending_input
    echo ""

    case "$key" in
        $'\e' | [Qq] | [Nn])
            echo -e "${YELLOW}Cancelled${NC}"
            exit 0
            ;;
        "" | $'\n' | $'\r' | [Yy]) ;;
        *)
            log_error "Invalid key"
            exit 1
            ;;
    esac

    # Create config file if it doesn't exist
    if [[ ! -f "$config_file" ]]; then
        mkdir -p "$(dirname "$config_file")"
        touch "$config_file"
    fi

    # Remove previous Mole completion lines to avoid duplicates
    if [[ -f "$config_file" ]]; then
        target="$(_completion_rc_target "$config_file")" || exit 1
        _completion_strip_mole_lines "$target" || exit 1
    fi

    # Add completion line
    {
        echo ""
        echo "# Mole shell completion"
        echo "$completion_line"
    } >> "$config_file"

    echo -e "${GREEN}${ICON_SUCCESS}${NC} Completion added to $config_file"
    echo ""
    echo ""
    echo -e "${GRAY}To activate now:${NC}"
    echo -e "  ${GREEN}source $config_file${NC}"
    exit 0
fi

case "$1" in
    bash)
        cat << 'EOF'
# Offer each path as one word: escape what the shell would split on or expand,
# unless the word being completed already has an open quote.
_mole_complete_paths()
{
    local path escape='s/[][[:space:]!"#$&'\''()*;<>?\^`{|}]/\\&/g'
    [[ "$cur_word" == [\"\']* ]] && escape=''
    COMPREPLY=()
    while IFS= read -r path; do
        COMPREPLY+=("$path")
    done < <(compgen "$1" -- "$cur_word" | LC_ALL=C /usr/bin/sed "$escape")
}

EOF
        cat << EOF
_mole_completions()
{
    local cur_word prev_word subcommand i
    cur_word="\${COMP_WORDS[\$COMP_CWORD]}"
    prev_word="\${COMP_WORDS[\$COMP_CWORD-1]}"
    subcommand="\${COMP_WORDS[1]}"

    if [ "\$COMP_CWORD" -eq 1 ]; then
        COMPREPLY=( \$(compgen -W "$command_words" -- "\$cur_word") )
    else
        for ((i = 2; i < \$COMP_CWORD; i++)); do
            [[ "\${COMP_WORDS[i]}" == -- ]] || continue
            COMPREPLY=()
            case "\$subcommand" in
                analyze|analyse)
                    _mole_complete_paths -f
                    ;;
                completion)
                    if (( i == 2 && \$COMP_CWORD == 3 )); then
                        COMPREPLY=( \$(compgen -W "bash zsh fish" -- "\$cur_word") )
                    fi
                    ;;
            esac
            return 0
        done
        case "\$subcommand" in
            clean)
                case "\$prev_word" in
                    --external)
                        _mole_complete_paths -d
                        ;;
                    *)
                        COMPREPLY=( \$(compgen -W "$clean_option_words" -- "\$cur_word") )
                        ;;
                esac
                ;;
            analyze|analyse)
                if [[ "\$cur_word" == -* ]]; then
                    COMPREPLY=( \$(compgen -W "$analyze_option_words" -- "\$cur_word") )
                else
                    _mole_complete_paths -f
                fi
                ;;
            history)
                COMPREPLY=( \$(compgen -W "$history_option_words" -- "\$cur_word") )
                ;;
            purge)
                COMPREPLY=( \$(compgen -W "$purge_option_words" -- "\$cur_word") )
                ;;
            ai)
                COMPREPLY=( \$(compgen -W "$ai_option_words" -- "\$cur_word") )
                ;;
            completion)
                COMPREPLY=( \$(compgen -W "bash zsh fish" -- "\$cur_word") )
                ;;
            *)
                COMPREPLY=()
                ;;
        esac
    fi
}

complete -F _mole_completions mole mo
EOF
        ;;
    zsh)
        printf '#compdef mole mo\n\n'
        printf '_mole() {\n'
        # `mole` accepts --debug before the command.
        printf "    if (( CURRENT > 2 )) && [[ \"\$words[2]\" == --debug ]]; then\n"
        printf '        shift words; (( CURRENT-- ))\n'
        printf '    fi\n'
        printf '    local -a subcommands\n'
        printf '    subcommands=(\n'
        emit_zsh_subcommands
        printf '    )\n'
        printf '    if (( CURRENT == 2 )); then\n'
        printf "        _describe 'subcommand' subcommands\n"
        printf '        return\n'
        printf '    fi\n'
        printf '    shift words; (( CURRENT-- ))\n'
        printf "    case \"\$words[1]\" in\n"
        printf '        clean)\n'
        printf '            _arguments -S \\\n'
        printf "                '--dry-run[Preview cleanup without making changes]' \\\\\n"
        printf "                '-n[Preview cleanup without making changes]' \\\\\n"
        printf "                '--external[Clean OS metadata from an external volume]:path:_files -/' \\\\\n"
        printf "                '--whitelist[Manage protected paths]' \\\\\n"
        printf "                '--debug[Show detailed logs]' \\\\\n"
        printf "                '(-h --help)'{-h,--help}'[Show help]'\n"
        printf '            ;;\n'
        printf '        analyze|analyse)\n'
        printf '            _arguments -S \\\n'
        printf "                '--json[Output analysis as JSON]' \\\\\n"
        printf "                '(-h --help)'{-h,--help}'[Show help]' \\\\\n"
        printf "                '*:path:_files'\n"
        printf '            ;;\n'
        printf '        history)\n'
        printf '            _arguments -S \\\n'
        printf "                '--json[Output history as JSON]' \\\\\n"
        printf "                '--limit[Limit recent entries]:limit:' \\\\\n"
        printf "                '(-h --help)'{-h,--help}'[Show help]'\n"
        printf '            ;;\n'
        printf '        purge)\n'
        printf '            _arguments -S \\\n'
        printf "                '--paths[Edit custom scan directories]' \\\\\n"
        printf "                '--dry-run[Preview purge actions without making changes]' \\\\\n"
        printf "                '-n[Preview purge actions without making changes]' \\\\\n"
        printf "                '--include-empty[Show zero-size project artifact directories]' \\\\\n"
        printf "                '--yes[Confirm unattended cleanup of eligible artifacts]' \\\\\n"
        printf "                '--debug[Show detailed logs]' \\\\\n"
        printf "                '(-h --help)'{-h,--help}'[Show help]'\n"
        printf '            ;;\n'
        printf '        ai)\n'
        printf '            _arguments -S \\\n'
        printf "                '1:action:(scan clean ram discover mcp)' \\\\\n"
        printf "                '--tier[Safety tiers (1, 2, 3)]:tiers:' \\\\\n"
        printf "                '--apps[Comma-separated AI app IDs]:apps:' \\\\\n"
        printf "                '--dry-run[Preview AI cleanup without making changes]' \\\\\n"
        printf "                '-n[Preview AI cleanup without making changes]' \\\\\n"
        printf "                '--yes[Confirm non-interactive cleanup]' \\\\\n"
        printf "                '-y[Confirm non-interactive cleanup]' \\\\\n"
        printf "                '--quit-locked[Quit locked non-ancestor apps before cleaning]' \\\\\n"
        printf "                '--kill-zombies[Stop verified zombie AI processes]' \\\\\n"
        printf "                '--min-size[Minimum folder size for discover]:size:' \\\\\n"
        printf "                '--deep[Include deeper inspection details]' \\\\\n"
        printf "                '--json[Output machine-readable JSON]' \\\\\n"
        printf "                '(-h --help)'{-h,--help}'[Show help]'\n"
        printf '            ;;\n'
        printf '        completion)\n'
        printf "            _arguments -S '1:shell:(bash zsh fish)'\n"
        printf '            ;;\n'
        printf '    esac\n'
        printf '}\n\n'
        printf "if [[ \"\$funcstack[1]\" == \"_mole\" ]]; then\n"
        printf '    _mole "$@"\n'
        printf 'elif whence compdef > /dev/null; then\n'
        printf '    compdef _mole mole mo\n'
        printf 'else\n'
        # Nothing has loaded zsh completion yet. A later line of .zshrc may, and
        # its compinit would drop an earlier registration, so wait for the prompt.
        printf '    _mole_register() {\n'
        printf '        add-zsh-hook -d precmd _mole_register\n'
        printf '        unfunction _mole_register\n'
        printf '        if ! whence compdef > /dev/null; then\n'
        printf '            autoload -Uz compinit\n'
        printf '            compinit -i\n'
        printf '        fi\n'
        printf '        compdef _mole mole mo\n'
        printf '    }\n'
        printf '    autoload -Uz add-zsh-hook\n'
        printf '    add-zsh-hook precmd _mole_register\n'
        printf 'fi\n'
        ;;
    fish)
        printf '# Completions for mole\n'
        emit_fish_completions mole
        printf '\n# Completions for mo (alias)\n'
        emit_fish_completions mo
        printf '\nfunction __fish_mole_no_subcommand\n'
        printf '    for i in (commandline -opc)\n'
        # shellcheck disable=SC2016
        printf '        if contains -- $i %s\n' "$command_words"
        printf '            return 1\n'
        printf '        end\n'
        printf '    end\n'
        printf '    return 0\n'
        printf 'end\n'
        ;;
    *)
        cat << 'EOF'
Usage: mole completion [bash|zsh|fish]

Setup shell tab completion for mole and mo commands.

Auto-install:
  mole completion              # Auto-detect shell and install
  mole completion --dry-run    # Preview config changes without writing files

Manual install:
  mole completion bash         # Generate bash completion script
  mole completion zsh          # Generate zsh completion script
  mole completion fish         # Generate fish completion script

Examples:
  # Auto-install (recommended)
  mole completion

  # Manual install - Bash
  eval "$(mole completion bash)"

  # Manual install - Zsh
  eval "$(mole completion zsh)"

  # Manual install - Fish
  mole completion fish | source
EOF
        [[ "$1" == "--help" || "$1" == "-h" ]] && exit 0
        exit 1
        ;;
esac

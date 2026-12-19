#!/bin/bash

show_clean_help() {
    echo "Usage: vo clean [OPTIONS]"
    echo ""
    echo "Clean up disk space by removing caches, logs, temporary files, and app leftovers from already-uninstalled apps."
    echo ""
    echo "Options:"
    echo "  --dry-run, -n     Preview cleanup without making changes"
    echo "  --external PATH   Clean OS metadata from a mounted external volume"
    echo "  --whitelist       Manage protected paths"
    echo "  --debug           Show detailed operation logs"
    echo "  -h, --help        Show this help message"
}

show_installer_help() {
    echo "Usage: vo installer [OPTIONS]"
    echo ""
    echo "Find and remove installer files (.dmg, .pkg, .iso, .xip, .zip)."
    echo ""
    echo "Options:"
    echo "  --dry-run         Preview installer cleanup without making changes"
    echo "  --debug           Show detailed operation logs"
    echo "  -h, --help        Show this help message"
}

show_optimize_help() {
    echo "Usage: vo optimize [OPTIONS]"
    echo ""
    echo "Refresh system caches and services, repair safe maintenance issues."
    echo ""
    echo "Options:"
    echo "  --dry-run, -n     Preview optimization without making changes"
    echo "  --whitelist       Manage protected items"
    echo "  --debug           Show detailed operation logs"
    echo "  -h, --help        Show this help message"
}

show_touchid_help() {
    echo "Usage: vo touchid [COMMAND]"
    echo ""
    echo "Configure Touch ID for sudo authentication."
    echo ""
    echo "Commands:"
    echo "  enable            Enable Touch ID for sudo"
    echo "  disable           Disable Touch ID for sudo"
    echo "  status            Show current Touch ID status"
    echo ""
    echo "Options:"
    echo "  --dry-run         Preview Touch ID changes without modifying sudo config"
    echo "  -h, --help        Show this help message"
    echo ""
    echo "If no command is provided, an interactive menu is shown."
}

show_uninstall_help() {
    echo "Usage: vo uninstall [OPTIONS] [APP_NAME | APP_PATH ...]"
    echo ""
    echo "Interactively remove applications and their leftover files."
    echo "Optionally specify one or more app names to uninstall directly, or an"
    echo "app path such as /Applications/Slack.app when two apps share a name."
    echo "For leftovers from apps that are already gone, use vo clean."
    echo ""
    echo "Examples:"
    echo "  vo uninstall                   Open interactive app selector"
    echo "  vo uninstall slack             Uninstall Slack"
    echo "  vo uninstall slack zoom        Uninstall Slack and Zoom"
    echo "  vo uninstall --dry-run slack   Preview Slack uninstallation"
    echo "  vo uninstall --with-data slack Uninstall Slack with its data selected"
    echo "  vo uninstall --list            Show installed apps and the names vo uninstall accepts"
    echo ""
    echo "Options:"
    echo "  --list            List installed apps with the exact name vo uninstall accepts"
    echo "  --dry-run         Preview app uninstallation without making changes"
    echo "  --permanent       Bypass macOS Trash and rm -rf immediately"
    echo "  --with-data       Start with all personal data selected; press D to keep any"
    echo "  --keep-data       Start with no personal data selected; press D to choose"
    echo "  --whitelist       Not supported for uninstall (use clean/optimize)"
    echo "  --debug           Show detailed operation logs"
    echo "  -h, --help        Show this help message"
    echo ""
    echo "By default, uninstalled files go to the macOS Trash so they can be"
    echo "recovered. Use --permanent to skip the Trash step."
}

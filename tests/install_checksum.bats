#!/usr/bin/env bats

load helpers/common

setup_file() {
	mole_test_setup_home install-checksum-home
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
	rm -rf "${HOME:?}"/*
	mkdir -p "$HOME/source" "$HOME/config/bin" "$HOME/install"
	cat > "$HOME/source/mole" << 'MOLE'
VERSION="1.2.3"
MOLE
}

@test "quiet installer loggers do not abort errexit callers" {
	local logger failed=0
	for logger in log_info log_success log_warning log_admin log_confirm; do
		run env PROJECT_ROOT="$PROJECT_ROOT" LOGGER="$logger" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
# The source helper restores options captured in command substitution, which
# disables errexit in Bash 3.2. Restore the real installer's execution mode.
set -e
VERBOSE=0
"$LOGGER" 'hidden message'
printf 'continued\n'
EOF
		if [[ "$status" -ne 0 || "$output" != continued ]]; then
			printf '%s exited %s instead of continuing silently: %s\n' "$logger" "$status" "$output"
			failed=1
		fi
	done
	[ "$failed" -eq 0 ]
}

@test "quiet installer update with a custom prefix finishes and writes its receipt" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
set -e
INSTALL_DIR="$HOME/custom-prefix/bin"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
MOLE_INSTALL_RECEIPT=update-123-456-789
updated=false
check_requirements() { :; }
homebrew_owns_mole() { return 1; }
resolve_source_dir() { :; }
get_installed_version() { if [[ "$updated" == true ]]; then echo 1.59.2; else echo 1.59.1; fi; }
get_source_version() { echo 1.59.2; }
create_directories() { mkdir -p "$INSTALL_DIR" "$CONFIG_DIR"; }
acquire_install_lock() { :; }
install_files() { updated=true; }
verify_installation() { :; }
resolve_install_channel() { echo stable; }
# A bare call preserves errexit, unlike invoking the update in an if/|| test.
[[ ":$PATH:" != *":$INSTALL_DIR:"* ]] || exit 1
perform_update
[[ "$VERBOSE" -eq 1 && "$updated" == true ]] || exit 1
grep -qx 'CHANNEL=stable' "$CONFIG_DIR/install_channel" || exit 1
grep -qx 'INSTALL_RECEIPT=update-123-456-789' "$CONFIG_DIR/install_channel" || exit 1
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"Updated to latest version, 1.59.2"* ]] || return 1
}

@test "download_binary prefers the verified release for stable and source for mo update --nightly" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
set -e
unset MOLE_EDGE_INSTALL

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok'
ICON_ERROR='err'

start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
# Exercise the checksum-only path deterministically: a real authenticated gh on
# the host would otherwise run `attestation verify` against the fake fixture and
# fail. Attestation policy itself is covered by its own test below.
verify_release_attestation() { return 2; }

content="verified-binary"
asset="analyze-darwin-$(uname -m | sed 's/x86_64/amd64/')"
hash=$(printf '%s' "$content" | shasum -a 256 | awk '{print $1}')

curl() {
	local out="" url=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
			-o) out="$2"; shift 2 ;;
			http*) url="$1"; shift ;;
			*) shift ;;
		esac
	done
	case "$url" in
		*"${asset}") printf '%s' "$content" > "$out" ;;
		*"SHA256SUMS") printf '%s  %s\n' "$hash" "$asset" > "$out" ;;
		*) return 1 ;;
	esac
}

mkdir -p "$SOURCE_DIR/cmd/analyze"
go() {
	while [[ $# -gt 0 && "$1" != -o ]]; do shift; done
	[[ $# -ge 2 ]] || return 1
	printf 'built-from-source' > "$2"
}

MOLE_VERSION=V1.2.3 download_binary analyze
grep -qx "$content" "$CONFIG_DIR/bin/analyze-go"
test -x "$CONFIG_DIR/bin/analyze-go"

# mo update passes main in the environment, without a positional version.
MOLE_VERSION=main download_binary analyze
grep -qx 'built-from-source' "$CONFIG_DIR/bin/analyze-go"
test -x "$CONFIG_DIR/bin/analyze-go"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"SUCCESS:Installed analyze"* ]]
}

@test "download_binary retries transient asset and checksum failures" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok'
ICON_ERROR='err'

start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
verify_release_attestation() { return 2; }
sleep() { :; }

content="retried-binary"
asset="analyze-darwin-$(uname -m | sed 's/x86_64/amd64/')"
hash=$(printf '%s' "$content" | shasum -a 256 | awk '{print $1}')
asset_attempts="$HOME/asset.attempts"
checksum_attempts="$HOME/checksum.attempts"

curl() {
	local out="" url="" counter="" attempt=0
	while [[ $# -gt 0 ]]; do
		case "$1" in
			-o) out="$2"; shift 2 ;;
			http*) url="$1"; shift ;;
			*) shift ;;
		esac
	done

	case "$url" in
		*"SHA256SUMS") counter="$checksum_attempts" ;;
		*"${asset}") counter="$asset_attempts" ;;
		*) return 22 ;;
	esac
	[[ -f "$counter" ]] && attempt=$(cat "$counter")
	attempt=$((attempt + 1))
	printf '%s\n' "$attempt" > "$counter"
	if [[ "$attempt" -lt 3 ]]; then
		return 35
	fi

	case "$url" in
		*"SHA256SUMS") printf '%s  %s\n' "$hash" "$asset" > "$out" ;;
		*"${asset}") printf '%s' "$content" > "$out" ;;
	esac
}

download_binary "analyze"
[ "$(cat "$asset_attempts")" -eq 3 ] || exit 1
[ "$(cat "$checksum_attempts")" -eq 3 ] || exit 1
grep -qx "$content" "$CONFIG_DIR/bin/analyze-go"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"SUCCESS:Installed analyze"* ]]
}

@test "download_binary aborts on checksum mismatch without downgrading to a source build" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok'
ICON_ERROR='err'

start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
# Keep the checksum path deterministic and offline: an authenticated gh on the
# host would run `attestation verify` against the fake fixture over the network.
# Attestation policy has its own test below.
verify_release_attestation() { return 2; }
# A tampered asset must NEVER reroute onto an unverified source build.
build_binary_from_source() {
	echo "SOURCE_BUILD_INVOKED"
	printf 'built-from-source' > "$2"
	chmod +x "$2"
	return 0
}
get_latest_release_tag() { echo "V1.2.3"; }

asset="status-darwin-$(uname -m | sed 's/x86_64/amd64/')"
curl() {
	local out="" url=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
			-o) out="$2"; shift 2 ;;
			http*) url="$1"; shift ;;
			*) shift ;;
		esac
	done
	case "$url" in
		*"${asset}") printf 'tampered-binary' > "$out" ;;
		*"SHA256SUMS") printf '%064d  %s\n' 0 "$asset" > "$out" ;;
		*) return 1 ;;
	esac
}

if download_binary "status"; then
	echo "UNEXPECTED_SUCCESS"
	exit 1
fi
# No unverified artifact left behind under the installed name.
if [[ -e "$CONFIG_DIR/bin/status-go" ]]; then
	grep -q "tampered-binary" "$CONFIG_DIR/bin/status-go" && echo "TAMPERED_INSTALLED"
	grep -q "built-from-source" "$CONFIG_DIR/bin/status-go" && echo "SOURCE_INSTALLED"
fi
EOF

	[ "$status" -eq 0 ]
	[[ "$output" != *"SOURCE_BUILD_INVOKED"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_SUCCESS"* ]] || return 1
	[[ "$output" != *"TAMPERED_INSTALLED"* ]] || return 1
	[[ "$output" != *"SOURCE_INSTALLED"* ]] || return 1
	[[ "$output" == *"aborting instead of falling back"* ]]
}

@test "download_binary preserves the installed helper when verification and rebuild fail (#1193)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok'
ICON_ERROR='err'

start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
verify_release_asset_checksum() { return 1; }
get_latest_release_tag() { echo "V1.2.3"; }
build_binary_from_source() { return 1; }
curl() {
    local out=""
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == "-o" ]]; then
            out="$2"
            shift 2
        else
            shift
        fi
    done
    printf 'unverified-new-binary' > "$out"
}

printf 'known-good-old-binary' > "$CONFIG_DIR/bin/analyze-go"
chmod +x "$CONFIG_DIR/bin/analyze-go"

if download_binary "analyze"; then
    echo "UNEXPECTED_SUCCESS"
    exit 1
fi

grep -qx 'known-good-old-binary' "$CONFIG_DIR/bin/analyze-go"
if find "$CONFIG_DIR/bin" -maxdepth 1 -name '.analyze-go.*' -print -quit | grep -q .; then
    echo "STAGING_FILE_LEAKED"
    exit 1
fi
EOF

	[ "$status" -eq 0 ]
	[[ "$output" != *"UNEXPECTED_SUCCESS"* ]] || return 1
	[[ "$output" != *"STAGING_FILE_LEAKED"* ]]
}

@test "download_binary aborts when SHA256SUMS has no matching asset entry" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok'
ICON_ERROR='err'

start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
# Keep the checksum path deterministic and offline: an authenticated gh on the
# host would run `attestation verify` against the fake fixture over the network.
# Attestation policy has its own test below.
verify_release_attestation() { return 2; }
build_binary_from_source() {
	echo "SOURCE_BUILD_INVOKED"
	printf 'rebuilt-after-missing-checksum' > "$2"
	chmod +x "$2"
	return 0
}
get_latest_release_tag() { echo "V1.2.3"; }

asset="analyze-darwin-$(uname -m | sed 's/x86_64/amd64/')"
hash=$(printf 'release-binary' | shasum -a 256 | awk '{print $1}')
curl() {
	local out="" url=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
			-o) out="$2"; shift 2 ;;
			http*) url="$1"; shift ;;
			*) shift ;;
		esac
	done
	case "$url" in
		*"${asset}") printf 'release-binary' > "$out" ;;
		*"SHA256SUMS") printf '%s  other-asset\n' "$hash" > "$out" ;;
		*) return 1 ;;
	esac
}

if download_binary "analyze"; then
	echo "UNEXPECTED_SUCCESS"
	exit 1
fi
EOF

	[ "$status" -eq 0 ]
	[[ "$output" != *"SOURCE_BUILD_INVOKED"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_SUCCESS"* ]] || return 1
	[[ "$output" == *"aborting instead of falling back"* ]]
}

@test "download_binary aborts when SHA256SUMS cannot be downloaded" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok'
ICON_ERROR='err'

start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
build_binary_from_source() {
	echo "SOURCE_BUILD_INVOKED"
	printf 'rebuilt-after-checksum-404' > "$2"
	chmod +x "$2"
	return 0
}
get_latest_release_tag() { echo "V1.2.3"; }

asset="status-darwin-$(uname -m | sed 's/x86_64/amd64/')"
curl() {
	local out="" url=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
			-o) out="$2"; shift 2 ;;
			http*) url="$1"; shift ;;
			*) shift ;;
		esac
	done
	case "$url" in
		*"${asset}") printf 'release-binary' > "$out" ;;
		*"SHA256SUMS") return 22 ;;
		*) return 1 ;;
	esac
}

# An unreachable/blocked SHA256SUMS is indistinguishable from a suppressed
# one, so it must fail closed too, not silently build from unverified source.
if download_binary "status"; then
	echo "UNEXPECTED_SUCCESS"
	exit 1
fi
EOF

	[ "$status" -eq 0 ]
	[[ "$output" != *"SOURCE_BUILD_INVOKED"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_SUCCESS"* ]] || return 1
	[[ "$output" == *"aborting instead of falling back"* ]]
}

@test "download_binary verifies fallback release asset against fallback checksums" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok'
ICON_ERROR='err'

start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
get_latest_release_tag() { echo "V1.2.2"; }
# See note above: keep the fallback-checksum path independent of host gh state.
verify_release_attestation() { return 2; }

content="fallback-binary"
asset="status-darwin-$(uname -m | sed 's/x86_64/amd64/')"
hash=$(printf '%s' "$content" | shasum -a 256 | awk '{print $1}')
curl() {
	local out="" url=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
			-o) out="$2"; shift 2 ;;
			http*) url="$1"; shift ;;
			*) shift ;;
		esac
	done
	case "$url" in
		*"V1.2.3/${asset}") return 22 ;;
		*"V1.2.2/${asset}") printf '%s' "$content" > "$out" ;;
		*"V1.2.2/SHA256SUMS") printf '%s  %s\n' "$hash" "$asset" > "$out" ;;
		*) return 1 ;;
	esac
}

download_binary "status"
grep -q "fallback-binary" "$CONFIG_DIR/bin/status-go"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"SUCCESS:Installed status from V1.2.2"* ]]
}

@test "download_binary falls back to git release tag when API tag lookup fails" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok'
ICON_ERROR='err'

start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
get_latest_release_tag() { return 1; }
get_latest_release_tag_from_git() { echo "V1.2.2"; }
verify_release_attestation() { return 2; }

content="fallback-binary"
asset="status-darwin-$(uname -m | sed 's/x86_64/amd64/')"
hash=$(printf '%s' "$content" | shasum -a 256 | awk '{print $1}')
curl() {
	local out="" url=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
			-o) out="$2"; shift 2 ;;
			http*) url="$1"; shift ;;
			*) shift ;;
		esac
	done
	case "$url" in
		*"V1.2.3/${asset}") return 22 ;;
		*"V1.2.2/${asset}") printf '%s' "$content" > "$out" ;;
		*"V1.2.2/SHA256SUMS") printf '%s  %s\n' "$hash" "$asset" > "$out" ;;
		*) return 1 ;;
	esac
}

download_binary "status"
grep -q "fallback-binary" "$CONFIG_DIR/bin/status-go"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"SUCCESS:Installed status from V1.2.2"* ]]
}

@test "download_binary aborts on fallback-tag checksum mismatch without a source build" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok'
ICON_ERROR='err'

start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
get_latest_release_tag() { echo "V1.2.2"; }
verify_release_attestation() { return 2; }
# The fallback tag is the last verification gate before the source-build
# branch; a mismatch there is tampering evidence and must abort too.
build_binary_from_source() {
	echo "SOURCE_BUILD_INVOKED"
	printf 'built-from-source' > "$2"
	chmod +x "$2"
	return 0
}

asset="status-darwin-$(uname -m | sed 's/x86_64/amd64/')"
good_hash=$(printf 'expected-binary' | shasum -a 256 | awk '{print $1}')
curl() {
	local out="" url=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
			-o) out="$2"; shift 2 ;;
			http*) url="$1"; shift ;;
			*) shift ;;
		esac
	done
	case "$url" in
		*"V1.2.3/${asset}") return 22 ;;
		*"V1.2.2/${asset}") printf 'tampered-binary' > "$out" ;;
		*"V1.2.2/SHA256SUMS") printf '%s  %s\n' "$good_hash" "$asset" > "$out" ;;
		*) return 1 ;;
	esac
}

if download_binary "status"; then
	echo "UNEXPECTED_SUCCESS"
	exit 1
fi
if [[ -e "$CONFIG_DIR/bin/status-go" ]]; then
	echo "BINARY_INSTALLED_ANYWAY"
fi
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" != *"SOURCE_BUILD_INVOKED"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_SUCCESS"* ]] || return 1
	[[ "$output" != *"BINARY_INSTALLED_ANYWAY"* ]] || return 1
	[[ "$output" == *"aborting instead of falling back"* ]] || return 1
}

@test "install_files preserves literal shell and sed characters in config paths" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/"'config &|"$HOME" `printf BACKTICK` $(printf SUBSTITUTED) \ end'"'quote"
mkdir -p "$CONFIG_DIR/bin" "$CONFIG_DIR/lib"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="old"' > "$SOURCE_DIR/mole"
resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }
install_files
actual=$(/bin/bash -c 'source "$1"; printf "%s" "$SCRIPT_DIR"' _ "$INSTALL_DIR/mole")
[[ "$actual" == "$CONFIG_DIR" ]] || { printf 'WRONG:%s\nEXPECTED:%s\n' "$actual" "$CONFIG_DIR"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "install_files stages the launcher under a private name and pins it before the rename" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -uo pipefail
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
mkdir -p "$SOURCE_DIR" "$CONFIG_DIR/bin" "$CONFIG_DIR/lib" "$INSTALL_DIR"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="$(dirname "$0")"' 'new launcher' > "$SOURCE_DIR/mole"
printf '%s\n' '#!/bin/bash' 'new alias' > "$SOURCE_DIR/mo"
resolve_source_dir() { :; }
needs_sudo() { return 1; }
download_binary() { return 0; }
# INSTALL_DIR may be group-writable, so someone else can plant these first.
printf 'victim\n' > "$HOME/victim"
ln -s "$HOME/victim" "$INSTALL_DIR/mole.new"
ln -s "$HOME/victim" "$INSTALL_DIR/mo.new"
maybe_sudo() {
    if [[ "$1" == mv && "${!#}" == "$INSTALL_DIR/mole" ]]; then
        # Whatever reaches the final name is already pinned and runnable.
        grep -Fxq "SCRIPT_DIR=$CONFIG_DIR" "$3" || { echo "renamed before it was pinned"; exit 1; }
        [[ "$(/usr/bin/stat -f %Lp "$3")" == 755 ]] || { echo "renamed before chmod"; exit 1; }
    fi
    "$@"
}
install_files > /dev/null || { echo "install failed"; exit 1; }
[[ "$(cat "$HOME/victim")" == victim ]] || { echo "wrote through a planted name"; exit 1; }
[[ "$(/usr/bin/stat -f %Lp "$INSTALL_DIR/mole") $(/usr/bin/stat -f %Lp "$INSTALL_DIR/mo")" == "755 755" ]] || exit 1
grep -Fxq "SCRIPT_DIR=$CONFIG_DIR" "$INSTALL_DIR/mole" && grep -Fxq 'new alias' "$INSTALL_DIR/mo" || exit 1

# A failure at any step keeps the old launcher and leaves no staged copy.
printf '%s\n' '#!/bin/bash' 'old launcher' > "$INSTALL_DIR/mole"
for broken in cp /usr/bin/sed chmod mv; do
    maybe_sudo() { [[ "$1" != "$broken" ]] || return 1; "$@"; }
    out=$(install_files 2>&1) && { echo "$broken failure was ignored"; exit 1; }
    [[ "$out" == *"Failed to "*"$INSTALL_DIR"* ]] || { echo "$broken: $out"; exit 1; }
    grep -Fxq 'old launcher' "$INSTALL_DIR/mole" || { echo "$broken replaced the launcher"; exit 1; }
    left=$(find "$INSTALL_DIR" -name '.mo*' -print)
    [[ -z "$left" ]] || { echo "$broken left $left"; exit 1; }
done
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "install_files replaces read-only files an earlier sudo install left in the config tree" {
	# A root-owned bin/ or lib/ file inside a user-owned directory cannot be
	# opened for writing by plain cp -r. The copy failed, install_files carried
	# on, and mo update printed success beside a stale file (1.67.0 update).
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -uo pipefail
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
mkdir -p "$SOURCE_DIR/bin" "$SOURCE_DIR/lib/manage" "$CONFIG_DIR/bin" "$CONFIG_DIR/lib/manage" "$INSTALL_DIR"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="old"' > "$SOURCE_DIR/mole"
printf '%s\n' 'new bin' > "$SOURCE_DIR/bin/clean.sh"
printf '%s\n' 'new lib' > "$SOURCE_DIR/lib/manage/remove.sh"
printf '%s\n' 'stale bin' > "$CONFIG_DIR/bin/clean.sh"
printf '%s\n' 'stale lib' > "$CONFIG_DIR/lib/manage/remove.sh"
chmod 444 "$CONFIG_DIR/bin/clean.sh" "$CONFIG_DIR/lib/manage/remove.sh"
resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }
install_files > /dev/null 2>&1 || true
[[ "$(cat "$CONFIG_DIR/bin/clean.sh")" == "new bin" ]] || { echo "bin file stayed stale"; exit 1; }
[[ "$(cat "$CONFIG_DIR/lib/manage/remove.sh")" == "new lib" ]] || { echo "lib file stayed stale"; exit 1; }
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "install_files keeps the pinned launcher and names a safe next step when a config directory refuses the copy" {
	# cp -f cannot unlink inside a directory the user cannot write, which is
	# what a root-owned lib/<subdir> from an earlier sudo install looks like.
	# The copy must fail before the launcher is replaced, so the old pinned
	# launcher keeps working, and the next step must quote the path and only
	# suggest a recursive chown on the default config root, never on a shared
	# custom one such as ~/.local.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -uo pipefail
mole_source_installer
resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }
SOURCE_DIR="$HOME/source"
mkdir -p "$SOURCE_DIR/bin" "$SOURCE_DIR/lib/manage"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="$(dirname "$0")"' 'new launcher' > "$SOURCE_DIR/mole"
printf '%s\n' 'new bin' > "$SOURCE_DIR/bin/clean.sh"
printf '%s\n' 'new lib' > "$SOURCE_DIR/lib/manage/remove.sh"
for CONFIG_DIR in "$HOME/.config/mole" "$HOME/shared root"; do
    INSTALL_DIR="$HOME/install"
    rm -rf "$INSTALL_DIR"
    mkdir -p "$CONFIG_DIR/bin" "$CONFIG_DIR/lib/manage" "$INSTALL_DIR"
    printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR=/pinned/config' 'old launcher' > "$INSTALL_DIR/mole"
    printf '%s\n' 'stale lib' > "$CONFIG_DIR/lib/manage/remove.sh"
    chmod 444 "$CONFIG_DIR/lib/manage/remove.sh"
    chmod 555 "$CONFIG_DIR/lib/manage"
    rc=0
    out=$(install_files 2>&1) || rc=$?
    chmod 755 "$CONFIG_DIR/lib/manage"
    printf 'config=%s rc=%s\n%s\n' "$CONFIG_DIR" "$rc" "$out"
    [[ "$rc" -eq 1 ]] || exit 1
    grep -q '^old launcher$' "$INSTALL_DIR/mole" || { echo "launcher was replaced"; exit 1; }
    grep -q '^SCRIPT_DIR=/pinned/config$' "$INSTALL_DIR/mole" || { echo "launcher lost its pin"; exit 1; }
    [[ "$out" == *"Could not replace Mole files in $CONFIG_DIR/lib"* ]] || exit 1
done
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"sudo chown -R $(id -un) $HOME/.config/mole/lib && mo update"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *'find '*'shared\ root/lib ! -user '* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"chown -R $(id -un) $HOME/shared"* ]] || { echo "$output"; return 1; }
}

@test "get_installed_version fallback reads VERSION past a pinned line that is not UTF-8" {
	# A UTF-8 printf %q pinned non-ASCII config paths as raw lead bytes plus \NNN
	# escapes. A UTF-8 sed stops at that line, before the VERSION line the
	# fallback needs. The plain pin is the control.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mole_source_installer
run_install_probe_with_timeout() { return 124; }
for name in plain hybrid; do
	INSTALL_DIR="$HOME/install-$name"
	mkdir -p "$INSTALL_DIR"
	{
		printf '%s\n' '#!/bin/bash'
		if [[ "$name" == hybrid ]]; then
			# shellcheck disable=SC2016 # The pinned line is data, not an expansion.
			printf 'SCRIPT_DIR=$'\''%s/\344\270\\211'\''\n' "$HOME"
		else
			printf 'SCRIPT_DIR=%s/config\n' "$HOME"
		fi
		printf '%s\n' 'VERSION="1.2.3"'
	} > "$INSTALL_DIR/mole"
	chmod +x "$INSTALL_DIR/mole"
	[[ "$(get_installed_version)" == "1.2.3" ]] || { printf 'NO_VERSION:%s\n' "$name"; exit 1; }
done
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "install_files fails closed when sudo is unavailable, even under || caller (#update-incident)" {
	# Old moles invoke `install_files || {...}`, which disables errexit inside
	# the function. Uncached `sudo -n` then failed on every copy while the
	# install still reported success with the OLD entry script in place
	# ("Updated to latest version, 1.45.0" while fetching V1.47.0).
	# MOLE_TEST_NO_AUTH must not leak in: it would take the blocked-in-test-mode
	# branch instead of the real ensure_sudo_ready gate. sudo is a function mock.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=0 MOLE_TEST_MODE=0 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

INSTALL_DIR="$HOME/rooty-bin"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok' ICON_ERROR='err' ICON_ADMIN='adm'
MOLE_ASSUME_SUDO_AUTH=1

mkdir -p "$CONFIG_DIR/bin" "$CONFIG_DIR/lib/core" "$SOURCE_DIR/lib/core"
printf '#!/bin/bash\nVERSION="9.9.9"\n' > "$SOURCE_DIR/mole"
printf '#!/bin/bash\n' > "$SOURCE_DIR/mo"
# A refused sudo must leave the old modules whole, not an old launcher over
# new ones, so the gate has to run before the module copy.
printf 'new lib\n' > "$SOURCE_DIR/lib/core/common.sh"
printf 'old lib\n' > "$CONFIG_DIR/lib/core/common.sh"
# Non-writable install dir: needs_sudo must answer true for a plain user.
mkdir -m 555 "$INSTALL_DIR"

log_error() { echo "ERROR:$*"; }
log_success() { echo "SUCCESS:$*"; }
log_admin() { echo "ADMIN:$*"; }
download_binary() { echo "DOWNLOAD_CALLED:$1"; return 0; }
sudo() {
	echo "sudo: a password is required" >&2
	return 1
}

# Reproduce the exact caller shape from the update flow.
install_files || echo "HANDLED_FAILURE"
echo "CONFIG_LIB:$(cat "$CONFIG_DIR/lib/core/common.sh")"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"HANDLED_FAILURE"* ]] || return 1
	[[ "$output" == *"CONFIG_LIB:old lib"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"sudo -v && mo update"* ]] || return 1
	[[ "$output" != *"SUCCESS:Installed mole"* ]] || return 1
	[[ "$output" != *"DOWNLOAD_CALLED"* ]] || return 1
}

@test "verify_installation rejects a stale entry script after an update (#update-incident)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
mole_source_installer

INSTALL_DIR="$HOME/bin"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
GREEN='' RED='' YELLOW='' NC=''
ICON_ERROR='err'

mkdir -p "$INSTALL_DIR" "$CONFIG_DIR/lib/core" "$SOURCE_DIR"
touch "$CONFIG_DIR/lib/core/common.sh"
# The old entry script survived a failed copy: runnable, wrong version.
printf '#!/bin/bash\nVERSION="1.45.0"\nexit 0\n' > "$INSTALL_DIR/mole"
chmod +x "$INSTALL_DIR/mole"
printf '#!/bin/bash\nVERSION="1.47.0"\n' > "$SOURCE_DIR/mole"

log_error() { echo "ERROR:$*"; }
log_warning() { echo "WARNING:$*"; }

verify_installation
echo "UNEXPECTED_PASS"
EOF

	# verify_installation exits 1 on the mixed-version state.
	[ "$status" -eq 1 ] || return 1
	[[ "$output" != *"UNEXPECTED_PASS"* ]] || return 1
	[[ "$output" == *"was not replaced"* ]] || return 1
	[[ "$output" == *"1.45.0"* && "$output" == *"1.47.0"* ]] || return 1
}

@test "installer bounds installed binary version and help probes" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
INSTALL_DIR="$HOME/install/bin"
CONFIG_DIR="$HOME/install/config"
fake_bin="$HOME/fake-bin"
trace="$HOME/probe.trace"
mkdir -p "$INSTALL_DIR" "$CONFIG_DIR/lib/core" "$fake_bin"
: > "$CONFIG_DIR/lib/core/common.sh"

cat > "$INSTALL_DIR/mole" <<'MOLE'
#!/bin/bash
VERSION="9.9.9"
sleep 3
MOLE
chmod +x "$INSTALL_DIR/mole"

cat > "$fake_bin/gtimeout" <<'TIMEOUT'
#!/bin/bash
printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" >> "$PROBE_TRACE"
exit 124
TIMEOUT
chmod +x "$fake_bin/gtimeout"

export PATH="$fake_bin:/usr/bin:/bin"
export PROBE_TRACE="$trace"
get_source_version() { printf '9.9.9\n'; }
log_error() { printf 'ERROR:%s\n' "$*"; }
log_warning() { printf 'WARNING:%s\n' "$*"; }

[[ "$(get_installed_version)" == "9.9.9" ]] || exit 1
if verify_installation; then
	echo "UNEXPECTED_HELP_PROBE_SUCCESS"
	exit 1
fi
grep -qF -- "-k|1|5|$INSTALL_DIR/mole|--version" "$trace"
grep -qF -- "-k|1|5|$INSTALL_DIR/mole|--help" "$trace"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"UNEXPECTED_HELP_PROBE_SUCCESS"* ]]
}

@test "installer rejects macOS older than the release minimum before setup" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mole_source_installer
log_error() { printf 'ERROR:%s\n' "$*"; }
homebrew_owns_mole() { return 1; }
run_install_probe_with_timeout() {
    [[ "$1" == 2 && "$2" == "/usr/bin/sw_vers" && "$3" == "-productVersion" ]] || return 98
    printf '%s\n' "$FAKE_MACOS_VERSION"
}
INSTALL_DIR="$HOME/bin"
ACTION=install
OSTYPE=darwin23

set +e
(FAKE_MACOS_VERSION=11.7.10 check_requirements)
old_rc=$?
set -e
printf 'OLD_RC=%s\n' "$old_rc"
[[ $old_rc -eq 1 ]] || exit 1

FAKE_MACOS_VERSION=12.0 check_requirements
printf 'SUPPORTED=yes\n'
EOF

	[[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"OLD_RC=1"* ]] || return 1
	[[ "$output" == *"requires macOS 12 or newer"* ]] || return 1
	[[ "$output" == *"SUPPORTED=yes"* ]] || return 1
}

@test "fresh install checks platform support before resolving remote source" {
	run awk '
        /^perform_install\(\) \{/ { in_install = 1; next }
        in_install && /^}/ { exit seen_check ? 0 : 1 }
        in_install && /check_requirements/ { seen_check = 1; next }
        in_install && /resolve_source_dir/ && !seen_check { exit 1 }
    ' "$PROJECT_ROOT/install.sh"

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "installer shell fallback stops TERM-ignoring verification probes" {
	local timeout_cmd="timeout"
	command -v timeout > /dev/null 2>&1 || timeout_cmd="gtimeout"
	command -v "$timeout_cmd" > /dev/null 2>&1 || skip "timeout command unavailable"

	run "$timeout_cmd" 3 env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
fast_rc=0
run_install_probe_with_timeout 1 /bin/bash -c 'exit 0' || fast_rc=$?
if [[ $fast_rc -ne 0 ]]; then
	echo "UNEXPECTED_FAST_PROBE_FAILURE rc=$fast_rc"
	exit 1
fi
if run_install_probe_with_timeout 0.1 /bin/bash -c 'trap "" TERM; sleep 5 & wait'; then
	echo "UNEXPECTED_PROBE_SUCCESS"
	exit 1
fi
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"UNEXPECTED_FAST_PROBE_FAILURE"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_PROBE_SUCCESS"* ]]
}

@test "installer probes run the system perl, not a broken PATH shim (#2149)" {
	# A plenv shim with no version selected: it never runs anything.
	mole_test_fake_command perl 'echo "plenv: perl: command not found" >&2; exit 127'

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
# Stock macOS has no timeout binary, so every probe takes the perl branch.
command() {
	if [[ "${1:-}" == "-v" && ("${2:-}" == "gtimeout" || "${2:-}" == "timeout") ]]; then
		return 1
	fi
	builtin command "$@"
}
probe_rc=0
run_install_probe_with_timeout 5 /bin/echo PROBE_RAN || probe_rc=$?
printf 'PROBE_RC=%s\n' "$probe_rc"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"PROBE_RAN"* ]] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"PROBE_RC=0"* ]]
}

@test "standalone installer cleans source temp under trailing-slash TMPDIR" {
	local tmp_root="$HOME/installer-tmp"
	mkdir -p "$tmp_root"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TMPDIR="$tmp_root/" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
log_error() { printf 'ERROR:%s\n' "$*"; }
stop_line_spinner() { :; }
release_install_lock() { :; }

INSTALL_SOURCE_TMP=$(mktemp -d "${TMPDIR}mole-source.XXXXXX")
source_tmp="$INSTALL_SOURCE_TMP"
printf 'downloaded source\n' > "$source_tmp/payload"
cleanup_installer

[[ -z "$INSTALL_SOURCE_TMP" ]] || exit 1
[[ ! -e "$source_tmp" ]] || exit 1
if safe_rm "${TMPDIR%/}"; then
	echo "UNEXPECTED_TEMP_ROOT_REMOVAL"
	exit 1
fi
[[ -d "${TMPDIR%/}" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"UNEXPECTED_TEMP_ROOT_REMOVAL"* ]] || return 1
	[[ "$output" != *"safe_rm: refusing to remove non-temp path"* ]] || return 1
}

@test "installer source temp stays removable by safe_rm when TMPDIR is unset" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
unset TMPDIR
log_error() { printf 'ERROR:%s\n' "$*"; }
stop_line_spinner() { :; }
release_install_lock() { :; }

# Evaluate install.sh's own source-download mktemp lines with TMPDIR unset,
# then run the same EXIT-trap cleanup path against the created directory.
# Anchor on the assignment rather than the phrase: a comment above it that
# mentions `mktemp -d` would otherwise be scraped and eval'd to nothing,
# leaving INSTALL_SOURCE_TMP unset and the failure looking like a real one.
tmp_lines="$(sed -n '/^[[:space:]]*tmp="\$(mktemp -d/{p;n;p;q;}' "$PROJECT_ROOT/install.sh" | sed 's/^[[:space:]]*//')"
[[ -n "$tmp_lines" ]] || { echo "NO_MKTEMP_LINES"; exit 1; }
eval "$tmp_lines"
source_tmp="$INSTALL_SOURCE_TMP"
printf 'downloaded source\n' > "$source_tmp/payload"
cleanup_installer

[[ -z "$INSTALL_SOURCE_TMP" ]] || exit 1
[[ ! -e "$source_tmp" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"safe_rm: refusing to remove non-temp path"* ]] || return 1
}

@test "source download mktemp template derives from TMPDIR" {
	run grep -qE 'mktemp -d "\$\{TMPDIR:-/tmp\}/mole\.XXXXXX"' "$PROJECT_ROOT/install.sh"
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "standalone installer serializes writers with the stable install lock" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
INSTALL_DIR="$HOME/install/bin"
INSTALL_LOCK_PATH=""
INSTALL_LOCK_CONTROL=""
INSTALL_LOCK_HOLDER_PID=""
mkdir -p "$INSTALL_DIR"
/bin/chmod 0775 "$INSTALL_DIR"

log_error() { printf 'ERROR:%s\n' "$*"; }

[[ "$(/usr/bin/stat -f%Lp "$INSTALL_DIR")" == "775" ]] || exit 1
if ! install_lock_has_unsafe_ancestor true; then
	echo "UNEXPECTED_PRIVILEGED_GROUP_WRITABLE_PREFIX_ACCEPTED"
	exit 1
fi

acl_rule="everyone allow list,add_file,search,add_subdirectory,delete_child,file_inherit,directory_inherit"
/bin/chmod +a "$acl_rule" "$INSTALL_DIR"
/bin/mkdir -m 0700 "$INSTALL_DIR/acl-probe"
/bin/ls -lde "$INSTALL_DIR/acl-probe" | /usr/bin/grep -Eq '^[[:space:]]+[0-9]+:'
/bin/rmdir "$INSTALL_DIR/acl-probe"
if acquire_install_lock; then
	echo "UNEXPECTED_WRITABLE_PARENT_ACL_ACCEPTED"
	exit 1
fi
# A refusal must name its own cause. Reporting an ancestor rejection as a busy
# lock is what sent #1335 reverse-engineering the check by hand.
[[ "$INSTALL_LOCK_FAILURE" == "unsafe_ancestor" ]] || exit 1
[[ "$INSTALL_LOCK_UNSAFE_ANCESTOR" == "$INSTALL_DIR" ]] || exit 1
/bin/chmod -N "$INSTALL_DIR"
acl_rule="everyone deny writeattr,file_inherit,directory_inherit"
/bin/chmod +a "$acl_rule" "$INSTALL_DIR"
acquire_install_lock
lock_path="$INSTALL_DIR/.mole-update.lock/kernel.lock"
[[ "$INSTALL_LOCK_PATH" == "$lock_path" ]] || exit 1
if /bin/ls -lde "$INSTALL_DIR/.mole-update.lock" | /usr/bin/grep -Eq '^[[:space:]]+[0-9]+:'; then
	echo "UNEXPECTED_INHERITED_INSTALL_LOCK_ACL"
	exit 1
fi
if acquire_install_lock; then
	echo "UNEXPECTED_CONCURRENT_INSTALL_LOCK"
	exit 1
fi
[[ "$INSTALL_LOCK_FAILURE" == "busy" ]] || exit 1
release_install_lock
[[ -f "$lock_path" ]] || exit 1

holder_ready="$HOME/install-lock-holder.ready"
holder_ready_tmp="$holder_ready.tmp"
external_holder=""
holder_child_pid=""
cleanup_external_holder() {
	local child_pid
	if [[ "$holder_child_pid" =~ ^[0-9]+$ ]]; then
		kill "$holder_child_pid" 2> /dev/null || true
	fi
	if [[ "$external_holder" =~ ^[0-9]+$ ]]; then
		for child_pid in $(/usr/bin/pgrep -P "$external_holder" 2> /dev/null || true); do
			kill "$child_pid" 2> /dev/null || true
		done
		kill "$external_holder" 2> /dev/null || true
		wait "$external_holder" 2> /dev/null || true
	fi
	unlink "$holder_ready" 2> /dev/null || true
	unlink "$holder_ready_tmp" 2> /dev/null || true
}
trap cleanup_external_holder EXIT
/usr/bin/lockf -k -s -t 0 -w "$lock_path" /bin/sh -c '
	printf "%s\n" "$$" > "$1" || exit 1
	mv "$1" "$2" || exit 1
	exec /bin/sleep 30
' sh "$holder_ready_tmp" "$holder_ready" &
external_holder=$!
for _ in {1..200}; do
	if [[ -s "$holder_ready" ]]; then
		holder_child_pid=$(cat "$holder_ready")
		if [[ "$holder_child_pid" =~ ^[0-9]+$ ]] &&
			kill -0 "$external_holder" 2> /dev/null &&
			kill -0 "$holder_child_pid" 2> /dev/null; then
			break
		fi
		holder_child_pid=""
	fi
	kill -0 "$external_holder" 2> /dev/null || break
	/bin/sleep 0.01
done
if [[ ! "$holder_child_pid" =~ ^[0-9]+$ ]]; then
	exit 1
fi
external_lock_bypassed=false
if acquire_install_lock; then
	external_lock_bypassed=true
	release_install_lock
fi
cleanup_external_holder
trap - EXIT
if [[ "$external_lock_bypassed" == "true" ]]; then
	echo "UNEXPECTED_EXTERNAL_LOCK_BYPASS"
	exit 1
fi
acquire_install_lock
release_install_lock
[[ -f "$lock_path" ]] || exit 1

victim="$HOME/lock-symlink-victim"
printf 'DO-NOT-TOUCH\n' > "$victim"
/bin/rm -f "$lock_path"
ln -s "$victim" "$lock_path"
if acquire_install_lock; then
	echo "UNEXPECTED_LOCK_SYMLINK_FOLLOW"
	exit 1
fi
# A planted lock path is not contention, and must not be reported as such.
[[ "$INSTALL_LOCK_FAILURE" == "lock_path" ]] || exit 1
[[ "$(cat "$victim")" == "DO-NOT-TOUCH" ]] || exit 1
unlink "$lock_path"
mkfifo "$lock_path"
if acquire_install_lock; then
	echo "UNEXPECTED_LOCK_FIFO_OPEN"
	exit 1
fi
[[ "$INSTALL_LOCK_FAILURE" == "lock_path" ]] || exit 1
unlink "$lock_path"
acquire_install_lock
release_install_lock
! compgen -G "$INSTALL_DIR/.mole-update.lock/control.*" > /dev/null || exit 1

declare -f acquire_install_lock | grep -q '/usr/bin/lockf'
! grep -q 'trap cleanup_tmp EXIT' "$PROJECT_ROOT/install.sh" || exit 1
grep -q "trap 'cleanup_installer' EXIT" "$PROJECT_ROOT/install.sh"
! grep -qF 'Another Mole installation or update is already writing' "$PROJECT_ROOT/install.sh" || exit 1
# Both call sites route through the reporter, and each cause keeps its own
# remedy. A single catch-all lock message is the regression being pinned.
! grep -qF 'Could not acquire the Mole installation lock for' "$PROJECT_ROOT/install.sh" || exit 1
[[ "$(grep -c 'report_install_lock_failure$' "$PROJECT_ROOT/install.sh")" -eq 2 ]] || exit 1
# Pin the reason codes, not the wording. Pinning a sentence is what let the
# first fix swap one vague message for another and lock it in as a
# requirement, so assert instead that every cause the code can raise reaches a
# branch of its own, and that each branch says what happened and what to run.
for lock_reason in $(grep -oE 'INSTALL_LOCK_FAILURE="[a-z_]+"' "$PROJECT_ROOT/install.sh" |
    sed 's/.*="//;s/"//' | sort -u); do
    [[ "$lock_reason" == "busy" ]] && continue
    grep -qE "^[[:space:]]+${lock_reason}\)\$" "$PROJECT_ROOT/install.sh" || {
        echo "MISSING_LOCK_BRANCH:$lock_reason"
        exit 1
    }
done
# The ancestor check refuses for five independent reasons and each needs a
# different command: chown does not clear an ACL, chmod does not undo a
# symlink. One shared sentence sends the user to run something inert.
for ancestor_reason in $(grep -oE 'INSTALL_LOCK_UNSAFE_ANCESTOR_REASON="[a-z_]+"' "$PROJECT_ROOT/install.sh" |
    sed 's/.*="//;s/"//' | sort -u); do
    grep -qE "^[[:space:]]+${ancestor_reason}\)\$" "$PROJECT_ROOT/install.sh" || {
        echo "MISSING_ANCESTOR_BRANCH:$ancestor_reason"
        exit 1
    }
done
# Every branch that speaks to the user tells them what to run next. Checked on
# leaf branches only: `unsafe_ancestor)` just opens a nested case and its
# children carry the messages, so a branch with no log_error of its own is a
# delegator, not a silent refusal.
awk '/^report_install_lock_failure\(\)/{inside=1; next}
     inside && /^\}$/{inside=0}
     inside && /^[[:space:]]+[a-z_*]+\)$/{
         if (name != "" && errors > 0 && !next_step) {print "NO_NEXT_STEP:" name; bad=1}
         name=$1; errors=0; next_step=0; next
     }
     inside && /log_error/{errors++; if ($0 ~ /retry/) next_step=1}
     END{
         if (name != "" && errors > 0 && !next_step) {print "NO_NEXT_STEP:" name; bad=1}
         exit bad
     }' "$PROJECT_ROOT/install.sh" || exit 1
# A lapsed session gets one terminal-bound retry, and never a silent prompt on
# captured stdio or a hang where there is no terminal to ask on.
grep -qF 'sudo -v < /dev/tty > /dev/tty 2> /dev/tty' "$PROJECT_ROOT/install.sh"
grep -qF '[[ -r /dev/tty && -w /dev/tty ]] || return 1' "$PROJECT_ROOT/install.sh"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"UNEXPECTED_CONCURRENT_INSTALL_LOCK"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_EXTERNAL_LOCK_BYPASS"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_LOCK_SYMLINK_FOLLOW"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_LOCK_FIFO_OPEN"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_INHERITED_INSTALL_LOCK_ACL"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_WRITABLE_PARENT_ACL_ACCEPTED"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_PRIVILEGED_GROUP_WRITABLE_PREFIX_ACCEPTED"* ]] || return 1
}

@test "standalone installer normalizes a relative prefix before lock validation" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
cd "$HOME"
INSTALL_DIR="relative/bin"
mkdir -p "$INSTALL_DIR"

normalize_install_dir
[[ "$INSTALL_DIR" == "$(pwd -P)/relative/bin" ]] || exit 1
if install_lock_has_unsafe_ancestor false; then
    echo "UNEXPECTED_RELATIVE_PREFIX_REJECTED_AFTER_NORMALIZATION"
    exit 1
fi
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"UNEXPECTED_RELATIVE_PREFIX_REJECTED_AFTER_NORMALIZATION"* ]]
}

@test "write_install_channel_metadata succeeds for stable channel with empty commit hash" {
	# Regression: the previous `[[ -n "$h" ]] && printf` form returned 1
	# whenever the commit hash was empty (always the case on stable), making
	# the block redirect look like an I/O failure and tripping the warning.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
CONFIG_DIR="$HOME/config"
mkdir -p "$CONFIG_DIR"

if ! write_install_channel_metadata "stable" ""; then
	echo "WRONG: stable write reported failure"; exit 1
fi
[[ -f "$CONFIG_DIR/install_channel" ]] || { echo "WRONG: file not created"; exit 1; }
grep -q '^CHANNEL=stable$' "$CONFIG_DIR/install_channel" || { echo "WRONG: channel value missing"; cat "$CONFIG_DIR/install_channel"; exit 1; }
grep -q '^COMMIT_HASH=' "$CONFIG_DIR/install_channel" && { echo "WRONG: commit hash leaked"; exit 1; }

# Nightly path with a commit hash should still work.
if ! write_install_channel_metadata "nightly" "deadbeef" "heal-123-456-789"; then
	echo "WRONG: nightly write failed"; exit 1
fi
grep -q '^CHANNEL=nightly$' "$CONFIG_DIR/install_channel" || { echo "WRONG: nightly channel"; exit 1; }
grep -q '^COMMIT_HASH=deadbeef$' "$CONFIG_DIR/install_channel" || { echo "WRONG: nightly commit"; exit 1; }
grep -q '^INSTALL_RECEIPT=heal-123-456-789$' "$CONFIG_DIR/install_channel" || { echo "WRONG: install receipt missing"; exit 1; }

if ! write_install_channel_metadata "stable" "" "update-123-456-789"; then
	echo "WRONG: update receipt rejected"; exit 1
fi
grep -q '^INSTALL_RECEIPT=update-123-456-789$' "$CONFIG_DIR/install_channel" || { echo "WRONG: update receipt missing"; exit 1; }

if write_install_channel_metadata "nightly" "badcafe" $'heal-valid\nCOMMIT_HASH=forged'; then
	echo "WRONG: malformed receipt accepted"; exit 1
fi
grep -q '^CHANNEL=stable$' "$CONFIG_DIR/install_channel" || { echo "WRONG: rejected receipt changed metadata"; exit 1; }

# No leftover temp files.
if ls "$CONFIG_DIR"/install_channel.?????? 2>/dev/null | grep -q .; then
	echo "WRONG: tmp file leaked"; ls "$CONFIG_DIR"; exit 1
fi
EOF

	[ "$status" -eq 0 ]
}

@test "write_install_channel_metadata rewrites the receipt when noclobber is inherited" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SHELLOPTS=noclobber /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
CONFIG_DIR="$HOME/config"
mkdir -p "$CONFIG_DIR"
printf 'CHANNEL=nightly\nCOMMIT_HASH=old\n' >| "$CONFIG_DIR/install_channel"

write_install_channel_metadata "stable" "" "update-123-456-789"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	grep -qx 'CHANNEL=stable' "$HOME/config/install_channel" || { cat "$HOME/config/install_channel"; return 1; }
	grep -qx 'INSTALL_RECEIPT=update-123-456-789' "$HOME/config/install_channel" || { cat "$HOME/config/install_channel"; return 1; }
	! grep -q '^COMMIT_HASH=' "$HOME/config/install_channel" || { cat "$HOME/config/install_channel"; return 1; }
	! ls "$HOME/config"/install_channel.?????? > /dev/null 2>&1 || { ls "$HOME/config"; return 1; }
}

@test "main source archives are pinned when a commit is known" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

commit="0123456789abcdef0123456789abcdef01234567"
[[ "$(source_archive_url main "$commit")" == "https://github.com/tw93/mole/archive/$commit.tar.gz" ]] || exit 1
[[ "$(source_archive_url main "")" == "https://github.com/tw93/mole/archive/refs/heads/main.tar.gz" ]] || exit 1
[[ "$(source_archive_url dev "")" == "https://github.com/tw93/mole/archive/refs/heads/dev.tar.gz" ]] || exit 1
[[ "$(source_archive_url V1.2.3 "")" == "https://github.com/tw93/mole/archive/refs/tags/V1.2.3.tar.gz" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "installer source-build guidance names the main branch explicitly" {
	run awk '
		/^[[:space:]]*#/ { next }
		/piping from curl:/ {
			seen = 1
			if ($0 !~ /\| bash -s -- main/) bad = 1
		}
		END { exit (!seen || bad) }
	' "$PROJECT_ROOT/install.sh"

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "an install probe runs when the parent already put it in its own process group" {
	# Both sides call setpgid, and about one probe in 150 lost that race: the
	# call returned EPERM and the probe exited 126 without running, which read
	# as a broken sw_vers or a missing gh sign-in. The module makes the child
	# lose every time.
	mkdir -p "$HOME/perl-race"
	cat > "$HOME/perl-race/LostRace.pm" <<'PM'
package LostRace;
use POSIX ();
no warnings "redefine";
my $real = \&POSIX::setpgid;
*POSIX::setpgid = sub { my $rc = $real->(@_); return $_[0] == 0 ? undef : $rc; };
1;
PM
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH=/usr/bin:/bin INSTALL_PROBE_INTERRUPTIBLE=true \
		PERL5LIB="$HOME/perl-race" PERL5OPT=-MLostRace /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mole_source_installer
[[ "$(run_install_probe_with_timeout 5 /bin/echo ran)" == ran ]] || { echo "the probe did not run"; exit 1; }
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "stopping an install probe stops its command too" {
	# The command runs in its own process group, so the signal reaches only the
	# supervisor: gh outlived a Ctrl-C with no deadline left.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH=/usr/bin:/bin INSTALL_PROBE_INTERRUPTIBLE=true \
		/bin/bash --noprofile --norc <<'EOF'
set -uo pipefail
mole_source_installer
for signal in INT TERM HUP; do
    rm -f "$HOME/child.pid"
    # A background job ignores INT, and Perl keeps an ignored signal unless it
    # installs a handler of its own, which is what this relies on.
    run_install_probe_with_timeout 30 /bin/sh -c 'echo $$ > "$HOME/child.pid"; exec sleep 30' &
    job=$!
    for ((i = 0; i < 250; i++)); do [[ -s "$HOME/child.pid" ]] && break; sleep 0.02; done
    child=$(cat "$HOME/child.pid")
    supervisor=$(ps -o ppid= -p "$child" | tr -d ' ')
    kill -"$signal" "$supervisor"
    rc=0
    wait "$job" || rc=$?
    [[ $rc -eq $((128 + $(kill -l "$signal"))) ]] || { echo "$signal gave $rc"; exit 1; }
    ! kill -0 "$child" 2> /dev/null || { kill -9 "$child"; echo "$signal left the command running"; exit 1; }
done
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "verify_release_attestation maps gh availability and result to 2/0/1" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

stubdir="$(mktemp -d "${TMPDIR:-/tmp}/mole-gh-stub.XXXXXX")"
cat > "$stubdir/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_TRACE"
case "$1 $2" in
	"auth status") exit "${STUB_AUTH_RC:-0}" ;;
	"attestation --help") exit "${STUB_HELP_RC:-0}" ;;
	"attestation verify")
		printf '\n%s\n' "${STUB_VERIFY_ERROR:-}" >&2
		exit "${STUB_VERIFY_RC:-0}"
		;;
esac
exit 0
STUB
chmod +x "$stubdir/gh"
target="$(mktemp "${TMPDIR:-/tmp}/mole-att-file.XXXXXX")"
GH_TRACE="$(mktemp "${TMPDIR:-/tmp}/mole-gh-trace.XXXXXX")"
export GH_TRACE

# gh missing -> cannot verify (2)
( PATH="/var/empty"; verify_release_attestation "$target" ) && rc=0 || rc=$?
[ "$rc" -eq 2 ] || { echo "WRONG: gh-missing rc=$rc want 2"; exit 1; }

# gh present but unauthenticated -> cannot verify (2)
( PATH="$stubdir:$PATH"; export STUB_AUTH_RC=1; verify_release_attestation "$target" ) && rc=0 || rc=$?
[ "$rc" -eq 2 ] || { echo "WRONG: unauth rc=$rc want 2"; exit 1; }

# gh authenticated + attestation verifies -> 0
( PATH="$stubdir:$PATH"; export STUB_AUTH_RC=0 STUB_VERIFY_RC=0; verify_release_attestation "$target" ) && rc=0 || rc=$?
[ "$rc" -eq 0 ] || { echo "WRONG: verify-ok rc=$rc want 0"; exit 1; }

# gh authenticated + attestation fails -> 1
( PATH="$stubdir:$PATH"; export STUB_AUTH_RC=0 STUB_VERIFY_RC=1; verify_release_attestation "$target" ) && rc=0 || rc=$?
[ "$rc" -eq 1 ] || { echo "WRONG: verify-fail rc=$rc want 1"; exit 1; }

# gh without the attestation command -> cannot verify (2)
( PATH="$stubdir:$PATH"; export STUB_HELP_RC=1 STUB_VERIFY_RC=1; verify_release_attestation "$target" ) && rc=0 || rc=$?
[ "$rc" -eq 2 ] || { echo "WRONG: old-gh rc=$rc want 2"; exit 1; }

# A mismatch stays a failure (1); a check gh could not finish is 3. Both carry
# gh's last line, without the signature in a bundle link's query.
attestation_verdict() {
	(
		PATH="$stubdir:$PATH"
		export STUB_VERIFY_RC=1 STUB_VERIFY_ERROR="$1"
		rc=0
		verify_release_attestation "$target" || rc=$?
		printf '%s|%s' "$rc" "$RELEASE_ATTESTATION_DETAIL"
	)
}
while IFS='>' read -r message want; do
	got="$(attestation_verdict "$message" < /dev/null)"
	[ "$got" = "$want" ] || { echo "WRONG: [$message] gave [$got] want [$want]"; exit 1; }
done <<'CASES'
Error: no attestations found>1|no attestations found
Error: verifying with issuer "sigstore.dev">1|verifying with issuer "sigstore.dev"
Error: HTTP 404: Not Found (https://api.github.com/x?per_page=30)>1|HTTP 404: Not Found (https://api.github.com/x)
Error: HTTP 502: Bad Gateway>3|HTTP 502: Bad Gateway
error creating Sigstore verifier: no valid Sigstore verifiers could be initialized>3|error creating Sigstore verifier: no valid Sigstore verifiers could be initialized
Error: Get "https://store.example/a.sn?sig=SECRET": dial tcp: connection refused>3|Get "https://store.example/a.sn": dial tcp: connection refused
CASES

grep -Fq "attestation verify $target --repo tw93/Mole --deny-self-hosted-runners" "$GH_TRACE" || {
    echo "WRONG: attestation verification was not repository-scoped"
    cat "$GH_TRACE"
    exit 1
}
! grep -Fq -- '--owner tw93' "$GH_TRACE" || {
    echo "WRONG: owner-wide attestation scope remained enabled"
    cat "$GH_TRACE"
    exit 1
}

rm -rf "$stubdir" "$target" "$GH_TRACE"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "verify_release_asset_checksum enforces attestation policy gate" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

log_success() { echo "SUCCESS:$*"; }
log_error() { echo "ERROR:$*"; }

asset="status-darwin-amd64"
file="$(mktemp "${TMPDIR:-/tmp}/mole-asset.XXXXXX")"
printf 'release-binary' > "$file"
hash="$(printf 'release-binary' | shasum -a 256 | awk '{print $1}')"
download_release_checksums() { printf '%s  %s\n' "$hash" "$asset" > "$2"; return 0; }

# Each case uses a distinct tag: one run caches the fetched SHA256SUMS and its
# attestation per tag, so the same tag would reuse the earlier verdict.
# attestation verification failed (status 1) -> fatal, never installs
verify_release_attestation() { return 1; }
out="$(verify_release_asset_checksum V1.0.0 "$asset" "$file")" && rc=0 || rc=$?
[ "$rc" -eq 1 ] || { echo "WRONG: status1 rc=$rc want 1"; exit 1; }
[[ "$out" == *"ERROR:Release attestation verification failed"* ]] || { echo "WRONG: status1 error missing: $out"; exit 1; }

# gh could not finish the check (status 3) -> fatal too, under its own name
verify_release_attestation() { RELEASE_ATTESTATION_DETAIL="HTTP 502: Bad Gateway"; return 3; }
out="$(verify_release_asset_checksum V1.0.4 "$asset" "$file")" && rc=0 || rc=$?
[ "$rc" -eq 1 ] || { echo "WRONG: status3 rc=$rc want 1"; exit 1; }
[[ "$out" == *"ERROR:Could not check the release attestation for $asset: HTTP 502: Bad Gateway"* ]] || { echo "WRONG: status3 error missing: $out"; exit 1; }
[[ "$out" != *"verification failed"* ]] || { echo "WRONG: status3 reported as a failed verification: $out"; exit 1; }
RELEASE_ATTESTATION_DETAIL=""

# cannot verify (status 2) + MOLE_REQUIRE_ATTESTATION=1 -> fatal
verify_release_attestation() { return 2; }
out="$(MOLE_REQUIRE_ATTESTATION=1 verify_release_asset_checksum V1.0.1 "$asset" "$file")" && rc=0 || rc=$?
[ "$rc" -eq 1 ] || { echo "WRONG: require-gate rc=$rc want 1"; exit 1; }
[[ "$out" == *"ERROR:MOLE_REQUIRE_ATTESTATION=1 set but gh"* ]] || { echo "WRONG: require-gate error missing: $out"; exit 1; }

# cannot verify (status 2) without the gate -> falls back to checksum-only
verify_release_attestation() { return 2; }
out="$(verify_release_asset_checksum V1.0.2 "$asset" "$file")" && rc=0 || rc=$?
[ "$rc" -eq 0 ] || { echo "WRONG: checksum-only rc=$rc want 0"; exit 1; }

# attestation verified (status 0) + checksum match -> success with combined label
verify_release_attestation() { return 0; }
out="$(verify_release_asset_checksum V1.0.3 "$asset" "$file")" && rc=0 || rc=$?
[ "$rc" -eq 0 ] || { echo "WRONG: verified rc=$rc want 0"; exit 1; }
[[ "$out" == *"SUCCESS:Verified ${asset} · sha256 + attestation"* ]] || { echo "WRONG: verified success missing: $out"; exit 1; }

rm -f "$file"
EOF

	[ "$status" -eq 0 ]
}

@test "teardown never turns a finished install into a failure" {
	# cleanup_installer runs from the EXIT trap under `set -e`, so a refusal
	# inside it used to become the script's exit status and report a verified
	# install as failed (#1343). The refusal still prints; it just no longer
	# decides the verdict.
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
log_error() { printf 'ERROR:%s\n' "$*"; }
stop_line_spinner() { :; }
release_install_lock() { :; }

# A path safe_rm must refuse, standing in for any future refusal.
safe_rm() { log_error "safe_rm: refusing to remove non-temp path: $1"; return 1; }
INSTALL_SOURCE_TMP="/not/a/temp/path"
trap 'cleanup_installer' EXIT
exit 0
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"refusing to remove"* ]] || return 1
}

@test "the source temp dir and safe_rm agree on the temp root" {
	# A bare `mktemp -d` ignores TMPDIR on macOS, so the creator and the
	# remover disagreed whenever TMPDIR was unset or pointed elsewhere.
	# Assert the behaviour, not the template: create the dir the way the
	# installer does, then hand it to the real safe_rm.
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
log_error() { printf 'ERROR:%s\n' "$*"; }
# Anchor on the assignment, not the phrase: a comment that merely mentions
# `mktemp -d` would otherwise be picked up and eval'd to nothing.
mktemp_line=$(grep -m1 -E '^[[:space:]]*tmp="\$\(mktemp -d' "$PROJECT_ROOT/install.sh" | sed 's/^[[:space:]]*//')
[[ -n "$mktemp_line" ]] || { echo "NO_MKTEMP_LINE"; exit 1; }

for scenario in unset darwin slash; do
    case "$scenario" in
        unset)  unset TMPDIR ;;
        darwin) TMPDIR="$(getconf DARWIN_USER_TEMP_DIR)"; export TMPDIR ;;
        slash)  TMPDIR="$(getconf DARWIN_USER_TEMP_DIR)"; TMPDIR="${TMPDIR%/}/"; export TMPDIR ;;
    esac
    eval "$mktemp_line"
    [[ -d "$tmp" ]] || { echo "NO_DIR:$scenario"; exit 1; }
    safe_rm "$tmp" || { echo "REFUSED:$scenario"; exit 1; }
    [[ ! -e "$tmp" ]] || { echo "LEFT_BEHIND:$scenario"; exit 1; }
done
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"REFUSED"* ]] || return 1
}

@test "the install lock still works where /usr/bin/lockf was never shipped" {
	# lockf only ships with newer macOS. Requiring it made both install and
	# update exit before writing a file on every older release (#1348), so the
	# absent case falls back to an atomic mkdir. Simulate absence by pointing
	# the check at a path that cannot exist.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
patched="$HOME/install-nolockf.sh"
sed 's#/usr/bin/lockf#/usr/bin/lockf_absent_for_test#g' "$PROJECT_ROOT/install.sh" > "$patched"
# Source the whole patched installer so the lock runs with every helper it
# calls, not a hand-picked list that goes stale when it gains one.
mole_source_installer "$patched"
declare -F acquire_install_lock > /dev/null || { echo "NO_BODY:acquire_install_lock"; exit 1; }

INSTALL_DIR="$HOME/install"
INSTALL_LOCK_FAILURE=""
INSTALL_LOCK_UNSAFE_ANCESTOR=""
INSTALL_LOCK_UNSAFE_ANCESTOR_REASON=""
INSTALL_LOCK_PATH=""; INSTALL_LOCK_CONTROL=""; INSTALL_LOCK_HOLDER_PID=""; INSTALL_LOCK_USE_SUDO=false
log_error() { printf 'ERROR:%s\n' "$*"; }

acquire_install_lock || { echo "ACQUIRE_FAILED:$INSTALL_LOCK_FAILURE"; exit 1; }
mutex="$INSTALL_DIR/.mole-update.lock/holder"
[[ -d "$mutex" ]] || { echo "NO_MUTEX_HELD"; exit 1; }

# A second acquire must be refused while this one holds the mutex.
( acquire_install_lock ) && { echo "DOUBLE_ACQUIRE"; exit 1; }

release_install_lock
for _ in 1 2 3 4 5 6 7 8 9 10; do
	[[ -d "$mutex" ]] || break
	/bin/sleep 0.1
done
[[ ! -d "$mutex" ]] || { echo "MUTEX_LEAKED"; exit 1; }
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"DOUBLE_ACQUIRE"* ]] || return 1
	[[ "$output" != *"MUTEX_LEAKED"* ]] || return 1
}

@test "the update path never runs brew inside the pre-authed window" {
	# brew's entry point resets the sudo timestamp as a security measure;
	# running it after pre-auth killed the handed-over ticket within five
	# seconds (field ticket watchdog) and forced a second password prompt
	# on every update. Homebrew ownership is decided from the Cellar on
	# disk instead, so brew itself never runs in that window.
	# Comment lines are stripped first: the invariant is that install.sh does
	# not RUN this, and a comment explaining why it was dropped is not a call.
	# A bare grep flagged exactly that comment and read as a real regression.
	if command grep -vE '^[[:space:]]*#' "$PROJECT_ROOT/install.sh" |
		command grep -q 'brew list mole'; then
		echo "brew list mole is back in install.sh"
		return 1
	fi
	command grep -q 'homebrew_owns_mole()' "$PROJECT_ROOT/install.sh" || {
		echo "cellar-based ownership check missing"
		return 1
	}

	# The helper itself: a Cellar dir under HOMEBREW_PREFIX means owned,
	# no Cellar anywhere means not owned, and brew is never executed.
	mole_source_installer
	local fake_prefix="$BATS_TEST_TMPDIR/fakebrew"
	mkdir -p "$fake_prefix/Cellar/mole"
	HOMEBREW_PREFIX="$fake_prefix" homebrew_owns_mole || {
		echo "cellar dir not detected"
		return 1
	}
	if HOMEBREW_PREFIX="$BATS_TEST_TMPDIR/empty" homebrew_owns_mole 2> /dev/null &&
		[[ ! -d /opt/homebrew/Cellar/mole && ! -d /usr/local/Cellar/mole ]]; then
		echo "claimed ownership with no cellar anywhere"
		return 1
	fi
}

@test "install.sh refuses a root invocation before writing anything" {
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_INNER'
set -euo pipefail
mole_source_installer
if refuse_root_invocation 0 2> "$HOME/root.err"; then
    echo "ROOT_ACCEPTED"
else
    echo "ROOT_REFUSED"
fi
cat "$HOME/root.err"
refuse_root_invocation 501 && echo "USER_ACCEPTED"
EOF_INNER
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"ROOT_REFUSED"* ]] || return 1
	[[ "$output" == *"Run Mole without sudo"* ]] || return 1
	[[ "$output" == *"USER_ACCEPTED"* ]] || return 1
	# The gate must run at top level, before any install work starts.
	run grep -Fn "refuse_root_invocation \"\${EUID:-0}\" || exit 1" "$PROJECT_ROOT/install.sh"
	[ "$status" -eq 0 ]
}

@test "the install spinner keeps animating under errexit on a TTY" {
	# main runs as the last command of the dispatch list, so errexit is live in
	# it and in the backgrounded spinner loop. A post-increment from zero
	# returns status 1 there, which ended the loop after its first frame and
	# left a frozen spinner through the whole source download.
	local marker="$HOME/spinner.state"
	local raw="$HOME/spinner.raw"
	local inner="$HOME/spinner.sh"
	# Source directly: util-linux script runs the command through $SHELL -c,
	# and a non-bash sh drops the exported mole_source_installer.
	cat > "$inner" << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/install.sh"
trap 'stop_line_spinner' EXIT
start_line_spinner "Fetching Mole source..."
[[ -n "$_SPINNER_PID" ]] || { echo "NO_SPINNER" > "$SPINNER_MARKER"; exit 1; }
sleep 1
if kill -0 "$_SPINNER_PID" 2> /dev/null; then
    echo "ALIVE" > "$SPINNER_MARKER"
else
    echo "DEAD" > "$SPINNER_MARKER"
fi
EOF

	# The spinner only draws on a TTY. BSD script (macOS) takes the command as
	# trailing arguments; util-linux script takes it as a -c string.
	if /usr/bin/script -q /dev/null /usr/bin/true < /dev/null > /dev/null 2>&1; then
		env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SPINNER_MARKER="$marker" \
			/usr/bin/script -q "$raw" /bin/bash --noprofile --norc "$inner" \
			< /dev/null > /dev/null 2>&1 || true
	elif script -qec /usr/bin/true /dev/null < /dev/null > /dev/null 2>&1; then
		env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SPINNER_MARKER="$marker" \
			script -qec "/bin/bash --noprofile --norc $(printf '%q' "$inner")" "$raw" \
			< /dev/null > /dev/null 2>&1 || true
	else
		skip "script cannot allocate a TTY in this environment"
	fi

	[[ "$(cat "$marker")" == "ALIVE" ]] || {
		cat "$marker" "$raw"
		return 1
	}
	local frames
	frames=$(grep -o "Fetching Mole source" "$raw" | wc -l | tr -d ' ')
	[[ "$frames" -ge 2 ]] || {
		echo "frames=$frames"
		return 1
	}
}

@test "get_latest_release_tag_from_git ignores Windows CLI tags" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
git() {
	printf '%s\trefs/tags/%s\n' \
		aaaa V1.59.1 \
		bbbb V1.60.0 \
		cccc V1.60.0-windows \
		dddd V1.61.0-windows \
		ffff V1.62.0-linux \
		eeee v1.30.0-windows
}
get_latest_release_tag_from_git
EOF

	[ "$status" -eq 0 ] || return 1
	[ "$output" = "V1.60.0" ]
}

@test "installer never runs the system git stub without the Command Line Tools" {
	local fake_bin="$HOME/fake-bin-git-stub"
	mkdir -p "$fake_bin"
	cat > "$fake_bin/git" <<'SCRIPT'
#!/bin/bash
echo ran >> "$HOME/git-ran"
printf '%s\trefs/tags/V1.61.0\n' deadbeef
SCRIPT
	cat > "$fake_bin/xcode-select" <<'SCRIPT'
#!/bin/bash
exit "${XCODE_RC:-2}"
SCRIPT
	chmod +x "$fake_bin/git" "$fake_bin/xcode-select"

	for xcode_rc in 2 0; do
		rm -f "$HOME/git-ran"
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$fake_bin:$PATH" XCODE_RC="$xcode_rc" FAKE_BIN="$fake_bin" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
INSTALLER_SYSTEM_GIT_STUB="$FAKE_BIN/git"
INSTALLER_XCODE_SELECT_BIN="$FAKE_BIN/xcode-select"
printf 'tag=%s\n' "$(get_latest_release_tag_from_git || true)"
EOF
		[ "$status" -eq 0 ] || return 1
		if [[ "$xcode_rc" == 2 ]]; then
			[[ "$output" == "tag=" ]] || return 1
			[[ ! -e "$HOME/git-ran" ]] || return 1
		else
			[[ "$output" == "tag=V1.61.0" ]] || return 1
			[[ -e "$HOME/git-ran" ]] || return 1
		fi
	done
}

@test "get_latest_release_tag rejects non-macOS release tags" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
curl() {
	printf '{"tag_name": "V1.60.0-windows"}\n'
}
if get_latest_release_tag; then
	exit 1
fi
EOF

	[ "$status" -eq 0 ]
}

@test "get_latest_release_tag accepts plain macOS release tags" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
curl() {
	printf '{"tag_name": "V1.60.0"}\n'
}
get_latest_release_tag
EOF

	[ "$status" -eq 0 ] || return 1
	[ "$output" = "V1.60.0" ]
}

@test "download_binary names the GitHub download as the cause when the helper cannot be fetched or built" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF2'
set -uo pipefail
mole_source_installer

INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
get_latest_release_tag() { echo "V1.2.3"; }
get_source_version() { echo "1.2.3"; }
build_binary_from_source() { return 1; }
curl_download_with_retry() { return 22; }

rc=0
download_binary "analyze" || rc=$?
echo "RC=$rc"
EOF2

	[[ "$output" == *"RC=1"* ]] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"ERROR:Failed to install analyze binary"* ]] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"github.com did not complete"* && "$output" == *"run mo update again"* ]] || {
		echo "$output"
		return 1
	}
}

@test "a failed source archive download blames the network before the tag" {
	run awk '
		/^[[:space:]]*#/ { next }
		/Could not download Mole \$\{branch\} from GitHub/ { net = NR }
		/confirm the tag exists/ { tag = NR }
		/Check if tag exists/ { stale = 1 }
		END { exit (!net || !tag || tag <= net || stale) }
	' "$PROJECT_ROOT/install.sh"

	[ "$status" -eq 0 ]
}

@test "installer warns instead of uninstalling a Homebrew Mole it did not invoke" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

log_error() { printf 'ERROR:%s\n' "$*"; }
log_warning() { printf 'WARNING:%s\n' "$*"; }
log_info() { :; }
run_install_probe_with_timeout() {
	[[ "$1" == 2 && "$2" == "/usr/bin/sw_vers" ]] || return 98
	printf '14.0\n'
}
INSTALL_DIR="$HOME/manual/bin"
mkdir -p "$INSTALL_DIR" "$HOME/fakebrew/Cellar/mole" "$HOME/fake-bin"
cp "$PROJECT_ROOT/mole" "$INSTALL_DIR/mole"
chmod +x "$INSTALL_DIR/mole"
# The active mole is the manual copy above; brew's Cellar exists separately.
cat > "$HOME/fake-bin/brew" << 'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$BREW_TRACE"
exit 0
STUB
chmod +x "$HOME/fake-bin/brew"
export BREW_TRACE="$HOME/brew.calls"
export PATH="$HOME/manual/bin:$HOME/fake-bin:/usr/bin:/bin"
export HOMEBREW_PREFIX="$HOME/fakebrew"
ACTION=install
OSTYPE=darwin23
check_requirements
printf 'CONTINUED=yes\n'
if [[ -s "$BREW_TRACE" ]]; then
	printf 'BREW_CALLED:%s\n' "$(cat "$BREW_TRACE")"
	exit 1
fi
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"CONTINUED=yes"* ]] || return 1
	[[ "$output" == *"Homebrew"* ]] || return 1
	[[ "$output" == *"brew uninstall --force mole"* ]] || return 1
	[[ "$output" != *"BREW_CALLED"* ]]
}

@test "installer update leaves a Homebrew Mole it did not invoke alone" {
	# `mo update` from a manual copy runs install.sh --update with that copy's
	# directory as --prefix. A keg beside it must stay untouched whichever copy
	# comes first in PATH: handing the run to update_via_homebrew ran brew update
	# and brew upgrade mole on the keg.
	local layout trace
	for layout in manual-first brew-first; do
		trace="$HOME/brew-update-$layout.calls"
		run_installer_update_beside_keg "$layout" "$trace"
		[ "$status" -eq 0 ] || {
			echo "$layout: $output"
			return 1
		}
		# Only the manual-first layout makes check_requirements report the keg.
		if [[ "$layout" == manual-first ]]; then
			[[ "$output" == *"brew uninstall --force mole"* ]] || {
				echo "$layout: $output"
				return 1
			}
		fi
		[[ "$output" == *"Already on latest version, 1.0.0"* ]] || {
			echo "$layout: $output"
			return 1
		}
		[[ ! -s "$trace" ]] || {
			echo "$layout: brew ran: $(tr '\n' ';' < "$trace")"
			return 1
		}
	done

	# Without the launcher this run would write in the target, the keg still
	# updates through Homebrew: the keg's own launcher file, an unrelated file
	# named mole, a stale launcher pinned to a removed keg (#1488), or a link to
	# the manual launcher, which install_files would replace with a file.
	for layout in keg-prefix foreign-mole stale-brew-launcher linked-launcher; do
		trace="$HOME/brew-update-$layout.calls"
		run_installer_update_beside_keg "$layout" "$trace"
		[ "$status" -eq 0 ] || {
			echo "$layout: $output"
			return 1
		}
		grep -qx 'upgrade mole' "$trace" || {
			echo "$layout: no brew upgrade: $output"
			return 1
		}
	done
}

@test "installer allows manual reinstall beside a Homebrew keg when install dir holds the pinned launcher" {
	# Reinstall paths (mo update --force, --nightly, nightly->stable, repair,
	# fallback, self-heal) invoke install.sh with ACTION=install plus --prefix
	# and --config. When Homebrew's mole precedes the manual copy in PATH,
	# check_requirements must allow reinstalling the pinned manual copy while
	# still refusing empty, foreign, or Homebrew-owned target directories.
	local layout trace
	for layout in pinned-manual legacy-double-quoted; do
		trace="$HOME/brew-reinstall-$layout.calls"
		run_installer_check_beside_keg "$layout" "$trace"
		[ "$status" -eq 0 ] || {
			echo "$layout: $output"
			return 1
		}
		[[ "$output" == *"CHECK_PASSED=yes"* ]] || {
			echo "$layout: $output"
			return 1
		}
		[[ "$output" != *"Mole is installed via Homebrew"* ]] || {
			echo "$layout: $output"
			return 1
		}
		[[ ! -s "$trace" ]] || {
			echo "$layout: brew ran: $(tr '\n' ';' < "$trace")"
			return 1
		}
	done

	for layout in empty foreign-mole foreign-pinned foreign-double-quoted keg-prefix keg-pinned keg-symlinked-dir keg-config-pinned brew-bin stale-brew-launcher linked-launcher; do
		trace="$HOME/brew-reinstall-$layout.calls"
		run_installer_check_beside_keg "$layout" "$trace"
		[ "$status" -eq 1 ] || {
			echo "$layout: expected exit 1, got $status: $output"
			return 1
		}
		[[ "$output" == *"Mole is installed via Homebrew"* ]] || {
			echo "$layout: missing Homebrew refusal: $output"
			return 1
		}
		[[ "$output" != *"CHECK_PASSED=yes"* ]] || {
			echo "$layout: unexpectedly passed: $output"
			return 1
		}
		[[ ! -s "$trace" ]] || {
			echo "$layout: brew ran: $(tr '\n' ';' < "$trace")"
			return 1
		}
	done
}

run_installer_check_beside_keg() {
	local layout="$1" trace="$2"
	rm -f "$trace"
	rm -rf "$HOME/manual-reinstall" "$HOME/fakebrew-reinstall" "$HOME/fake-bin-reinstall"
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BREW_TRACE="$trace" LAYOUT="$layout" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

log_error() { printf 'ERROR:%s\n' "$*"; }
log_warning() { printf 'WARNING:%s\n' "$*"; }
log_info() { :; }
run_install_probe_with_timeout() {
	[[ "$1" == 2 && "$2" == "/usr/bin/sw_vers" ]] || return 98
	printf '14.0\n'
}
manual="$HOME/manual-reinstall/bin"
CONFIG_DIR="$HOME/manual-reinstall/config"
keg="$HOME/fakebrew-reinstall/Cellar/mole/1.0.0"
mkdir -p "$manual" "$CONFIG_DIR" "$keg/bin" "$keg/libexec" "$HOME/fakebrew-reinstall/bin" "$HOME/fake-bin-reinstall"
cp "$PROJECT_ROOT/mole" "$keg/libexec/mole"
chmod +x "$keg/libexec/mole"
ln -s ../libexec/mole "$keg/bin/mole"
ln -s ../Cellar/mole/1.0.0/bin/mole "$HOME/fakebrew-reinstall/bin/mole"

pin_reinstall_launcher() {
	local word
	word=$(LC_ALL=C printf '%q' "$2")
	word=${word//\\/\\\\}
	word=${word//&/\\&}
	word=${word//|/\\|}
	cp "$PROJECT_ROOT/mole" "$1"
	/usr/bin/sed -i '' "s|^SCRIPT_DIR=.*|SCRIPT_DIR=$word|" "$1"
	chmod +x "$1"
}

cat > "$HOME/fake-bin-reinstall/brew" << 'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$BREW_TRACE"
exit 0
STUB
chmod +x "$HOME/fake-bin-reinstall/brew"

# Brew-first PATH: `command -v mole` resolves Homebrew's Cellar symlink.
export PATH="$HOME/fakebrew-reinstall/bin:$manual:$HOME/fake-bin-reinstall:/usr/bin:/bin"
export HOMEBREW_PREFIX="$HOME/fakebrew-reinstall"

case "$LAYOUT" in
	pinned-manual)
		pin_reinstall_launcher "$manual/mole" "$CONFIG_DIR"
		INSTALL_DIR="$manual"
		;;
	legacy-double-quoted)
		# Older installers (e.g. V1.55.0) pinned SCRIPT_DIR with double quotes.
		cat > "$manual/mole" << LEGACY
#!/bin/bash
# Mole - Main Entry Point
SCRIPT_DIR="$CONFIG_DIR"
source "\$SCRIPT_DIR/lib/core/common.sh"
VERSION="1.55.0"
LEGACY
		chmod +x "$manual/mole"
		INSTALL_DIR="$manual"
		;;
	empty)
		INSTALL_DIR="$manual"
		;;
	foreign-mole)
		printf '#!/bin/sh\necho not mole\n' > "$manual/mole"
		chmod +x "$manual/mole"
		INSTALL_DIR="$manual"
		;;
	foreign-pinned)
		config_word=$(
			export LC_ALL=C
			printf '%q' "$CONFIG_DIR"
		)
		printf '#!/bin/bash\nSCRIPT_DIR=%s\nVERSION="1.0.0"\necho not mole\n' "$config_word" > "$manual/mole"
		chmod +x "$manual/mole"
		INSTALL_DIR="$manual"
		;;
	foreign-double-quoted)
		printf '#!/bin/bash\nSCRIPT_DIR="%s"\nVERSION="1.55.0"\necho not mole\n' "$CONFIG_DIR" > "$manual/mole"
		chmod +x "$manual/mole"
		INSTALL_DIR="$manual"
		;;
	keg-prefix)
		INSTALL_DIR="$keg/libexec"
		;;
	keg-pinned)
		pin_reinstall_launcher "$keg/libexec/mole" "$CONFIG_DIR"
		INSTALL_DIR="$keg/libexec"
		;;
	keg-symlinked-dir)
		pin_reinstall_launcher "$keg/libexec/mole" "$CONFIG_DIR"
		ln -s "$keg/libexec" "$HOME/manual-reinstall/keg-link"
		INSTALL_DIR="$HOME/manual-reinstall/keg-link"
		;;
	keg-config-pinned)
		CONFIG_DIR="$keg/libexec"
		pin_reinstall_launcher "$manual/mole" "$CONFIG_DIR"
		INSTALL_DIR="$manual"
		;;
	brew-bin)
		INSTALL_DIR="$HOME/fakebrew-reinstall/bin"
		;;
	stale-brew-launcher)
		INSTALL_DIR="$HOME/manual-reinstall/stale"
		mkdir -p "$INSTALL_DIR"
		pin_reinstall_launcher "$INSTALL_DIR/mole" "$HOME/fakebrew-reinstall/Cellar/mole/0.9.0/libexec"
		;;
	linked-launcher)
		pin_reinstall_launcher "$manual/mole" "$CONFIG_DIR"
		INSTALL_DIR="$HOME/manual-reinstall/alias"
		mkdir -p "$INSTALL_DIR"
		ln -s "$manual/mole" "$INSTALL_DIR/mole"
		;;
	*)
		printf 'unknown layout: %s\n' "$LAYOUT" >&2
		exit 2
		;;
esac

ACTION=install
OSTYPE=darwin23
check_requirements
printf 'CHECK_PASSED=yes\n'
EOF
}

run_installer_update_beside_keg() {
	local layout="$1" trace="$2"
	rm -f "$trace"
	rm -rf "$HOME/manual-update" "$HOME/fakebrew-update" "$HOME/fake-bin-update"
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BREW_TRACE="$trace" LAYOUT="$layout" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

log_error() { printf 'ERROR:%s\n' "$*"; }
log_warning() { printf 'WARNING:%s\n' "$*"; }
log_info() { :; }
run_install_probe_with_timeout() {
	[[ "$1" == 2 && "$2" == "/usr/bin/sw_vers" ]] || return 98
	printf '14.0\n'
}
manual="$HOME/manual-update/bin"
CONFIG_DIR="$HOME/manual-update/config"
keg="$HOME/fakebrew-update/Cellar/mole/1.0.0"
mkdir -p "$manual" "$CONFIG_DIR" "$keg/bin" "$keg/libexec" "$HOME/fakebrew-update/bin" "$HOME/fake-bin-update"
cp "$PROJECT_ROOT/mole" "$keg/libexec/mole"
chmod +x "$keg/libexec/mole"
ln -s ../libexec/mole "$keg/bin/mole"
# A launcher pinned the way install_files pins it, sed escaping included.
pin_launcher() {
	local word
	word=$(LC_ALL=C printf '%q' "$2")
	word=${word//\\/\\\\}
	word=${word//&/\\&}
	word=${word//|/\\|}
	cp "$PROJECT_ROOT/mole" "$1"
	/usr/bin/sed -i '' "s|^SCRIPT_DIR=.*|SCRIPT_DIR=$word|" "$1"
	chmod +x "$1"
}
if [[ "$LAYOUT" == stale-brew-launcher ]]; then
	pin_launcher "$HOME/fakebrew-update/bin/mole" "$HOME/fakebrew-update/Cellar/mole/0.9.0/libexec"
else
	ln -s ../Cellar/mole/1.0.0/bin/mole "$HOME/fakebrew-update/bin/mole"
fi
if [[ "$LAYOUT" == foreign-mole ]]; then
	printf '#!/bin/sh\necho not mole\n' > "$manual/mole"
	chmod +x "$manual/mole"
else
	pin_launcher "$manual/mole" "$CONFIG_DIR"
fi
cat > "$HOME/fake-bin-update/brew" << 'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$BREW_TRACE"
exit 0
STUB
chmod +x "$HOME/fake-bin-update/brew"
case "$LAYOUT" in
	brew-first | keg-prefix)
		export PATH="$HOME/fakebrew-update/bin:$manual:$HOME/fake-bin-update:/usr/bin:/bin"
		;;
	*)
		export PATH="$manual:$HOME/fakebrew-update/bin:$HOME/fake-bin-update:/usr/bin:/bin"
		;;
esac
INSTALL_DIR="$manual"
[[ "$LAYOUT" == keg-prefix ]] && INSTALL_DIR="$keg/libexec"
[[ "$LAYOUT" == stale-brew-launcher ]] && INSTALL_DIR="$HOME/fakebrew-update/bin"
if [[ "$LAYOUT" == linked-launcher ]]; then
	INSTALL_DIR="$HOME/manual-update/alias"
	mkdir -p "$INSTALL_DIR"
	ln -s "$manual/mole" "$INSTALL_DIR/mole"
fi
export HOMEBREW_PREFIX="$HOME/fakebrew-update"
# The manual copy is already current, so its update path ends at the version
# check without installing anything.
SOURCE_DIR="$PROJECT_ROOT"
get_installed_version() { printf '1.0.0\n'; }
get_source_version() { printf '1.0.0\n'; }
ACTION=update
OSTYPE=darwin23
perform_update
EOF
}

@test "release verification fetches SHA256SUMS and its attestation once per tag" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer

log_success() { echo "SUCCESS:$*"; }
log_error() { echo "ERROR:$*"; }
start_line_spinner() { :; }
stop_line_spinner() { :; }

analyze_content='analyze-binary'
status_content='status-binary'
analyze_hash=$(printf '%s' "$analyze_content" | shasum -a 256 | awk '{print $1}')
status_hash=$(printf '%s' "$status_content" | shasum -a 256 | awk '{print $1}')

checksums_calls=0
attestation_calls=0
download_release_checksums() {
	checksums_calls=$((checksums_calls + 1))
	printf '%s  analyze-darwin-arm64\n%s  status-darwin-arm64\n' "$analyze_hash" "$status_hash" > "$2"
}
verify_release_attestation() {
	attestation_calls=$((attestation_calls + 1))
	return 0
}
calculate_file_sha256() { shasum -a 256 "$1" | awk '{print $1}'; }

analyze_file="$HOME/analyze-darwin-arm64"
status_file="$HOME/status-darwin-arm64"
printf '%s' "$analyze_content" > "$analyze_file"
printf '%s' "$status_content" > "$status_file"

verify_release_asset_checksum V1.2.3 analyze-darwin-arm64 "$analyze_file"
verify_release_asset_checksum V1.2.3 status-darwin-arm64 "$status_file"
printf 'SAME_TAG_COUNTS=%s,%s\n' "$checksums_calls" "$attestation_calls"

# A different tag is a different checksums file and attestation.
verify_release_asset_checksum V1.2.2 analyze-darwin-arm64 "$analyze_file"
printf 'NEW_TAG_COUNTS=%s,%s\n' "$checksums_calls" "$attestation_calls"

# The cache must not weaken the per-asset checksum comparison.
printf 'tampered' > "$status_file"
if verify_release_asset_checksum V1.2.3 status-darwin-arm64 "$status_file"; then
	printf 'TAMPERED_ACCEPTED\n'
	exit 1
fi
printf 'TAMPER_REJECTED=yes\n'
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"SAME_TAG_COUNTS=1,1"* ]] || return 1
	[[ "$output" == *"NEW_TAG_COUNTS=2,2"* ]] || return 1
	[[ "$output" == *"TAMPER_REJECTED=yes"* ]] || return 1
}

@test "install_files chmods only Mole-installed bin scripts in a shared config dir" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/shared-local"
EXTERNAL_DIR="$HOME/external"
mkdir -p "$SOURCE_DIR/bin" "$CONFIG_DIR/bin" "$CONFIG_DIR/lib" "$INSTALL_DIR" "$EXTERNAL_DIR"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="old"' > "$SOURCE_DIR/mole"
printf '%s\n' '#!/bin/bash' 'echo clean' > "$SOURCE_DIR/bin/clean.sh"
printf '%s\n' '#!/bin/bash' 'echo status' > "$SOURCE_DIR/bin/status.sh"
chmod 644 "$SOURCE_DIR/bin/clean.sh" "$SOURCE_DIR/bin/status.sh"

printf 'unrelated config\n' > "$CONFIG_DIR/bin/unrelated.conf"
chmod 644 "$CONFIG_DIR/bin/unrelated.conf"
printf 'private key\n' > "$CONFIG_DIR/bin/private.key"
chmod 600 "$CONFIG_DIR/bin/private.key"

printf 'external secret\n' > "$EXTERNAL_DIR/secret.dat"
chmod 600 "$EXTERNAL_DIR/secret.dat"
ln -s "$EXTERNAL_DIR/secret.dat" "$CONFIG_DIR/bin/external-link"

resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }

install_files

[[ -x "$CONFIG_DIR/bin/clean.sh" ]] || { echo "clean.sh not executable"; exit 1; }
[[ -x "$CONFIG_DIR/bin/status.sh" ]] || { echo "status.sh not executable"; exit 1; }
[[ "$(/usr/bin/stat -f %Lp "$CONFIG_DIR/bin/unrelated.conf")" == "644" ]] || {
	echo "unrelated.conf mode changed: $(/usr/bin/stat -f %Lp "$CONFIG_DIR/bin/unrelated.conf")"
	exit 1
}
[[ "$(/usr/bin/stat -f %Lp "$CONFIG_DIR/bin/private.key")" == "600" ]] || {
	echo "private.key mode changed: $(/usr/bin/stat -f %Lp "$CONFIG_DIR/bin/private.key")"
	exit 1
}
[[ "$(/usr/bin/stat -f %Lp "$EXTERNAL_DIR/secret.dat")" == "600" ]] || {
	echo "external symlink target mode changed: $(/usr/bin/stat -f %Lp "$EXTERNAL_DIR/secret.dat")"
	exit 1
}
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "install_files does not follow a pre-existing symlink at a Mole bin target" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/shared-local"
EXTERNAL_DIR="$HOME/external"
mkdir -p "$SOURCE_DIR/bin" "$CONFIG_DIR/bin" "$CONFIG_DIR/lib" "$INSTALL_DIR" "$EXTERNAL_DIR"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="old"' > "$SOURCE_DIR/mole"
printf '%s\n' '#!/bin/bash' 'echo new-clean' > "$SOURCE_DIR/bin/clean.sh"
chmod 644 "$SOURCE_DIR/bin/clean.sh"

printf 'keep-secret\n' > "$EXTERNAL_DIR/target.dat"
chmod 600 "$EXTERNAL_DIR/target.dat"
ln -s "$EXTERNAL_DIR/target.dat" "$CONFIG_DIR/bin/clean.sh"

resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }

rc=0
install_files > /dev/null 2>&1 || rc=$?
[[ "$rc" -ne 0 ]] || { echo "expected failure on pre-existing symlink"; exit 1; }
[[ "$(cat "$EXTERNAL_DIR/target.dat")" == "keep-secret" ]] || { echo "external target overwritten"; exit 1; }
[[ "$(/usr/bin/stat -f %Lp "$EXTERNAL_DIR/target.dat")" == "600" ]] || {
	echo "external target mode changed: $(/usr/bin/stat -f %Lp "$EXTERNAL_DIR/target.dat")"
	exit 1
}
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "install_files refuses symlinked CONFIG_DIR/install.sh without touching its target" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/shared-local"
EXTERNAL_DIR="$HOME/external"
mkdir -p "$SOURCE_DIR/bin" "$CONFIG_DIR/bin" "$CONFIG_DIR/lib" "$INSTALL_DIR" "$EXTERNAL_DIR"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="old"' > "$SOURCE_DIR/mole"
printf '%s\n' '#!/bin/bash' 'echo new-installer' > "$SOURCE_DIR/install.sh"
printf '%s\n' '#!/bin/bash' 'echo clean' > "$SOURCE_DIR/bin/clean.sh"

printf 'external-install-secret\n' > "$EXTERNAL_DIR/install-target.dat"
chmod 600 "$EXTERNAL_DIR/install-target.dat"
ln -s "$EXTERNAL_DIR/install-target.dat" "$CONFIG_DIR/install.sh"

resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }

rc=0
install_files > /dev/null 2>&1 || rc=$?
[[ "$rc" -ne 0 ]] || { echo "expected failure on symlinked CONFIG_DIR/install.sh"; exit 1; }
[[ "$(cat "$EXTERNAL_DIR/install-target.dat")" == "external-install-secret" ]] || {
	echo "external install.sh target overwritten"
	exit 1
}
[[ "$(/usr/bin/stat -f %Lp "$EXTERNAL_DIR/install-target.dat")" == "600" ]] || {
	echo "external install.sh target mode changed: $(/usr/bin/stat -f %Lp "$EXTERNAL_DIR/install-target.dat")"
	exit 1
}
[[ ! -e "$INSTALL_DIR/mole" ]] || { echo "launcher was written despite symlink refusal"; exit 1; }
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "installer refuses symlinked CONFIG_DIR/bin without modifying the external directory" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/missing-install-dir"
CONFIG_DIR="$HOME/shared-local"
EXTERNAL_BIN="$HOME/external-bin"
mkdir -p "$SOURCE_DIR/bin" "$CONFIG_DIR/lib" "$EXTERNAL_BIN"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="old"' > "$SOURCE_DIR/mole"
printf '%s\n' '#!/bin/bash' 'echo clean' > "$SOURCE_DIR/bin/clean.sh"
chmod 644 "$SOURCE_DIR/bin/clean.sh"

printf 'unrelated-secret\n' > "$EXTERNAL_BIN/keep.key"
chmod 600 "$EXTERNAL_BIN/keep.key"
ln -s "$EXTERNAL_BIN" "$CONFIG_DIR/bin"

resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }

create_rc=0
(create_directories > /dev/null 2>&1) || create_rc=$?
[[ "$create_rc" -ne 0 ]] || { echo "create_directories accepted symlinked CONFIG_DIR/bin"; exit 1; }
[[ ! -e "$INSTALL_DIR" ]] || { echo "create_directories created INSTALL_DIR before symlink refusal"; exit 1; }

mkdir -p "$INSTALL_DIR"
install_rc=0
install_files > /dev/null 2>&1 || install_rc=$?
[[ "$install_rc" -ne 0 ]] || { echo "install_files accepted symlinked CONFIG_DIR/bin"; exit 1; }

[[ ! -e "$EXTERNAL_BIN/clean.sh" ]] || { echo "clean.sh copied into external directory"; exit 1; }
[[ "$(cat "$EXTERNAL_BIN/keep.key")" == "unrelated-secret" ]] || { echo "external file changed"; exit 1; }
[[ "$(/usr/bin/stat -f %Lp "$EXTERNAL_BIN/keep.key")" == "600" ]] || {
	echo "external file mode changed: $(/usr/bin/stat -f %Lp "$EXTERNAL_BIN/keep.key")"
	exit 1
}
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "install_files refuses a directory colliding with CONFIG_DIR/install.sh without modifying launcher" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/shared-local"
mkdir -p "$SOURCE_DIR/bin" "$CONFIG_DIR/bin" "$CONFIG_DIR/lib" "$CONFIG_DIR/install.sh" "$INSTALL_DIR"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="old"' 'new launcher' > "$SOURCE_DIR/mole"
printf '%s\n' '#!/bin/bash' 'echo new-installer' > "$SOURCE_DIR/install.sh"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR=/pinned/old' 'old launcher' > "$INSTALL_DIR/mole"

resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }

rc=0
install_files > /dev/null 2>&1 || rc=$?
[[ "$rc" -ne 0 ]] || { echo "expected failure on directory colliding with CONFIG_DIR/install.sh"; exit 1; }
grep -qx 'old launcher' "$INSTALL_DIR/mole" || { echo "launcher was modified despite directory collision"; exit 1; }
[[ ! -e "$CONFIG_DIR/install.sh/install.sh" ]] || { echo "install.sh copied inside colliding directory"; exit 1; }
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "install_files tolerates empty source bin and lib dirs under nullglob and set -u" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
shopt -s nullglob
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
mkdir -p "$SOURCE_DIR/bin" "$SOURCE_DIR/lib" "$CONFIG_DIR/bin" "$CONFIG_DIR/lib" "$INSTALL_DIR"
printf '%s\n' '#!/bin/bash' 'SCRIPT_DIR="old"' > "$SOURCE_DIR/mole"
resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }
install_files
[[ -x "$INSTALL_DIR/mole" ]] || exit 1
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "install lock without a controlling terminal reports only the admin refusal and retry" {
	run python3 - "$PROJECT_ROOT" <<'PY'
import subprocess
import sys

script = r"""
set -euo pipefail
source "$1/install.sh"
INSTALL_DIR=/usr/bin
[[ "$EUID" != 0 && ! -w "$INSTALL_DIR" ]] || exit 88
install_lock_has_unsafe_ancestor() { return 1; }
install_lock_command() { return 1; }
install_lock_prepare_dir() { exit 89; }
sudo() { exit 90; }
# Exercise the real terminal redirection with all privileged operations stubbed.
MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 acquire_install_lock || {
    [[ "$INSTALL_LOCK_FAILURE" == no_admin ]] || exit 91
    report_install_lock_failure
    exit 1
}
exit 92
"""
p = subprocess.run(
    ["/bin/bash", "--noprofile", "--norc", "-c", script, "bash", sys.argv[1]],
    start_new_session=True, input="", text=True, capture_output=True, timeout=5,
)
lines = p.stdout.splitlines()
if (p.returncode != 1 or p.stderr or len(lines) != 2
        or "Admin access to /usr/bin" not in lines[0]
        or "sudo -v && mo update" not in lines[1]):
    sys.exit(f"status={p.returncode} stdout={p.stdout!r} stderr={p.stderr!r}")
PY
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "resolve_source_dir verifies release mole-source tarball and aborts on checksum mismatch" {
	mkdir -p "$HOME/standalone"
	cp "$PROJECT_ROOT/install.sh" "$HOME/standalone/install.sh"
	run env HOME="$HOME" STANDALONE_INSTALLER="$HOME/standalone/install.sh" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$STANDALONE_INSTALLER"
VERBOSE=1
GREEN='' BLUE='' YELLOW='' RED='' NC=''
ICON_SUCCESS='ok' ICON_ERROR='err'
start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
verify_release_attestation() { return 2; }
installer_git_runs_quietly() { echo "GIT_FALLBACK_CALLED"; return 1; }

# Build a real release source tarball fixture.
fixture_stage="$HOME/tar-stage"
mkdir -p "$fixture_stage/Mole-V1.2.3"
printf 'VERSION="1.2.3"\n' > "$fixture_stage/Mole-V1.2.3/mole"
tar -czf "$HOME/good.tar.gz" -C "$fixture_stage" Mole-V1.2.3
good_hash=$(shasum -a 256 "$HOME/good.tar.gz" | awk '{print $1}')

# Case 1: valid checksum extracts verified release archive without touching mutable archive URL.
SOURCE_DIR=""
MOLE_VERSION="V1.2.3"
curl() {
    local out="" url=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o) out="$2"; shift 2 ;;
            http*) url="$1"; shift ;;
            *) shift ;;
        esac
    done
    case "$url" in
        */releases/download/V1.2.3/mole-source-V1.2.3.tar.gz) cp "$HOME/good.tar.gz" "$out" ;;
        */releases/download/V1.2.3/SHA256SUMS) printf '%s  mole-source-V1.2.3.tar.gz\n' "$good_hash" > "$out" ;;
        */archive/refs/tags/*) echo "MUTABLE_ARCHIVE_CALLED"; return 1 ;;
        *) return 22 ;;
    esac
}
resolve_source_dir
[[ -f "$SOURCE_DIR/mole" ]] || exit 1
echo "CASE1_OK"

# Case 2: checksum mismatch aborts without falling back to mutable archive or git clone.
if (
    SOURCE_DIR=""
    INSTALL_CHECKSUMS_TAG=""
    INSTALL_CHECKSUMS_FILE=""
    MOLE_VERSION="V1.2.4"
    curl() {
        local out="" url=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -o) out="$2"; shift 2 ;;
                http*) url="$1"; shift ;;
                *) shift ;;
            esac
        done
        case "$url" in
            */releases/download/V1.2.4/mole-source-V1.2.4.tar.gz) cp "$HOME/good.tar.gz" "$out" ;;
            */releases/download/V1.2.4/SHA256SUMS) printf '%064d  mole-source-V1.2.4.tar.gz\n' 0 > "$out" ;;
            */archive/refs/tags/*) echo "MUTABLE_ARCHIVE_CALLED"; return 1 ;;
            *) return 22 ;;
        esac
    }
    resolve_source_dir
); then
    echo "CASE2_UNEXPECTED_PASS"
    exit 1
fi
echo "CASE2_BLOCKED"
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"CASE1_OK"* ]] || return 1
	[[ "$output" == *"CASE2_BLOCKED"* ]] || return 1
	[[ "$output" != *"MUTABLE_ARCHIVE_CALLED"* ]] || return 1
	[[ "$output" != *"GIT_FALLBACK_CALLED"* ]] || return 1
}

@test "download_binary refuses build_binary_from_source on download failure when MOLE_REQUIRE_ATTESTATION=1" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_REQUIRE_ATTESTATION=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mole_source_installer
INSTALL_DIR="$HOME/install"
CONFIG_DIR="$HOME/config"
SOURCE_DIR="$HOME/source"
VERBOSE=1
start_line_spinner() { :; }
stop_line_spinner() { :; }
log_success() { echo "SUCCESS:$*"; }
log_warning() { echo "WARNING:$*"; }
log_error() { echo "ERROR:$*"; }
get_latest_release_tag() { echo "V1.2.3"; }
curl_download_with_retry() { return 22; }
build_binary_from_source() { echo "SOURCE_BUILD_INVOKED"; return 0; }

if download_binary "analyze"; then
    echo "UNEXPECTED_SUCCESS"
    exit 1
fi
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" != *"SOURCE_BUILD_INVOKED"* ]] || return 1
	[[ "$output" == *"MOLE_REQUIRE_ATTESTATION=1 set; refusing unverified local source build"* ]] || return 1
}

@test "resolve_source_dir fails closed under MOLE_REQUIRE_ATTESTATION=1 when tag lookup fails or branch is main" {
	mkdir -p "$HOME/standalone"
	cp "$PROJECT_ROOT/install.sh" "$HOME/standalone/install.sh"
	run env HOME="$HOME" STANDALONE_INSTALLER="$HOME/standalone/install.sh" MOLE_REQUIRE_ATTESTATION=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$STANDALONE_INSTALLER"
log_error() { echo "ERROR:$*"; }
log_warning() { echo "WARNING:$*"; }
get_latest_release_tag() { return 1; }
get_latest_release_tag_from_git() { return 1; }

if ( SOURCE_DIR="" MOLE_VERSION="" resolve_source_dir ); then
    echo "TAG_FALLBACK_ALLOWED"
    exit 1
fi
if ( SOURCE_DIR="" MOLE_VERSION="main" resolve_source_dir ); then
    echo "MAIN_ALLOWED"
    exit 1
fi
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"refusing fallback to unverified main because MOLE_REQUIRE_ATTESTATION=1"* ]] || return 1
	[[ "$output" == *"MOLE_REQUIRE_ATTESTATION=1 requires a released version tag, not main"* ]] || return 1
}

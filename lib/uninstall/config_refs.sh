#!/bin/bash
# Read-only hints for configuration paths that refer to this completed removal.
# Never print configuration contents: they can contain credentials on the same line.
_uninstall_scan_configuration_references() {
    run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" /usr/bin/perl - "$HOME" "$@" << 'PERL'
use strict;
use warnings;
use Cwd qw(realpath);
use Fcntl qw(O_RDONLY O_NOFOLLOW S_ISREG);
my $home = shift @ARGV;
my $physical_home = realpath($home);
exit 0 unless defined $physical_home;
my @needles;
for my $path (@ARGV) {
    next unless $path =~ m{^/} && length($path) > 1;
    next if -e $path || -l $path;
    push @needles, $path;
    if (index($path, "$home/") == 0) {
        my $relative = substr($path, length($home) + 1);
        push @needles, "~/$relative", '$HOME/' . $relative, '${HOME}/' . $relative;
    }
}
exit 0 unless @needles;
my @configs = qw(.zshrc .zprofile .zshenv .bashrc .bash_profile .profile
    .config/fish/config.fish
    .claude/settings.json .claude.json .codex/hooks.json .codex/config.toml
    .cursor/hooks.json .cursor/mcp.json .gemini/settings.json);
for my $relative (@configs) {
    my $path = "$home/$relative";
    my @before = lstat($path);
    next unless @before && S_ISREG($before[2]) && $before[7] <= 1048576;
    my $resolved = realpath($path);
    next unless defined($resolved) && index($resolved, "$physical_home/") == 0;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or next;
    my @opened = stat($file);
    next unless @opened && S_ISREG($opened[2]) && $opened[0] == $before[0] && $opened[1] == $before[1];
    my $text = '';
    my $read = read($file, $text, 1048577);
    my @after = stat($file);
    close $file;
    next unless defined($read) && $read == $before[7] && $read <= 1048576 && index($text, "\0") < 0;
    next unless @after && $after[7] == $before[7] && $after[9] == $before[9];
    my $number = 0;
    for my $line (split /\n/, $text) {
        ++$number;
        $line =~ s{\\/}{/}g;
        for my $needle (@needles) {
            if ($line =~ /(?<![A-Za-z0-9_.\/-])\Q$needle\E(?=$|[\/\s"'\)\],;}])/ ) {
                my $display = "~/$relative";
                $display =~ s/([\x00-\x1f\x7f])/sprintf('\\x%02x', ord($1))/ge;
                print "$display:$number\n";
                last;
            }
        }
    }
}
PERL
}

uninstall_configuration_references() {
    [[ $# -gt 0 && -x /usr/bin/perl ]] || return 0
    local mentions="" rc=0
    mentions=$(_uninstall_scan_configuration_references "$@") || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 && -n "$mentions" ]] || return 0
    printf '\nConfiguration references kept (review manually):\n%s\n' "$mentions"
}

# The two bin directories are explicit inputs, never taken from PATH. Only
# direct symlinks can have unrelated names; never open arbitrary scripts.
_uninstall_scan_cli_launchers() {
    run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" /usr/bin/perl - "$@" << 'PERL'
use strict;
use warnings;
use Errno qw(ENOENT);
use Fcntl qw(O_RDONLY O_NOFOLLOW O_NONBLOCK S_ISLNK S_ISREG);
my @bins = grep { !-l $_ && -d $_ } splice @ARGV, 0, 2;
my $executable = qr/[A-Za-z0-9_][A-Za-z0-9_.+ -]*/;

# Accept only a complete, literal forwarding script, never a mention in a
# comment, a shell expansion, or one command out of a larger script.
sub wrapper_target {
    my ($path, $before) = @_;
    return unless S_ISREG($before->[2]) && $before->[7] <= 4096 && ($before->[2] & 0111);
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return;
    my @opened = stat($file);
    return unless @opened && S_ISREG($opened[2]) && $opened[0] == $before->[0] && $opened[1] == $before->[1];
    my $bytes = read($file, my $script, 4097);
    return unless defined($bytes) && $bytes == $before->[7];
    my ($quote, $target) = $script =~ m{
        \A\#!/bin/(?:ba|z)?sh\n
        [ \t]*(?:exec[ \t]+)?(["']?)(/[A-Za-z0-9_./+ -]+)\1
        [ \t]+"\$\@"[ \t]*\n?\z
    }x;
    return unless defined($target) && (length($quote) || $target !~ / /);
    return $target;
}

my %removed;
for my $app (@ARGV) {
    my ($stem) = $app =~ m{\A/(?:[A-Za-z0-9_.+ -]+/)*([A-Za-z0-9][A-Za-z0-9_.+ -]*)\.app\z}i;
    next unless defined($stem) && $app !~ m{/\.\.?/};
    next if lstat($app) || $! != ENOENT;
    $removed{$app} = $stem;
}
exit 0 unless %removed;

for my $bin (@bins) {
    my %reported;
    my $probe = sub {
        my ($name, $app) = @_;
        my $path = "$bin/$name";
        my @info = lstat($path);
        return unless @info && !$reported{"$info[0]:$info[1]"};
        my $target;
        if (S_ISLNK($info[2])) {
            $target = readlink($path);
            return unless defined $target;
            # OrbStack and VS Code install aliases such as docker and code.
            # Match the literal link text, not a chain through another tool.
            ($app) = $target =~ m{\A(.+)/Contents/(?:MacOS/(?:x?bin/)?|Resources/app/bin/)$executable\z};
            return unless defined($app) && exists $removed{$app};
        } else {
            return unless defined $app;
            $target = wrapper_target($path, \@info);
            return unless defined($target) && $target =~ m{\A\Q$app\E/Contents/MacOS/$executable\z};
        }
        my @after = lstat($path);
        return unless @after && $after[0] == $info[0] && $after[1] == $info[1]
            && $after[7] == $info[7] && $after[9] == $info[9];
        return if lstat($app) || $! != ENOENT;
        $reported{"$info[0]:$info[1]"} = 1;
        print "  $path -> $target\n";
    };

    # Preserve exact-name probes even when the directory cannot be listed.
    for my $app (@ARGV) {
        next unless exists $removed{$app};
        my $stem = $removed{$app};
        $probe->(lc($stem), $app);
        $probe->($stem, $app) if lc($stem) ne $stem;
    }
    # One non-recursive pass per directory for the entire removal batch.
    opendir(my $dir, $bin) or next;
    while (1) {
        $! = 0;
        my $name = readdir($dir);
        exit 1 if !defined($name) && $!;  # Discard a partial result on a read error.
        last unless defined $name;
        next unless $name =~ /\A[A-Za-z0-9_][A-Za-z0-9_.+-]*\z/;
        $probe->($name);
    }
    closedir($dir) or exit 1;
}
PERL
}

# shellcheck disable=SC2154  # Results and plans belong to batch_uninstall_applications.
_batch_report_configuration_references() {
    is_uninstall_dry_run && return 0
    [[ ${#success_items[@]} -gt 0 ]] || return 0
    # Only removed apps qualify, never a same-named data directory. Keep
    # launcher hints separate from both the deletion plan and config scan.
    if [[ -x /usr/bin/perl ]]; then
        local launchers="" rc=0
        launchers=$(_uninstall_scan_cli_launchers /usr/local/bin /opt/homebrew/bin "${success_items[@]}") || rc=$?
        mole_rc_signal "$rc" && return "$rc"
        if [[ $rc -eq 0 && -n "$launchers" ]]; then
            printf '\nCLI launchers kept (review manually):\n%s\n' "$launchers"
        fi
    fi
    local -a paths=("${success_items[@]}")
    local detail name app id total encoded remainder path
    for detail in "${app_details[@]}"; do
        IFS='|' read -r name app id total encoded remainder <<< "$detail"
        mole_identity_in_list "$app" "${success_items[@]}" || continue
        while IFS= read -r path; do
            [[ -n "$path" && ! -e "$path" && ! -L "$path" ]] || continue
            paths+=("$path")
        done < <(decode_file_list "$encoded" "$name")
    done
    uninstall_configuration_references "${paths[@]}"
}

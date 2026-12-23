#!/usr/bin/env perl

use Modern::Perl;
use Test::More;
use FindBin;
use Cwd qw(abs_path);
use IPC::Open3;
use IO::Select;
use Symbol qw(gensym);

my $root = abs_path("$FindBin::Bin/..");

my $packaged =
    "$root/Koha/Plugin/Com/ByWaterSolutions/"
    . "SquareTerminal/cash-sync.pl";

my $legacy = "$root/scripts/cash-sync.pl";

ok(-f $packaged, 'Packaged worker exists');
ok(-f $legacy, 'Compatibility launcher exists');

sub run_worker {
    my ($script, $environment, @args) = @_;

    local %ENV = %ENV;

    delete @ENV{qw(REQUEST_METHOD GATEWAY_INTERFACE)};

    for my $key (keys %{$environment}) {
        $ENV{$key} = $environment->{$key};
    }

    my $stderr = gensym;

    my @include_paths =
        map { "-I$_" }
        grep { !ref($_) }
        @INC;

    my $pid = open3(
        my $stdin,
        my $stdout,
        $stderr,
        $^X,
        "-I$root",
        @include_paths,
        $script,
        @args,
    );

    close $stdin;

    my $selector = IO::Select->new(
        $stdout,
        $stderr,
    );

    my $stdout_fd = fileno($stdout);

    my ($output, $errors) = ('', '');

    while ($selector->count) {
        for my $handle ($selector->can_read) {
            my $bytes = sysread(
                $handle,
                my $buffer,
                4096,
            );

            die 'Unable to read worker output'
                unless defined $bytes;

            if (!$bytes) {
                $selector->remove($handle);
                close $handle;
                next;
            }

            if (fileno($handle) == $stdout_fd) {
                $output .= $buffer;
            }
            else {
                $errors .= $buffer;
            }
        }
    }

    waitpid($pid, 0);

    return {
        exit_code => $? >> 8,
        signal    => $? & 127,
        stdout    => $output,
        stderr    => $errors,
    };
}

my $direct = run_worker(
    $packaged, {}, '--help'
);

my $compatibility = run_worker(
    $legacy, {}, '--help'
);

is($direct->{exit_code}, 0,
    'Packaged worker help succeeds');

is($compatibility->{exit_code}, 0,
    'Compatibility launcher help succeeds');

is($direct->{signal}, 0,
    'Packaged worker not terminated by signal');

is($compatibility->{signal}, 0,
    'Compatibility launcher not terminated by signal');

like($direct->{stdout}, qr/--dry-run/,
    'Dry-run option documented');

like($direct->{stdout}, qr/--queue-only/,
    'Queue-only option documented');

like($direct->{stdout}, qr/--sync/,
    'Synchronization option documented');

is(
    $compatibility->{stdout},
    $direct->{stdout},
    'Both entry points provide identical help',
);

for my $script ($packaged, $legacy) {
    for my $environment (
        { REQUEST_METHOD => 'GET' },
        { REQUEST_METHOD => 'POST' },
        { GATEWAY_INTERFACE => 'CGI/1.1' },
    ) {
        my $result = run_worker(
            $script,
            $environment,
            '--dry-run',
        );

        isnt(
            $result->{exit_code},
            0,
            'Web execution rejected',
        );

        like(
            $result->{stderr},
            qr/requires command-line execution/,
            'Command-line restriction enforced',
        );
    }
}

done_testing();

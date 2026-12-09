#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use Test::More;
use IPC::Open3;
use Symbol qw(gensym);
use IO::Select;
use JSON::PP qw(decode_json);

use Koha::Database;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;

my $dbh = Koha::Database->new->schema->storage->dbh;

my ($database) = $dbh->selectrow_array('SELECT DATABASE()');

BAIL_OUT('This test must run against the kohadev database')
    unless $database eq 'koha_kohadev';

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

BAIL_OUT('Square Terminal plugin must be enabled')
    unless $plugin->is_enabled;

BAIL_OUT('Cash synchronization must be disabled for this test')
    if $plugin->retrieve_data('EnableCashSync');

my $table = $plugin->get_qualified_table_name('cash_payments');

my ($before) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table`"
);

sub run_cli {
    my (@args) = @_;

    my $stderr = gensym;

    my $pid = open3(
        my $stdin,
        my $stdout,
        $stderr,
        $^X,
        "-I$FindBin::Bin/..",
        '-I/kohadevbox/koha',
        "$FindBin::Bin/cash-sync.pl",
        @args,
    );

    close $stdin;

    my $selector = IO::Select->new($stdout, $stderr);

    my $output = '';
    my $errors = '';

    while ($selector->count) {
        for my $handle ($selector->can_read) {
            my $bytes = sysread($handle, my $buffer, 4096);

            die 'Unable to read worker output'
                unless defined $bytes;

            if ($bytes == 0) {
                $selector->remove($handle);
                close $handle;
                next;
            }

            if ($handle == $stdout) {
                $output .= $buffer;
            }
            else {
                $errors .= $buffer;
            }
        }
    }

    waitpid($pid, 0);

    my $status = $?;

    return {
        exit_code => $status >> 8,
        signal    => $status & 127,
        stdout    => $output,
        stderr    => $errors,
    };
}

my $result = run_cli('--help');

is($result->{exit_code}, 0, 'Help exits successfully');

like(
    $result->{stdout} . $result->{stderr},
    qr/--dry-run/,
    'Help documents dry-run mode'
);

like(
    $result->{stdout} . $result->{stderr},
    qr/--queue-only/,
    'Help documents queue-only mode'
);

like(
    $result->{stdout} . $result->{stderr},
    qr/--sync/,
    'Help documents synchronization mode'
);

my @invalid = (
    [ '--limit', '0' ],
    [ '--limit', '101' ],
    [ '--limit', '-1' ],
    [ '--limit', 'abc' ],
    [ '--dry-run', '--sync' ],
    [ '--queue-only', '--sync' ],
    [ '--dry-run', '--queue-only' ],
    [ '--invalid-option' ],
    [ '--syn' ],
    [ '--SYNC' ],
    [ 'unexpected-argument' ],
);

for my $args (@invalid) {
    $result = run_cli(@{$args});

    is(
        $result->{exit_code},
        2,
        'Invalid arguments rejected: ' . join(' ', @{$args})
    );
}

$result = run_cli();

is($result->{exit_code}, 0, 'Default execution succeeds');

my $data = decode_json($result->{stdout});

is($data->{mode}, 'dry-run', 'Default mode is read-only');

is($data->{preview}->{enabled}, 0, 'Disabled configuration respected');

is($data->{preview}->{count}, 0, 'No eligible payments returned');

is_deeply(
    $data->{preview}->{candidates},
    [],
    'Disabled preview contains no candidates'
);

$result = run_cli('--dry-run', '--limit', '5');

is($result->{exit_code}, 0, 'Explicit dry-run succeeds');

$data = decode_json($result->{stdout});

is($data->{mode}, 'dry-run', 'Explicit dry-run mode reported');

is($data->{preview}->{count}, 0, 'Explicit dry-run returns no payments');

$result = run_cli('--queue-only', '--limit', '5');

is($result->{exit_code}, 0, 'Queue-only mode succeeds');

$data = decode_json($result->{stdout});

is($data->{mode}, 'queue-only', 'Queue-only mode reported');

is($data->{queue}->{enabled}, 0, 'Queue-only respects disabled configuration');

is($data->{queue}->{queued}, 0, 'No payments queued');

$result = run_cli('--sync', '--limit', '5');

is($result->{exit_code}, 0, 'Disabled synchronization exits successfully');

$data = decode_json($result->{stdout});

is($data->{mode}, 'sync', 'Synchronization mode reported');

is($data->{queue}->{enabled}, 0, 'Synchronization respects disabled configuration');

is($data->{queue}->{queued}, 0, 'Synchronization queues nothing');

ok(
    !exists $data->{submission},
    'Submission worker is not invoked when synchronization is disabled'
);

my ($after) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table`"
);

is($after, $before, 'CLI tests leave synchronization ledger unchanged');

done_testing();

#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use File::Temp qw(tempdir);
use IPC::Open3;
use IO::Select;
use Symbol qw(gensym);
use lib "$FindBin::Bin/../t/lib";
use SquareTerminal::CashTestFixture;
use YAML qw(Dump);
use Mojo::JSON qw(decode_json);
use Koha::Database;
use UUID;

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my $cash_payments =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments->new(
        plugin => $plugin,
    );

my $dbh = $cash_payments->{dbh};

my ($database) = $dbh->selectrow_array('SELECT DATABASE()');

BAIL_OUT('This test must run against the kohadev database')
    unless $database eq 'koha_kohadev';

my $real_table =
    $plugin->get_qualified_table_name('cash_payments');

my $real_before = $dbh->selectall_arrayref(
    "SELECT * FROM `$real_table` ORDER BY id",
    { Slice => {} },
);

my $fixture = SquareTerminal::CashTestFixture->create_isolated(
    dbh          => $dbh,
    source_table => $real_table,
);

my $table = $fixture->{ledger_table};

my $purchase_id = $fixture->{purchase_id};
my $payment_id  = $fixture->{payment_id};

my $original_get_table = $plugin->can(
    'get_qualified_table_name'
);

my $test_error;

my $uuid;
my $suffix;

UUID::generate($uuid);
UUID::unparse($uuid, $suffix);

my %stored = (
    EnableCashSync         => 1,
    SquareAccessToken      => "TEST_SUBMISSION_$suffix",
    SquareEnvironment      => 'production',
    Currency               => 'USD',
    SquareVersion          => '2025-01-23',
    CashLocationMapping    => Dump({ $fixture->{register_id} => 'TEST_LOCATION' }),
    CashRegisterBoundaries => Dump({ $fixture->{register_id} => $fixture->{boundary} }),
);

$stored{CashConfigFingerprint} =
    $plugin->_cash_config_fingerprint(
        token       => $stored{SquareAccessToken},
        environment => $stored{SquareEnvironment},
        currency    => $stored{Currency},
        version     => $stored{SquareVersion},
    );

my $fingerprint = $stored{CashConfigFingerprint};

my $second_dbh = $dbh->clone({
    RaiseError => 1,
    PrintError => 0,
    AutoCommit => 1,
});


my $token = $stored{SquareAccessToken};

my @saved_keys = qw(
    EnableCashSync
    AllowProductionCashSync
    PauseCashSync
    EmergencyCashStop
    SquareEnvironment
    CashLocationMapping
    CashRegisterBoundaries
);

my %saved_configuration = map {
    $_ => $plugin->retrieve_data($_)
} @saved_keys;

my $tempdir = tempdir(CLEANUP => 1);
my $wrapper = "$tempdir/mock-cash-cli.pl";

open my $fh, '>', $wrapper
    or die "Cannot create temporary wrapper: $!";

print {$fh} <<'WRAPPER';
use Modern::Perl;

use YAML qw(Dump);
use Koha::Database;
use LWP::UserAgent;

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API;

my $worker = shift @ARGV;
my $token = shift @ARGV;
my $scenario = shift @ARGV;
my $register_id = shift @ARGV;
my $boundary = shift @ARGV;
my $purchase_id = shift @ARGV;
my $payment_id = shift @ARGV;
my $ledger = shift @ARGV;

die 'Unexpected isolated ledger'
    unless $ledger =~ /^sqcash_test_[a-f0-9]{16}$/;

for my $id ($register_id, $boundary, $purchase_id, $payment_id) {
    die 'Invalid fixture ID' unless $id =~ /^\d+$/;
}

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my %stored = (
    __ENABLED__            => 1,
    EnableCashSync         => 1,
    SquareAccessToken      => $token,
    SquareEnvironment      => 'production',
    AllowProductionCashSync => 0,
    Currency               => 'USD',
    SquareVersion          => '2025-01-23',
    CashLocationMapping    => Dump({ $register_id => 'TEST_LOCATION' }),
    CashRegisterBoundaries => Dump({ $register_id => $boundary }),
    PauseCashSync          => 0,
    EmergencyCashStop      => 0,
);

$stored{PauseCashSync} = 1
    if $scenario eq 'paused';

$stored{EmergencyCashStop} = 1
    if $scenario eq 'stopped';

$stored{AllowProductionCashSync} = 1
    if $scenario =~ /^(authorized|paused|stopped)$/;

$stored{CashConfigFingerprint} =
    $plugin->_cash_config_fingerprint(
        token       => $stored{SquareAccessToken},
        environment => $stored{SquareEnvironment},
        currency    => $stored{Currency},
        version     => $stored{SquareVersion},
    );

my $original_retrieve =
    $plugin->can('retrieve_data')
        or die 'Unable to resolve original retrieve_data method';

my $original_table =
    $plugin->can('get_qualified_table_name')
        or die 'Unable to resolve original table method';

{
    no warnings qw(redefine once);

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::get_qualified_table_name =
        sub {
            my ($self, $name) = @_;

            return $ledger if $name eq 'cash_payments';

            return $original_table->(@_);
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::retrieve_data =
        sub {
            my ($self, $key) = @_;

            return $stored{$key}
                if exists $stored{$key};

            return $original_retrieve->(@_);
        };

    # Additional protection against accidental HTTP requests.
    local *LWP::UserAgent::request = sub {
        die 'Real HTTP requests are prohibited during CLI testing';
    };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API::_square_request =
        sub {
            my %args = @_;

            print STDERR "MOCK_SQUARE_REQUEST\n";

            die 'Unexpected API request'
                unless $scenario eq 'authorized';

            die 'Unexpected environment'
                unless $args{environment} eq 'production';

            die 'Unexpected API endpoint'
                unless $args{path} eq '/v2/payments';

            die 'Unexpected HTTP method'
                unless $args{method} eq 'POST';

            my $payload = $args{payload};

            my $reference = $payload->{reference_id};

            die 'Unexpected payment reference'
                unless $reference =~ /^koha-($purchase_id|$payment_id)$/;

            my $accountline = $1;

            my $amount = $accountline == $purchase_id
                ? $payload->{amount_money}->{amount}
                : 999;

            return {
                ok     => 1,
                status => 200,
                json   => {
                    payment => {
                        id           => "MOCK_CLI_$accountline",
                        status       => 'COMPLETED',
                        source_type  => 'CASH',
                        location_id  => $payload->{location_id},
                        amount_money => {
                            amount   => $amount,
                            currency => 'USD',
                        },
                    },
                },
            };
        };

    # The actual worker calls exit(), so the wrapper
    # inherits its real command-line exit status.
    do $worker;

    die "Worker returned unexpectedly: $@ $!";
}
WRAPPER

close $fh;

sub run_cli {
    my ($scenario, @args) = @_;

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
        @include_paths,
        $wrapper,
        "$FindBin::Bin/../Koha/Plugin/Com/ByWaterSolutions/SquareTerminal/cash-sync.pl",
        $token,
        $scenario,
        $fixture->{register_id},
        $fixture->{boundary},
        $fixture->{purchase_id},
        $fixture->{payment_id},
        $table,
        @args,
    );

    close $stdin;

    my $selector = IO::Select->new($stdout, $stderr);

    my $stdout_fd = fileno($stdout);
    my $output = '';
    my $errors = '';

    while ($selector->count) {
        for my $handle ($selector->can_read) {
            my $bytes = sysread($handle, my $buffer, 4096);

            die 'Unable to read CLI output'
                unless defined $bytes;

            if ($bytes == 0) {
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

    my $status = $?;

    if ($status & 127) {
        die sprintf(
            "CLI subprocess terminated by signal %d. STDERR: %s",
            $status & 127,
            $errors,
        );
    }

    my $api_calls = () = $errors =~ /MOCK_SQUARE_REQUEST/g;

    return {
        exit_code => $status >> 8,
        signal    => $status & 127,
        stdout    => $output,
        stderr    => $errors,
        api_calls => $api_calls,
    };
}


{
    my $success = eval {

        my $result = run_cli('unauthorized', '--dry-run');

        is($result->{exit_code}, 0, 'Unauthorized production preview succeeds');

        my $data = decode_json($result->{stdout});

        is($data->{preview}->{count}, 2, 'Production preview identifies both payments');

        is($result->{api_calls}, 0, 'Production preview makes no API requests');

        for my $mode ('--queue-only', '--sync') {

            for my $scenario (
                ['unauthorized'],
                ['unauthorized', '--allow-production'],
                ['authorized'],
            ) {
                my ($state, @flags) = @{$scenario};

                $result = run_cli($state, $mode, @flags);

                is(
                    $result->{exit_code},
                    1,
                    "$mode rejects incomplete production authorization"
                );

                is($result->{api_calls}, 0, 'Rejected CLI makes no API request');
            }
        }

        my ($count) = $dbh->selectrow_array(
            "SELECT COUNT(*) FROM `$table`"
        );

        is($count, 0, 'Rejected CLI runs leave ledger empty');

        $result = run_cli(
            'authorized',
            '--queue-only',
            '--allow-production',
        );

        is($result->{exit_code}, 0, 'Authorized production queue-only succeeds');

        $data = decode_json($result->{stdout});

        is($data->{queue}->{queued}, 2, 'Production CLI queues both payments');

        is($result->{api_calls}, 0, 'Queue-only makes no Square requests');

        my $before = $dbh->selectall_arrayref(
            "SELECT * FROM `$table` ORDER BY id",
            { Slice => {} },
        );

        $result = run_cli('authorized', '--sync');

        is($result->{exit_code}, 1, 'Queued production records still require CLI flag');

        is($result->{api_calls}, 0, 'Missing flag prevents all API requests');

        is_deeply(
            $dbh->selectall_arrayref(
                "SELECT * FROM `$table` ORDER BY id",
                { Slice => {} },
            ),
            $before,
            'Unauthorized CLI preserves existing queue'
        );

        $result = run_cli(
            'paused',
            '--sync',
            '--allow-production',
        );

        is($result->{exit_code}, 0, 'Paused production CLI succeeds');

        $data = decode_json($result->{stdout});

        ok($data->{submission}->{paused}, 'Production pause reported');

        is($result->{api_calls}, 0, 'Paused production CLI makes no API requests');

        $result = run_cli(
            'stopped',
            '--sync',
            '--allow-production',
        );

        is($result->{exit_code}, 0, 'Emergency-stopped production CLI succeeds');

        $data = decode_json($result->{stdout});

        ok($data->{submission}->{emergency_stopped}, 'Production emergency stop reported');

        is($result->{api_calls}, 0, 'Stopped production CLI makes no API requests');

        $result = run_cli(
            'authorized',
            '--sync',
            '--allow-production',
            '--limit', '1',
        );

        is($result->{exit_code}, 0, 'Authorized production CLI submits successfully');

        $data = decode_json($result->{stdout});

        is($data->{submission}->{processed}, 1, 'Production CLI respects batch limit');

        is($result->{api_calls}, 1, 'Exactly one mocked production request');

        my $rows = $dbh->selectall_arrayref(
            "SELECT * FROM `$table` ORDER BY id",
            { Slice => {} },
        );

        is($rows->[0]->{status}, 'synced', 'Successful production payment persisted');

        is($rows->[0]->{attempts}, 1, 'Production payment attempted once');

        is($rows->[1]->{status}, 'pending', 'Second payment remains pending');

        $result = run_cli(
            'authorized',
            '--sync',
            '--allow-production',
        );

        is($result->{exit_code}, 3, 'Unverified production payment returns exit code 3');

        is($result->{api_calls}, 1, 'One additional mocked request');

        $rows = $dbh->selectall_arrayref(
            "SELECT * FROM `$table` ORDER BY id",
            { Slice => {} },
        );

        is($rows->[1]->{status}, 'needs_review', 'Unverified production payment requires review');

        $result = run_cli(
            'authorized',
            '--sync',
            '--allow-production',
        );

        is($result->{exit_code}, 0, 'Repeated production CLI run succeeds');

        is($result->{api_calls}, 0, 'Production CLI never resubmits attempted payments');

        is_deeply(
            $dbh->selectall_arrayref(
                "SELECT * FROM `$table` ORDER BY id",
                { Slice => {} },
            ),
            $rows,
            'Repeated CLI execution preserves ledger'
        );

        1;
    };

    my $error = $@;

    # Delete only records belonging to this isolated mocked test.

    $dbh->do(
        qq{
            DELETE FROM `$table`
            WHERE config_fingerprint = ?
              AND register_id = $fixture->{register_id}
              AND accountlines_id IN (
                  $fixture->{historical_id},
                  $purchase_id,
                  $payment_id,
                  $fixture->{voided_id}
              )
        },
        undef,
        $fingerprint,
    );

    $test_error = $error || 'Worker test failed'
        unless $success;
}

my ($after) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table`"
);

is(
    $after,
    0,
    'Temporary submission records removed'
);

$second_dbh->disconnect();

SquareTerminal::CashTestFixture->cleanup_committed(
    dbh     => $dbh,
    fixture => $fixture,
    table   => $table,
);

my ($remaining_payments) = $dbh->selectrow_array(
    'SELECT COUNT(*) FROM accountlines WHERE register_id = ?',
    undef,
    $fixture->{register_id},
);

is(
    $remaining_payments,
    0,
    'Committed fixture payments removed',
);

my ($remaining_registers) = $dbh->selectrow_array(
    'SELECT COUNT(*) FROM cash_registers WHERE id = ?',
    undef,
    $fixture->{register_id},
);

is(
    $remaining_registers,
    0,
    'Committed fixture register removed',
);

SquareTerminal::CashTestFixture->drop_isolated_ledger(
    dbh     => $dbh,
    fixture => $fixture,
);

my ($remaining_tables) = $dbh->selectrow_array(
    q{
        SELECT COUNT(*)
        FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = DATABASE()
          AND TABLE_NAME = ?
    },
    undef,
    $table,
);

is(
    $remaining_tables,
    0,
    'Isolated test ledger removed',
);

my $real_after = $dbh->selectall_arrayref(
    "SELECT * FROM `$real_table` ORDER BY id",
    { Slice => {} },
);

is_deeply(
    $real_after,
    $real_before,
    'Existing synchronization ledger remains unchanged',
);

die $test_error if $test_error;

is_deeply(
    { map { $_ => $plugin->retrieve_data($_) } @saved_keys },
    \%saved_configuration,
    'Actual saved plugin configuration remains unchanged'
);

done_testing();

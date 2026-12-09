#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use File::Temp qw(tempdir);
use IPC::Open3;
use IO::Select;
use Symbol qw(gensym);
use JSON::PP qw(decode_json);
use Koha::Database;
use UUID;

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my $dbh = Koha::Database->new->schema->storage->dbh;

my ($database) = $dbh->selectrow_array('SELECT DATABASE()');

BAIL_OUT('This test requires the kohadev database')
    unless $database eq 'koha_kohadev';

BAIL_OUT('Saved cash synchronization must remain disabled')
    if $plugin->retrieve_data('EnableCashSync');

my $table = $plugin->get_qualified_table_name('cash_payments');

my ($before) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table`"
);

BAIL_OUT('Expected an empty development queue')
    if $before;

my $uuid;
my $suffix;

UUID::generate($uuid);
UUID::unparse($uuid, $suffix);

my $token = "TEST_CLI_$suffix";

my $fingerprint = $plugin->_cash_config_fingerprint(
    token       => $token,
    environment => 'sandbox',
    currency    => 'USD',
    version     => '2025-01-23',
);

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

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my %stored = (
    __ENABLED__            => 1,
    EnableCashSync         => 1,
    SquareAccessToken      => $token,
    SquareEnvironment      => 'sandbox',
    Currency               => 'USD',
    SquareVersion          => '2025-01-23',
    CashLocationMapping    => Dump({ 1 => 'TEST_LOCATION' }),
    CashRegisterBoundaries => Dump({ 1 => 915 }),
    PauseCashSync          => 0,
    EmergencyCashStop      => 0,
);

$stored{PauseCashSync} = 1
    if $scenario eq 'paused';

$stored{EmergencyCashStop} = 1
    if $scenario eq 'stopped';

$stored{SquareEnvironment} = 'production'
    if $scenario eq 'production';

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

{
    no warnings qw(redefine once);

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
                unless $scenario eq 'submit';

            die 'Unexpected environment'
                unless $args{environment} eq 'sandbox';

            die 'Unexpected API endpoint'
                unless $args{path} eq '/v2/payments';

            die 'Unexpected HTTP method'
                unless $args{method} eq 'POST';

            my $payload = $args{payload};

            my $reference = $payload->{reference_id};

            die 'Unexpected payment reference'
                unless $reference =~ /^koha-(1144|1146)$/;

            my $accountline = $1;

            my $amount = $accountline == 1144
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

    my $pid = open3(
        my $stdin,
        my $stdout,
        $stderr,
        $^X,
        "-I$FindBin::Bin/..",
        '-I/kohadevbox/koha',
        $wrapper,
        "$FindBin::Bin/cash-sync.pl",
        $token,
        $scenario,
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

sub ledger_count {
    my ($count) = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM `$table`"
    );

    return $count;
}

sub ledger_rows {
    return $dbh->selectall_arrayref(
        qq{
            SELECT *
            FROM `$table`
            WHERE config_fingerprint = ?
            ORDER BY accountlines_id
        },
        { Slice => {} },
        $fingerprint,
    );
}

my $success = eval {

    my $result = run_cli('preview');

    is($result->{exit_code}, 0, 'Enabled default preview succeeds');

    unless (length($result->{stdout} // '')) {
        diag('CLI exit code: ' . $result->{exit_code});
        diag('CLI stderr: ' . ($result->{stderr} // '[undefined]'));
        die 'CLI subprocess returned empty stdout';
    }

    my $data = decode_json($result->{stdout});

    is($data->{mode}, 'dry-run', 'Default mode remains read-only');

    is($data->{preview}->{enabled}, 1, 'Mock configuration enabled');

    is($data->{preview}->{count}, 2, 'Both cash payments identified');

    is($result->{api_calls}, 0, 'Preview makes no Square requests');

    is(ledger_count(), 0, 'Preview does not create ledger entries');

    $result = run_cli('preview', '--queue-only');

    is($result->{exit_code}, 0, 'Enabled queue-only succeeds');

    $data = decode_json($result->{stdout});

    is($data->{queue}->{queued}, 2, 'Both payments queued');

    is($result->{api_calls}, 0, 'Queue-only makes no Square requests');

    is(ledger_count(), 2, 'Two ledger entries persisted');

    my $original_rows = ledger_rows();

    $result = run_cli('preview', '--queue-only');

    is($result->{exit_code}, 0, 'Repeated queue-only succeeds');

    $data = decode_json($result->{stdout});

    is($data->{queue}->{queued}, 0, 'Duplicate payments not queued');

    is_deeply(
        ledger_rows(),
        $original_rows,
        'Existing queue records remain unchanged'
    );

    $result = run_cli('paused', '--sync');

    is($result->{exit_code}, 0, 'Paused synchronization succeeds');

    $data = decode_json($result->{stdout});

    ok($data->{submission}->{paused}, 'Pause state reported');

    is($data->{submission}->{processed}, 0, 'Paused worker processes nothing');

    is($result->{api_calls}, 0, 'Paused worker makes no Square requests');

    is_deeply(
        ledger_rows(),
        $original_rows,
        'Pause leaves ledger unchanged'
    );

    $result = run_cli('stopped', '--sync');

    is($result->{exit_code}, 0, 'Emergency-stopped worker succeeds');

    $data = decode_json($result->{stdout});

    ok(
        $data->{submission}->{emergency_stopped},
        'Emergency stop state reported'
    );

    is($data->{submission}->{processed}, 0, 'Stopped worker processes nothing');

    is($result->{api_calls}, 0, 'Stopped worker makes no Square requests');

    is_deeply(
        ledger_rows(),
        $original_rows,
        'Emergency stop leaves ledger unchanged'
    );

    $result = run_cli('production', '--sync');

    is($result->{exit_code}, 1, 'Production synchronization rejected');

    is($result->{api_calls}, 0, 'Production rejection makes no Square requests');

    is_deeply(
        ledger_rows(),
        $original_rows,
        'Production rejection leaves ledger unchanged'
    );

    # Process the successful payment independently.

    $result = run_cli('submit', '--sync', '--limit', '1');

    is($result->{exit_code}, 0, 'Successful submission exits zero');

    $data = decode_json($result->{stdout});

    is($data->{submission}->{processed}, 1, 'Submission limit respected');

    is($result->{api_calls}, 1, 'Exactly one mocked Square request');

    my $rows = ledger_rows();

    is($rows->[0]->{status}, 'synced', 'POS payment synchronized');

    is($rows->[0]->{attempts}, 1, 'POS payment attempted once');

    is(
        $rows->[0]->{square_payment_id},
        'MOCK_CLI_1144',
        'Successful Square payment ID persisted'
    );

    is($rows->[1]->{status}, 'pending', 'Second payment remains pending');

    # Process the payment with the incorrect response amount.

    $result = run_cli('submit', '--sync');

    is($result->{exit_code}, 3, 'Uncertain submission returns exit code 3');

    $data = decode_json($result->{stdout});

    is($data->{submission}->{processed}, 1, 'Remaining payment processed');

    is($result->{api_calls}, 1, 'One additional mocked Square request');

    $rows = ledger_rows();

    is($rows->[1]->{status}, 'needs_review', 'Incorrect amount flagged');

    is($rows->[1]->{attempts}, 1, 'Uncertain payment attempted once');

    is(
        $rows->[1]->{square_payment_id},
        'MOCK_CLI_1146',
        'Uncertain Square payment ID preserved'
    );

    my $final_rows = ledger_rows();

    $result = run_cli('submit', '--sync');

    is($result->{exit_code}, 0, 'Subsequent synchronization completes');

    $data = decode_json($result->{stdout});

    is($data->{queue}->{queued}, 0, 'No duplicate queue entries');

    is($data->{submission}->{processed}, 0, 'No payments resubmitted');

    is($result->{api_calls}, 0, 'Uncertain payment is not retried');

    is_deeply(
        ledger_rows(),
        $final_rows,
        'Completed ledger entries remain unchanged'
    );

    1;
};

my $error = $@;

# Remove only records belonging to this test run.

$dbh->do(
    qq{
        DELETE FROM `$table`
        WHERE config_fingerprint = ?
          AND environment = 'sandbox'
          AND location_id = 'TEST_LOCATION'
          AND accountlines_id IN (1144, 1146)
    },
    undef,
    $fingerprint,
);

BAIL_OUT($error) unless $success;

is(ledger_count(), $before, 'Temporary CLI records removed');

ok(
    !$plugin->retrieve_data('EnableCashSync'),
    'Saved cash synchronization remains disabled'
);

done_testing();

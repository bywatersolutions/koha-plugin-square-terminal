#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use lib "$FindBin::Bin/../t/lib";
use SquareTerminal::CashTestFixture;
use YAML qw(Dump);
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
    SquareAccessToken      => "TEST_FAILURES_$suffix",
    SquareEnvironment      => 'sandbox',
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

my $original_get_line = $cash_payments->can(
    '_get_original_accountline'
);

my $scenario = 'validation';
my $api_calls = 0;

my $second_dbh = $dbh->clone({
    RaiseError => 1,
    PrintError => 0,
    AutoCommit => 1,
});

{
    no warnings qw(redefine once);

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::get_qualified_table_name =
        sub {
            my ($self, $name) = @_;

            return $table if $name eq 'cash_payments';

            return $original_get_table->(@_);
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::retrieve_data =
        sub {
            my ($self, $key) = @_;
            return $stored{$key};
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments::_get_original_accountline =
        sub {
            my ($self, $id) = @_;

            my $line = $original_get_line->($self, $id);

            return $line unless $line;

            if ($scenario eq 'validation') {
                if ($id == $purchase_id) {
                    $line->{status} = 'VOID';
                }
                elsif ($id == $payment_id) {
                    $line->{amount} = '-99.00';
                }
            }

            return $line;
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API::_square_request =
        sub {
            my %args = @_;

            $api_calls++;

            my $row = $second_dbh->selectrow_hashref(
                qq{
                    SELECT status, attempts
                    FROM `$table`
                    WHERE idempotency_key = ?
                },
                undef,
                $args{payload}->{idempotency_key},
            );

            is(
                $row->{status},
                'submitting',
                'Submitting status persisted before connection failure'
            );

            is(
                $row->{attempts},
                1,
                'Attempt persisted before connection failure'
            );

            die 'Simulated Square connection failure';
        };

    my $success = eval {

        my $result = $cash_payments->populate_queue();

        is($result->{queued}, 2, 'Both payments queued');

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            2,
            'Both invalid payments processed'
        );

        is(
            $result->{payments}->[0]->{status},
            'cancelled',
            'Voided payment cancelled'
        );

        is(
            $result->{payments}->[1]->{status},
            'needs_review',
            'Changed amount requires review'
        );

        is(
            $api_calls,
            0,
            'Invalid payments never submitted to Square'
        );

        my $first = $second_dbh->selectrow_hashref(
            qq{
                SELECT *
                FROM `$table`
                WHERE accountlines_id = $purchase_id
            }
        );

        is($first->{status}, 'cancelled', 'Cancelled status persisted');
        is($first->{attempts}, 0, 'Cancelled payment never attempted');

        like(
            $first->{last_error},
            qr/voided/,
            'Cancellation reason persisted'
        );

        ok(
            !defined $first->{square_payment_id},
            'Cancelled payment has no Square payment ID'
        );

        my $second = $second_dbh->selectrow_hashref(
            qq{
                SELECT *
                FROM `$table`
                WHERE accountlines_id = $payment_id
            }
        );

        is(
            $second->{status},
            'needs_review',
            'Review status persisted'
        );

        is(
            $second->{attempts},
            0,
            'Changed payment never attempted'
        );

        like(
            $second->{last_error},
            qr/amount has changed/,
            'Amount validation error persisted'
        );

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            0,
            'Cancelled and review payments are not reprocessed'
        );

        # Reset only our unsubmitted mocked test record.
        # This is test setup, not a production retry mechanism.

        $dbh->do(
            qq{
                UPDATE `$table`
                SET status = 'pending',
                    last_error = NULL
                WHERE accountlines_id = $payment_id
                  AND config_fingerprint = ?
                  AND attempts = 0
                  AND square_payment_id IS NULL
            },
            undef,
            $fingerprint,
        );

        $scenario = 'connection_failure';

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            1,
            'Connection failure scenario processed'
        );

        is(
            $result->{payments}->[0]->{status},
            'needs_review',
            'Connection failure requires review'
        );

        is($api_calls, 1, 'Exactly one submission attempted');

        $second = $second_dbh->selectrow_hashref(
            qq{
                SELECT *
                FROM `$table`
                WHERE accountlines_id = $payment_id
            }
        );

        is(
            $second->{status},
            'needs_review',
            'Uncertain outcome persisted'
        );

        is(
            $second->{attempts},
            1,
            'Failed submission attempt retained'
        );

        ok(
            $second->{last_error},
            'Connection failure error persisted'
        );

        ok(
            !defined $second->{square_payment_id},
            'Uncertain payment has no confirmed Square ID'
        );

        ok(
            !defined $second->{synced_on},
            'Uncertain payment not marked synchronized'
        );

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            0,
            'Uncertain submission not automatically retried'
        );

        is($api_calls, 1, 'No duplicate API request');

        # Simulate an inconsistent ledger record that already
        # contains a Square payment ID but is marked pending.

        $scenario = 'existing_payment_id';

        $dbh->do(
            qq{
                UPDATE `$table`
                SET status = 'pending',
                    last_error = NULL,
                    square_payment_id = 'MOCK_EXISTING_PAYMENT'
                WHERE accountlines_id = $purchase_id
                  AND config_fingerprint = ?
                  AND attempts = 0
            },
            undef,
            $fingerprint,
        );

        my $calls_before = $api_calls;

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            1,
            'Inconsistent pending payment examined'
        );

        is(
            $result->{payments}->[0]->{status},
            'needs_review',
            'Existing Square payment ID requires review'
        );

        is(
            $api_calls,
            $calls_before,
            'Existing Square payment ID prevents API request'
        );

        $first = $second_dbh->selectrow_hashref(
            qq{
                SELECT *
                FROM `$table`
                WHERE accountlines_id = $purchase_id
            }
        );

        is(
            $first->{status},
            'needs_review',
            'Existing payment review status persisted'
        );

        is(
            $first->{square_payment_id},
            'MOCK_EXISTING_PAYMENT',
            'Existing Square payment ID preserved'
        );

        is(
            $first->{attempts},
            0,
            'No additional submission attempt recorded'
        );

        like(
            $first->{last_error},
            qr/already has a Square payment ID/,
            'Duplicate prevention reason persisted'
        );

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            0,
            'Inconsistent payment is not automatically retried'
        );

        is(
            $api_calls,
            $calls_before,
            'No duplicate API requests made'
        );

        my ($free) = $dbh->selectrow_array(
            'SELECT IS_FREE_LOCK(?)',
            undef,
            $plugin->_cash_sync_lock_name($dbh),
        );

        is($free, 1, 'Synchronization lock released');

        1;
    };

    my $error = $@;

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

is($after, 0, 'Temporary failure test records removed');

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

done_testing();

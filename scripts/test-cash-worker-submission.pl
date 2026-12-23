#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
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

my $second_dbh = $dbh->clone({
    RaiseError => 1,
    PrintError => 0,
    AutoCommit => 1,
});

my $api_calls = 0;
my $stop_after_first = 0;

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

    # Mock the HTTP request itself so the actual submission
    # and response validation methods are exercised.

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API::_square_request =
        sub {
            my %args = @_;

            $api_calls++;

            my $payload = $args{payload};

            is(
                $args{environment},
                'sandbox',
                'Submission uses sandbox environment'
            );

            is(
                $args{path},
                '/v2/payments',
                'Submission uses Payments API'
            );

            is(
                $args{method},
                'POST',
                'Submission uses POST'
            );

            my $row = $second_dbh->selectrow_hashref(
                qq{
                    SELECT *
                    FROM `$table`
                    WHERE idempotency_key = ?
                },
                undef,
                $payload->{idempotency_key},
            );

            is(
                $row->{status},
                'submitting',
                'Submitting status committed before API request'
            );

            is(
                $row->{attempts},
                1,
                'Submission attempt committed before API request'
            );

            is_deeply(
                $payload,
                decode_json($row->{request_payload}),
                'Original persisted payload submitted unchanged'
            );

            if ($row->{accountlines_id} == $purchase_id) {

                # Simulate an administrator activating the emergency
                # stop while the first Square request is in progress.

                $stored{EmergencyCashStop} = 1
                    if $stop_after_first;

                return {
                    ok     => 1,
                    status => 200,
                    json   => {
                        payment => {
                            id           => 'MOCK_PAYMENT_1144',
                            status       => 'COMPLETED',
                            source_type  => 'CASH',
                            location_id  => $payload->{location_id},
                            amount_money => $payload->{amount_money},
                        },
                    },
                };
            }

            if ($row->{accountlines_id} == $payment_id) {

                # Simulate a response with a payment ID,
                # but an incorrect amount.

                return {
                    ok     => 1,
                    status => 200,
                    json   => {
                        payment => {
                            id           => 'MOCK_PAYMENT_1146',
                            status       => 'COMPLETED',
                            source_type  => 'CASH',
                            location_id  => $payload->{location_id},
                            amount_money => {
                                amount   => 999,
                                currency => 'USD',
                            },
                        },
                    },
                };
            }

            die 'Unexpected payment submitted';
        };

    my $success = eval {

        my $result = $cash_payments->populate_queue();

        is(
            $result->{queued},
            2,
            'Both development payments queued'
        );

        my $before_pause = $second_dbh->selectall_arrayref(
            qq{
                SELECT *
                FROM `$table`
                ORDER BY id
            },
            { Slice => {} },
        );

        $stored{EmergencyCashStop} = 1;

        $result = $cash_payments->process_pending_payments();

        ok(
            $result->{acquired},
            'Emergency-stopped worker acquired lock'
        );

        ok(
            $result->{emergency_stopped},
            'Emergency stop state reported'
        );

        is(
            $result->{processed},
            0,
            'Emergency-stopped worker processes nothing'
        );

        is(
            $api_calls,
            0,
            'Emergency-stopped worker makes no API requests'
        );

        my $after_stop = $second_dbh->selectall_arrayref(
            qq{
                SELECT *
                FROM `$table`
                ORDER BY id
            },
            { Slice => {} },
        );

        is_deeply(
            $after_stop,
            $before_pause,
            'Emergency stop preserves queued payments'
        );

        $stored{EmergencyCashStop} = 0;

        $stored{PauseCashSync} = 1;

        $result = $cash_payments->process_pending_payments();

        ok($result->{acquired}, 'Paused worker acquired lock');

        ok($result->{enabled}, 'Paused synchronization remains enabled');

        ok($result->{paused}, 'Paused state reported');

        is(
            $result->{processed},
            0,
            'Paused worker processes nothing'
        );

        is(
            $api_calls,
            0,
            'Paused worker makes no API requests'
        );

        my $after_pause = $second_dbh->selectall_arrayref(
            qq{
                SELECT *
                FROM `$table`
                ORDER BY id
            },
            { Slice => {} },
        );

        is_deeply(
            $after_pause,
            $before_pause,
            'Pause preserves all queued payment data'
        );

        my $paused_config =
            $cash_payments->_get_verified_config();

        is(
            $paused_config->{config_fingerprint},
            $fingerprint,
            'Pause preserves configuration fingerprint'
        );

        is_deeply(
            $paused_config->{boundaries},
            { $fixture->{register_id} => $fixture->{boundary} },
            'Pause preserves activation boundaries'
        );

        $result = $cash_payments->populate_queue();

        ok(
            $result->{enabled},
            'Queue population remains enabled while paused'
        );

        is(
            $result->{queued},
            0,
            'Paused queue population does not duplicate payments'
        );

        $stored{PauseCashSync} = 0;

        my $resumed_config =
            $cash_payments->_get_verified_config();

        ok(
            !$resumed_config->{paused},
            'Synchronization can be resumed'
        );

        $stored{EnableCashSync} = 0;

        $result = $cash_payments->process_pending_payments();

        ok(
            !$result->{enabled},
            'Disabled submission worker respected'
        );

        is(
            $result->{processed},
            0,
            'Disabled worker processes nothing'
        );

        is($api_calls, 0, 'Disabled worker makes no API requests');

        $stored{EnableCashSync} = 1;

        my $lock = $plugin->_with_cash_sync_lock(
            dbh => $second_dbh,
            callback => sub {

                my $busy =
                    $cash_payments->process_pending_payments();

                ok(
                    !$busy->{acquired},
                    'Submission worker respects existing lock'
                );

                is(
                    $busy->{processed},
                    0,
                    'Concurrent worker processes nothing'
                );

                return 1;
            },
        );

        ok($lock->{acquired}, 'Competing lock acquired');

        $stop_after_first = 1;

        $result = $cash_payments->process_pending_payments(
            limit => 10,
        );

        $stop_after_first = 0;

        ok($result->{acquired}, 'Submission worker acquired lock');

        is(
            $result->{processed},
            1,
            'Emergency stop prevents processing the next payment'
        );

        ok(
            $result->{emergency_stopped},
            'Mid-batch emergency stop reported'
        );

        is(
            $api_calls,
            1,
            'Only the first payment submitted before emergency stop'
        );

        my $waiting = $second_dbh->selectrow_hashref(
            qq{
                SELECT *
                FROM `$table`
                WHERE accountlines_id = $payment_id
            }
        );

        is(
            $waiting->{status},
            'pending',
            'Remaining payment stays pending'
        );

        is(
            $waiting->{attempts},
            0,
            'Remaining payment has no submission attempts'
        );

        is(
            $result->{payments}->[0]->{status},
            'synced',
            'Successful payment marked synced'
        );

        my $first = $second_dbh->selectrow_hashref(
            qq{
                SELECT *
                FROM `$table`
                WHERE accountlines_id = $purchase_id
            }
        );

        is($first->{status}, 'synced', 'Synced status persisted');

        is(
            $first->{square_payment_id},
            'MOCK_PAYMENT_1144',
            'Successful Square payment ID persisted'
        );

        ok($first->{synced_on}, 'Synchronization timestamp persisted');

        is($first->{attempts}, 1, 'Successful payment attempted once');

        ok(!defined $first->{last_error}, 'Successful payment has no error');

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            0,
            'Emergency stop persists across worker executions'
        );

        is(
            $api_calls,
            1,
            'Emergency-stopped worker makes no further requests'
        );

        $stored{EmergencyCashStop} = 0;

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            1,
            'Remaining pending payment processed'
        );

        is(
            $result->{payments}->[0]->{status},
            'needs_review',
            'Incorrect Square response requires review'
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
            $second->{square_payment_id},
            'MOCK_PAYMENT_1146',
            'Unverified Square payment ID retained'
        );

        ok($second->{last_error}, 'Validation error persisted');

        ok(
            !defined $second->{synced_on},
            'Unverified payment has no synchronization timestamp'
        );

        is($second->{attempts}, 1, 'Unverified payment attempted once');

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            0,
            'Previously attempted payments are not resubmitted'
        );

        is($api_calls, 2, 'Exactly two mocked API requests made');

        # Simulate an interrupted submission.

        $dbh->do(
            qq{
                UPDATE `$table`
                SET status = 'submitting'
                WHERE accountlines_id = $payment_id
                  AND config_fingerprint = ?
            },
            undef,
            $fingerprint,
        );

        $result = $cash_payments->process_pending_payments();

        is(
            $result->{processed},
            0,
            'Interrupted submissions are not automatically retried'
        );

        is(
            $api_calls,
            2,
            'Interrupted submission makes no additional API request'
        );

        # Verify the temporary production restriction.

        $stored{SquareEnvironment} = 'production';

        $stored{CashConfigFingerprint} =
            $plugin->_cash_config_fingerprint(
                token       => $stored{SquareAccessToken},
                environment => $stored{SquareEnvironment},
                currency    => $stored{Currency},
                version     => $stored{SquareVersion},
            );

        my $production = eval {
            $cash_payments->process_pending_payments();
            1;
        };

        my $error = $@;

        ok(!$production, 'Production submissions blocked');

        like(
            $error,
            qr/Production cash synchronization is not authorized/,
            'Production restriction reported'
        );

        is(
            $api_calls,
            2,
            'Production configuration makes no API request'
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

done_testing();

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

my $api_calls = 0;
my $revoke_after_first = 0;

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
                'production',
                'Submission uses production environment'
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

                # Simulate production authorization being revoked
                # while the first mocked request is in progress.

                $stored{AllowProductionCashSync} = 0
                    if $revoke_after_first;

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

        my @scenarios = (
            [ undef, 0, qr/not authorized/ ],
            [ 0,     1, qr/not authorized/ ],
            [ 2,     1, qr/not authorized/ ],
            [ 1,     0, qr/requires --allow-production/ ],
        );

        for my $scenario (@scenarios) {

            my ($saved, $flag, $expected) = @{$scenario};

            $stored{AllowProductionCashSync} = $saved;

            for my $method (
                qw(populate_queue process_pending_payments)
            ) {
                my $success = eval {
                    $cash_payments->$method(
                        allow_production => $flag,
                    );
                    1;
                };

                my $error = $@;

                ok(!$success, "$method rejects missing authorization");
                like($error, $expected, 'Authorization error reported');
            }
        }

        is($api_calls, 0, 'Unauthorized workers make no API requests');

        my ($empty) = $dbh->selectrow_array(
            "SELECT COUNT(*) FROM `$table`"
        );

        is($empty, 0, 'Unauthorized workers create no ledger records');

        $stored{AllowProductionCashSync} = 1;

        my $result = $cash_payments->populate_queue(
            allow_production => 1,
        );

        is($result->{queued}, 2, 'Authorized production queueing succeeds');

        is($api_calls, 0, 'Production queueing does not contact Square');

        my $before = $second_dbh->selectall_arrayref(
            "SELECT * FROM `$table` ORDER BY id",
            { Slice => {} },
        );

        is(scalar @{$before}, 2, 'Two production ledger records exist');

        for my $row (@{$before}) {
            is($row->{environment}, 'production', 'Production environment persisted');
            is($row->{status}, 'pending', 'Production payment initially pending');
            is($row->{attempts}, 0, 'Production payment initially unattempted');
        }

        my $direct = eval {
            $cash_payments->_submit_square_payment(
                token          => $stored{SquareAccessToken},
                environment    => 'production',
                square_version => $stored{SquareVersion},
                payload        => decode_json($before->[0]->{request_payload}),
            );
            1;
        };

        my $direct_error = $@;

        ok(!$direct, 'Direct production API submission requires authorization');
        like(
            $direct_error,
            qr/requires --allow-production/,
            'Final submission layer reports missing authorization'
        );

        is($api_calls, 0, 'Direct unauthorized submission makes no API request');

        $stored{AllowProductionCashSync} = 0;

        my $blocked = eval {
            $cash_payments->process_pending_payments(
                allow_production => 1,
            );
            1;
        };

        ok(!$blocked, 'Revoked authorization prevents processing queued payments');

        is_deeply(
            $second_dbh->selectall_arrayref(
                "SELECT * FROM `$table` ORDER BY id",
                { Slice => {} },
            ),
            $before,
            'Denied production submission leaves ledger unchanged'
        );

        $stored{AllowProductionCashSync} = 1;
        $stored{PauseCashSync} = 1;

        $result = $cash_payments->process_pending_payments(
            allow_production => 1,
        );

        ok($result->{paused}, 'Production pause respected');

        is($result->{processed}, 0, 'Paused production worker processes nothing');

        $stored{PauseCashSync} = 0;
        $stored{EmergencyCashStop} = 1;

        $result = $cash_payments->process_pending_payments(
            allow_production => 1,
        );

        ok($result->{emergency_stopped}, 'Production emergency stop respected');

        is($api_calls, 0, 'Production stop controls prevent API requests');

        $stored{EmergencyCashStop} = 0;
        $revoke_after_first = 1;

        my $batch = eval {
            $cash_payments->process_pending_payments(
                allow_production => 1,
                limit            => 2,
            );
            1;
        };

        my $batch_error = $@;

        ok(!$batch, 'Mid-batch revocation stops further submissions');

        like($batch_error, qr/not authorized/, 'Revocation error reported');

        is($api_calls, 1, 'Only one mocked production API request occurred');

        my $rows = $second_dbh->selectall_arrayref(
            "SELECT * FROM `$table` ORDER BY id",
            { Slice => {} },
        );

        is($rows->[0]->{status}, 'synced', 'Authorized production payment synchronized');

        is($rows->[0]->{attempts}, 1, 'Successful production payment attempted once');

        ok($rows->[0]->{square_payment_id}, 'Square payment ID persisted');

        ok($rows->[0]->{synced_on}, 'Production synchronization timestamp persisted');

        is($rows->[1]->{status}, 'pending', 'Remaining production payment stays pending');

        is($rows->[1]->{attempts}, 0, 'Remaining production payment not attempted');

        my ($free) = $dbh->selectrow_array(
            'SELECT IS_FREE_LOCK(?)',
            undef,
            $plugin->_cash_sync_lock_name($dbh),
        );

        is($free, 1, 'Worker releases lock after authorization revocation');

        $stored{AllowProductionCashSync} = 1;
        $revoke_after_first = 0;

        $result = $cash_payments->process_pending_payments(
            allow_production => 1,
        );

        is($result->{processed}, 1, 'Reauthorized worker processes remaining payment');

        is(
            $result->{payments}->[0]->{status},
            'needs_review',
            'Unverified production response requires manual review'
        );

        $result = $cash_payments->process_pending_payments(
            allow_production => 1,
        );

        is($result->{processed}, 0, 'Previously attempted production payments not resubmitted');

        is($api_calls, 2, 'Exactly two mocked production requests occurred');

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

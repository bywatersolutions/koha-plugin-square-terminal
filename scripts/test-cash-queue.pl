#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use lib "$FindBin::Bin/../t/lib";
use SquareTerminal::CashTestFixture;
use Mojo::JSON qw(decode_json);

use Koha::Database;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my $cash_payments =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments
        ->new( plugin => $plugin );

my $dbh = $cash_payments->{dbh};

my $table = $plugin->get_qualified_table_name('cash_payments');

my ($database) = $dbh->selectrow_array(
    'SELECT DATABASE()'
);

plan skip_all => 'Requires the kohadev test database'
    unless $database eq 'koha_kohadev';

my $fixture;

$dbh->begin_work();

my $success = eval {

    $fixture = SquareTerminal::CashTestFixture->create(
        dbh => $dbh,
    );

    my $config = {
        enabled        => 1,
        mapping        => {
            $fixture->{register_id} => 'TEST_LOCATION',
        },
        boundaries     => {
            $fixture->{register_id} => $fixture->{boundary},
        },
        environment    => 'sandbox',
        currency       => 'USD',
        square_version => '2025-01-23',
        config_fingerprint => ('a' x 64),
    };

    my $candidates = $cash_payments->find_candidates(
        config => $config
    );

    is(
        scalar @{$candidates},
        2,
        'Both cash transactions are eligible'
    );

    is_deeply(
        [map { $_->{accountlines_id} } @{$candidates}],
        [
            $fixture->{purchase_id},
            $fixture->{payment_id},
        ],
        'Historical and voided payments excluded',
    );

    my %expected = (
        $fixture->{purchase_id} => 300,
        $fixture->{payment_id} => 500,
    );

    my %keys;

    for my $candidate (@{$candidates}) {

        my $id = $candidate->{accountlines_id};

        my $queued = $cash_payments->_queue_candidate(
            $candidate
        );

        is(
            $queued->{accountlines_id},
            $id,
            "Accountline $id queued"
        );

        is(
            $queued->{amount_cents},
            $expected{$id},
            "Accountline $id amount is correct"
        );

        is(
            $queued->{status},
            'pending',
            "Accountline $id is pending"
        );

        ok(
            $queued->{idempotency_key},
            "Accountline $id has an idempotency key"
        );

        is(
            $queued->{config_fingerprint},
            $config->{config_fingerprint},
            "Accountline $id retains configuration fingerprint"
        );

        $keys{$id} = $queued->{idempotency_key};

        my $payload = decode_json(
            $queued->{request_payload}
        );

        is(
            $payload->{idempotency_key},
            $queued->{idempotency_key},
            "Accountline $id payload key matches stored key"
        );

        is(
            $payload->{source_id},
            'CASH',
            "Accountline $id is a cash payment"
        );

        my $duplicate = $cash_payments->_queue_candidate(
            {
                %{$candidate},
                config_fingerprint => ('b' x 64),
            }
        );

        is(
            $duplicate->{config_fingerprint},
            $queued->{config_fingerprint},
            "Accountline $id retains original configuration fingerprint"
        );

        is(
            $duplicate->{id},
            $queued->{id},
            "Accountline $id was not queued twice"
        );

        is(
            $duplicate->{idempotency_key},
            $queued->{idempotency_key},
            "Accountline $id retains its original key"
        );

        is(
            $duplicate->{request_payload},
            $queued->{request_payload},
            "Accountline $id retains its original payload"
        );
    }

    isnt(
        $keys{ $fixture->{purchase_id} },
        $keys{ $fixture->{payment_id} },
        'Separate payments have different idempotency keys'
    );

    my ($queued_count) = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM `$table` WHERE register_id = ?",
        undef,
        $fixture->{register_id},
    );

    is(
        $queued_count,
        2,
        'Exactly two queue records exist'
    );

    my $remaining = $cash_payments->find_candidates(
        config => $config
    );

    is(
        scalar @{$remaining},
        0,
        'Previously queued payments are excluded'
    );

    1;
};

my $error = $@;

$dbh->rollback();

BAIL_OUT($error) unless $success;

my ($after_count) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table` WHERE register_id = ?",
    undef,
    $fixture->{register_id},
);

is(
    $after_count,
    0,
    'Rollback removed all temporary queue records'
);

my ($remaining_payments) = $dbh->selectrow_array(
    'SELECT COUNT(*) FROM accountlines WHERE register_id = ?',
    undef,
    $fixture->{register_id},
);

is(
    $remaining_payments,
    0,
    'Rollback removed temporary accountlines',
);

my ($remaining_registers) = $dbh->selectrow_array(
    'SELECT COUNT(*) FROM cash_registers WHERE id = ?',
    undef,
    $fixture->{register_id},
);

is(
    $remaining_registers,
    0,
    'Rollback removed temporary cash register',
);

done_testing();

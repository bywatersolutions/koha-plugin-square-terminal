#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use lib "$FindBin::Bin/../t/lib";
use SquareTerminal::CashTestFixture;
use YAML qw(Dump);
use Koha::Database;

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

my $table = $plugin->get_qualified_table_name('cash_payments');

my $fixture =
    SquareTerminal::CashTestFixture->create_committed(
        dbh => $dbh,
    );

my %stored = (
    EnableCashSync         => 1,
    SquareAccessToken      => 'TEST_WORKER_QUEUE_TOKEN',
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

{
    no warnings qw(redefine once);

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::retrieve_data =
        sub {
            my ($self, $key) = @_;
            return $stored{$key};
        };

    # Prevent accidental external requests during testing.

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API::_square_request =
        sub {
            die 'Unexpected external Square API request';
        };

    my $success = eval {

        $stored{EnableCashSync} = 0;

        my $result = $cash_payments->populate_queue();

        ok($result->{acquired}, 'Disabled worker acquired lock');
        ok(!$result->{enabled}, 'Disabled synchronization respected');
        is($result->{queued}, 0, 'Disabled worker queued nothing');

        $stored{EnableCashSync} = 1;

        my $lock = $plugin->_with_cash_sync_lock(
            dbh => $second_dbh,
            callback => sub {

                my $busy = $cash_payments->populate_queue();

                ok(
                    !$busy->{acquired},
                    'Worker respects existing synchronization lock'
                );

                is(
                    $busy->{queued},
                    0,
                    'Concurrent worker queued nothing'
                );

                return 1;
            },
        );

        ok($lock->{acquired}, 'Competing lock acquired');

        $result = $cash_payments->populate_queue(
            limit => 1,
        );

        ok($result->{acquired}, 'Worker acquired synchronization lock');
        ok($result->{enabled}, 'Worker synchronization enabled');
        is($result->{queued}, 1, 'Worker respects batch limit');

        is(
            $result->{payments}->[0]->{accountlines_id},
            $fixture->{purchase_id},
            'First eligible payment queued'
        );

        is(
            $result->{payments}->[0]->{amount_cents},
            300,
            'First payment amount correct'
        );

        my ($visible) = $second_dbh->selectrow_array(
            "SELECT COUNT(*) FROM `$table` WHERE register_id = ?",
            undef,
            $fixture->{register_id},
        );

        is(
            $visible,
            1,
            'Queued payment committed and visible to another connection'
        );

        $result = $cash_payments->populate_queue();

        is(
            $result->{queued},
            1,
            'Second run queues remaining payment'
        );

        is(
            $result->{payments}->[0]->{accountlines_id},
            $fixture->{payment_id},
            'Second eligible payment queued'
        );

        is(
            $result->{payments}->[0]->{amount_cents},
            500,
            'Second payment amount correct'
        );

        $result = $cash_payments->populate_queue();

        is(
            $result->{queued},
            0,
            'Repeated execution does not duplicate payments'
        );

        my ($pending) = $dbh->selectrow_array(
            qq{
                SELECT COUNT(*)
                FROM `$table`
                WHERE register_id = ?
                  AND status = 'pending'
                  AND attempts = 0
                  AND square_payment_id IS NULL
            },
            undef,
            $fixture->{register_id},
        );

        is(
            $pending,
            2,
            'Both payments remain pending without submission attempts'
        );

        $stored{SquareAccessToken} = 'CHANGED_TEST_TOKEN';

        my $verified = eval {
            $cash_payments->populate_queue();
            1;
        };

        my $error = $@;

        ok(!$verified, 'Worker rejects changed credentials');

        like(
            $error,
            qr/fingerprint mismatch/,
            'Credential mismatch reported'
        );

        my ($free) = $dbh->selectrow_array(
            'SELECT IS_FREE_LOCK(?)',
            undef,
            $plugin->_cash_sync_lock_name($dbh),
        );

        is(
            $free,
            1,
            'Worker released lock after configuration failure'
        );

        1;
    };

    my $error = $@;

    # Remove only unsent records created using our test fingerprint.

    $dbh->do(
        qq{
            DELETE FROM `$table`
            WHERE config_fingerprint = ?
              AND register_id = ?
              AND accountlines_id IN (?, ?, ?, ?)
              AND status = 'pending'
              AND attempts = 0
              AND square_payment_id IS NULL
        },
        undef,
        $fingerprint,
        $fixture->{register_id},
        @{$fixture}{
            qw(historical_id purchase_id payment_id voided_id)
        },
    );

    SquareTerminal::CashTestFixture->cleanup_committed(
        dbh     => $dbh,
        fixture => $fixture,
        table   => $table,
    );

    die $error unless $success;
}

my ($after) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table` WHERE register_id = ?",
    undef,
    $fixture->{register_id},
);

is(
    $after,
    0,
    'Temporary worker queue records removed'
);

$second_dbh->disconnect();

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

done_testing();

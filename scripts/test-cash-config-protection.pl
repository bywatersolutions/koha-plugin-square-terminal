#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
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

my $dbh = Koha::Database->new->schema->storage->dbh;

my $table = $plugin->get_qualified_table_name('cash_payments');

my ($before) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table`"
);

BAIL_OUT('Expected an empty development queue')
    if $before;

my %stored = (
    EnableCashSync         => 1,
    CashLocationMapping    => Dump({ 1 => 'TEST_LOCATION' }),
    CashRegisterBoundaries => Dump({ 1 => 915 }),
    CashConfigFingerprint  => ('a' x 64),
);

my %config = (
    enabled            => 1,
    mapping            => { 1 => 'TEST_LOCATION' },
    boundaries         => { 1 => 915 },
    config_fingerprint => ('a' x 64),
    environment        => 'sandbox',
    currency           => 'USD',
    square_version     => '2025-01-23',
);

my %proposed = (
    dbh         => $dbh,
    enabled     => 1,
    mapping     => { 1 => 'TEST_LOCATION' },
    fingerprint => ('a' x 64),
);

{
    no warnings qw(redefine once);

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::retrieve_data =
        sub {
            my ($self, $key) = @_;
            return $stored{$key};
        };

    my $lock = $plugin->_with_cash_sync_lock(
        dbh => $dbh,
        callback => sub {

            $dbh->begin_work;

            my $success = eval {

                my $errors =
                    $plugin->_cash_config_change_errors(%proposed);

                is_deeply(
                    $errors, [],
                    'Unchanged configuration allowed'
                );

                $errors = $plugin->_cash_config_change_errors(
                    %proposed,
                    mapping => {
                        1 => 'TEST_LOCATION',
                        2 => 'SECOND_LOCATION',
                    },
                );

                is_deeply(
                    $errors, [],
                    'Adding another register allowed'
                );

                for my $case (
                    ['Disabling synchronization', {
                        enabled => 0,
                    }],
                    ['Removing register mapping', {
                        mapping => {},
                    }],
                    ['Changing Square location', {
                        mapping => { 1 => 'OTHER_LOCATION' },
                    }],
                    ['Changing configuration fingerprint', {
                        fingerprint => ('b' x 64),
                    }],
                ) {
                    my ($description, $changes) = @{$case};

                    $errors = $plugin->_cash_config_change_errors(
                        %proposed,
                        %{$changes},
                    );

                    is(
                        scalar @{$errors},
                        1,
                        "$description blocked"
                    );

                    like(
                        $errors->[0],
                        qr/0 queued, 2 unqueued/,
                        "$description identifies unqueued payments"
                    );
                }

                my $candidates = $cash_payments->find_candidates(
                    config => \%config,
                );

                is(
                    scalar @{$candidates},
                    2,
                    'Both development payments found'
                );

                $cash_payments->_queue_candidate($candidates->[0]);

                $errors = $plugin->_cash_config_change_errors(
                    %proposed,
                    enabled => 0,
                );

                like(
                    $errors->[0],
                    qr/1 queued, 1 unqueued/,
                    'Both queued and unqueued payments detected'
                );

                $cash_payments->_queue_candidate($candidates->[1]);

                $errors = $plugin->_cash_config_change_errors(
                    %proposed,
                    enabled => 0,
                );

                like(
                    $errors->[0],
                    qr/2 queued, 0 unqueued/,
                    'Both queued payments detected'
                );

                for my $status ('submitting', 'needs_review') {

                    $dbh->do(
                        "UPDATE `$table` SET status = ?",
                        undef,
                        $status,
                    );

                    $errors = $plugin->_cash_config_change_errors(
                        %proposed,
                        enabled => 0,
                    );

                    like(
                        $errors->[0],
                        qr/2 queued, 0 unqueued/,
                        "$status payments prevent configuration changes"
                    );
                }

                # Simulate successfully reconciled payments.
                # These temporary changes will be rolled back.

                $dbh->do(
                    "UPDATE `$table` SET status = 'synced'"
                );

                $errors = $plugin->_cash_config_change_errors(
                    %proposed,
                    enabled => 0,
                );

                is_deeply(
                    $errors, [],
                    'Configuration change allowed after synchronization'
                );

                $stored{EnableCashSync} = 0;

                $errors = $plugin->_cash_config_change_errors(
                    %proposed,
                );

                is_deeply(
                    $errors, [],
                    'Initial activation allowed'
                );

                1;
            };

            my $error = $@;

            $dbh->rollback;

            die $error unless $success;

            return 1;
        },
    );

    ok(
        $lock->{acquired},
        'Protection checks performed under synchronization lock'
    );
}

my ($after) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table`"
);

is(
    $after,
    $before,
    'Temporary queue records rolled back'
);

done_testing();

#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my $cash =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments->new(
        plugin => $plugin,
    );

my $dbh = $cash->{dbh};

my ($database) = $dbh->selectrow_array('SELECT DATABASE()');

BAIL_OUT('This test must run against the kohadev database')
    unless $database eq 'koha_kohadev';

my $table = $plugin->get_qualified_table_name('cash_payments');

my ($before) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table`"
);

BAIL_OUT('Cash synchronization table must be empty')
    unless $before == 0;

my $config = {
    enabled            => 1,
    mapping            => { 1 => 'TEST_LOCATION' },
    boundaries         => { 1 => 915 },
    environment        => 'sandbox',
    currency           => 'USD',
    square_version     => '2025-01-23',
    config_fingerprint => ('a' x 64),
};

$dbh->begin_work();

my $success = eval {

    is_deeply(
        $cash->reconciliation_summary(),
        [],
        'Empty ledger returns empty summary'
    );

    is_deeply(
        $cash->reconciliation_history(),
        [],
        'Empty ledger returns empty history'
    );

    my $candidates = $cash->find_candidates(
        config => $config,
    );

    is(scalar @{$candidates}, 2, 'Both development payments found');

    for my $candidate (@{$candidates}) {
        $cash->_queue_candidate($candidate);
    }

    my $summary = $cash->reconciliation_summary();

    is(scalar @{$summary}, 1, 'One pending summary group');

    is($summary->[0]->{status}, 'pending', 'Pending status');

    is($summary->[0]->{payment_count}, 2, 'Two pending payments');

    is($summary->[0]->{total_cents}, 800, 'Pending total is 800 cents');

    is($summary->[0]->{environment}, 'sandbox', 'Sandbox environment');

    is($summary->[0]->{currency}, 'USD', 'USD currency');

    my $history = $cash->reconciliation_history();

    is(scalar @{$history}, 2, 'Both payments appear in history');

    is(
        $history->[0]->{accountlines_id},
        1146,
        'Newest ledger entry appears first'
    );

    my %rows = map {
        $_->{accountlines_id} => $_
    } @{$history};

    is($rows{1144}->{amount_display}, '3.00', 'POS amount formatted');

    is($rows{1146}->{amount_display}, '5.00', 'Patron amount formatted');

    ok(!$rows{1144}->{requires_attention}, 'Valid POS payment has no issues');

    ok(!$rows{1146}->{requires_attention}, 'Valid patron payment has no issues');

    ok(
        !exists $rows{1144}->{request_payload},
        'Raw payment payload excluded from history'
    );

    ok(
        !exists $rows{1144}->{idempotency_key},
        'Idempotency key excluded from history'
    );

    $dbh->do(qq{
        UPDATE `$table`
        SET status = 'synced',
            attempts = 1,
            square_payment_id = 'TEST_SQUARE_PAYMENT',
            synced_on = CURRENT_TIMESTAMP
        WHERE accountlines_id = 1144
    });

    $dbh->do(qq{
        UPDATE `$table`
        SET status = 'needs_review',
            attempts = 1,
            last_error = 'Simulated Square response error'
        WHERE accountlines_id = 1146
    });

    $summary = $cash->reconciliation_summary();

    is(scalar @{$summary}, 2, 'Statuses summarized separately');

    my %groups = map {
        $_->{status} => $_
    } @{$summary};

    is($groups{synced}->{payment_count}, 1, 'One synchronized payment');

    is($groups{synced}->{total_cents}, 300, 'Synchronized total is 300 cents');

    is($groups{needs_review}->{payment_count}, 1, 'One payment needs review');

    is($groups{needs_review}->{total_cents}, 500, 'Review total is 500 cents');

    $history = $cash->reconciliation_history(
        status => 'synced',
    );

    is(scalar @{$history}, 1, 'Synced status filter works');

    is(
        $history->[0]->{square_payment_id},
        'TEST_SQUARE_PAYMENT',
        'Square payment ID included'
    );

    ok(!$history->[0]->{requires_attention}, 'Synced payment has no issues');

    $history = $cash->reconciliation_history(
        status => 'needs_review',
    );

    is(scalar @{$history}, 1, 'Review status filter works');

    ok($history->[0]->{requires_attention}, 'Review payment flagged');

    is(
        $history->[0]->{last_error},
        'Simulated Square response error',
        'Stored error included'
    );

    ok(
        grep(
            $_ eq 'Payment requires manual review',
            @{ $history->[0]->{reconciliation_issues} }
        ),
        'Manual review issue reported'
    );

    $history = $cash->reconciliation_history(
        environment => 'production',
    );

    is(scalar @{$history}, 0, 'Production filter excludes sandbox payments');

    $history = $cash->reconciliation_history(
        environment => 'sandbox',
        limit       => 1,
    );

    is(scalar @{$history}, 1, 'History limit respected');

    # Simulate a discrepancy without modifying the original
    # Koha financial records.

    $dbh->do(qq{
        UPDATE `$table`
        SET amount_cents = 999
        WHERE accountlines_id = 1144
    });

    $history = $cash->reconciliation_history(
        status => 'synced',
    );

    ok($history->[0]->{requires_attention}, 'Amount discrepancy flagged');

    ok(
        grep(
            $_ eq 'Original payment amount has changed',
            @{ $history->[0]->{reconciliation_issues} }
        ),
        'Amount discrepancy explained'
    );

    $dbh->do(qq{
        UPDATE `$table`
        SET square_payment_id = NULL
        WHERE accountlines_id = 1144
    });

    $history = $cash->reconciliation_history(
        status => 'synced',
    );

    ok(
        grep(
            $_ eq 'Square payment ID is missing',
            @{ $history->[0]->{reconciliation_issues} }
        ),
        'Missing Square payment ID flagged'
    );

    $dbh->do(qq{
        UPDATE `$table`
        SET status = 'submitting'
        WHERE accountlines_id = 1146
    });

    $history = $cash->reconciliation_history(
        status => 'submitting',
    );

    ok($history->[0]->{requires_attention}, 'Submitting payment flagged');

    ok(
        grep(
            $_ eq 'Submission is in progress or was interrupted',
            @{ $history->[0]->{reconciliation_issues} }
        ),
        'Interrupted submission issue reported'
    );

    # Simulate inconsistent pending records without modifying
    # the original Koha financial records.

    $dbh->do(qq{
        UPDATE `$table`
        SET status = 'pending',
            attempts = 1,
            square_payment_id = NULL,
            last_error = NULL,
            synced_on = NULL,
            amount_cents = 300
        WHERE accountlines_id = 1144
    });

    $dbh->do(qq{
        UPDATE `$table`
        SET status = 'pending',
            attempts = 0,
            square_payment_id = 'EXISTING_SQUARE_PAYMENT',
            last_error = NULL,
            synced_on = NULL
        WHERE accountlines_id = 1146
    });

    $history = $cash->reconciliation_history(
        status => 'pending',
    );

    %rows = map {
        $_->{accountlines_id} => $_
    } @{$history};

    is(
        scalar @{$history},
        2,
        'Both inconsistent pending payments appear in history'
    );

    ok(
        $rows{1144}->{requires_attention},
        'Previously attempted pending payment flagged'
    );

    is_deeply(
        $rows{1144}->{reconciliation_issues},
        ['Pending payment has previous submission attempts'],
        'Previous submission attempt explained'
    );

    ok(
        $rows{1146}->{requires_attention},
        'Pending payment with existing Square ID flagged'
    );

    is_deeply(
        $rows{1146}->{reconciliation_issues},
        ['Pending payment already has a Square payment ID'],
        'Existing Square payment ID explained'
    );

    is(
        $rows{1146}->{square_payment_id},
        'EXISTING_SQUARE_PAYMENT',
        'Existing Square payment ID remains visible'
    );

    $dbh->do(qq{
        UPDATE `$table`
        SET square_payment_id = ''
        WHERE accountlines_id = 1146
    });

    $history = $cash->reconciliation_history(
        status => 'pending',
    );

    %rows = map {
        $_->{accountlines_id} => $_
    } @{$history};

    ok(
        $rows{1146}->{requires_attention},
        'Empty but non-null Square payment ID flagged'
    );

    is_deeply(
        $rows{1146}->{reconciliation_issues},
        ['Pending payment already has a Square payment ID'],
        'Empty Square payment ID inconsistency explained'
    );

    eval {
        $cash->reconciliation_history(status => 'invalid');
    };

    like($@, qr/Invalid reconciliation status/, 'Invalid status rejected');

    eval {
        $cash->reconciliation_history(environment => 'invalid');
    };

    like($@, qr/Invalid reconciliation environment/, 'Invalid environment rejected');

    eval {
        $cash->reconciliation_history(limit => 1001);
    };

    like($@, qr/Invalid reconciliation history limit/, 'Invalid limit rejected');

    1;
};

my $error = $@;

$dbh->rollback();

BAIL_OUT($error) unless $success;

my ($after) = $dbh->selectrow_array(
    "SELECT COUNT(*) FROM `$table`"
);

is($after, $before, 'Temporary reconciliation records removed');

done_testing();

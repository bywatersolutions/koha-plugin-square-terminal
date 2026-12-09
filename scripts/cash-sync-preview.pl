#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Getopt::Long;
use Data::Dumper;

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;

my $initialize = 0;
my $test_mode = 0;
my $preview_queue = 0;
my $start_after_id;
my $register_id = 1;

GetOptions(
    'initialize'       => \$initialize,
    'test-mode'        => \$test_mode,
    'preview-queue'    => \$preview_queue,
    'start-after-id=i' => \$start_after_id,
    'register-id=i'    => \$register_id,
) or die "Invalid options\n";

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

if ($initialize) {
    $plugin->_create_cash_sync_table();
    say 'Cash synchronization table initialized.';
    exit;
}

my $cash_payments =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments
        ->new( plugin => $plugin );

my %args;

if ($test_mode) {
    die "A nonnegative --start-after-id is required in test mode\n"
        unless defined $start_after_id && $start_after_id >= 0;

    die "Invalid register ID\n" unless $register_id > 0;

    $args{config} = {
        enabled        => 1,
        mapping        => {
            $register_id => 'TEST_LOCATION',
        },
        boundaries     => {
            $register_id => $start_after_id,
        },
        environment    => 'sandbox',
        currency       => 'USD',
        square_version => '2025-01-23',
        config_fingerprint => ('a' x 64),
    };
}

my $result = $preview_queue
    ? $cash_payments->preview_queue(%args)
    : $cash_payments->dry_run(%args);

local $Data::Dumper::Sortkeys = 1;

say Dumper($result);
say 'Dry run complete. No payments were submitted to Square.';

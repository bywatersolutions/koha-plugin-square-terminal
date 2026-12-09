#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use YAML qw(Dump);

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my $cash_payments = bless {
    plugin => $plugin,
}, 'Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments';

my %stored = (
    EnableCashSync         => 1,
    SquareAccessToken      => 'TEST_TOKEN',
    SquareEnvironment      => 'sandbox',
    Currency               => 'USD',
    SquareVersion          => '2025-01-23',
    CashLocationMapping    => Dump({ 1 => 'TEST_LOCATION' }),
    CashRegisterBoundaries => Dump({ 1 => 915 }),
);

$stored{CashConfigFingerprint} =
    $plugin->_cash_config_fingerprint(
        token       => $stored{SquareAccessToken},
        environment => $stored{SquareEnvironment},
        currency    => $stored{Currency},
        version     => $stored{SquareVersion},
    );

my %original = %stored;

{
    no warnings qw(redefine once);

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::retrieve_data =
        sub {
            my ($self, $key) = @_;
            return $stored{$key};
        };

    my $config = $cash_payments->_get_verified_config();

    ok(
        $config->{enabled},
        'Valid configuration accepted'
    );

    is(
        $config->{environment},
        'sandbox',
        'Correct environment returned'
    );

    is(
        $config->{config_fingerprint},
        $stored{CashConfigFingerprint},
        'Configuration fingerprint verified'
    );

    ok(
        !exists $config->{token}
            && !exists $config->{access_token}
            && !exists $config->{SquareAccessToken},
        'Access token not exposed in returned configuration'
    );

    for my $case (
        ['Changed token', 'SquareAccessToken',
            'DIFFERENT_TOKEN', qr/fingerprint mismatch/],

        ['Changed environment', 'SquareEnvironment',
            'production', qr/fingerprint mismatch/],

        ['Changed API version', 'SquareVersion',
            '2026-01-01', qr/fingerprint mismatch/],

        ['Missing token', 'SquareAccessToken',
            '', qr/token is not configured/],

        ['Invalid environment', 'SquareEnvironment',
            'invalid', qr/Invalid Square environment/],

        ['Unsupported currency', 'Currency',
            'CAD', qr/Unsupported cash synchronization currency/],

        ['Invalid fingerprint', 'CashConfigFingerprint',
            'invalid', qr/fingerprint mismatch/],
    ) {
        my ($description, $key, $value, $expected) = @{$case};

        %stored = %original;
        $stored{$key} = $value;

        my $success = eval {
            $cash_payments->_get_verified_config();
            1;
        };

        my $error = $@;

        ok(!$success, "$description rejected");

        like(
            $error,
            $expected,
            "$description produces expected error"
        );
    }

    %stored = %original;
    $stored{EnableCashSync} = 0;
    delete $stored{SquareAccessToken};

    $config = $cash_payments->_get_verified_config();

    ok(
        !$config->{enabled},
        'Disabled synchronization does not require credentials'
    );
}

done_testing();

#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;

my $plugin = bless {},
    'Koha::Plugin::Com::ByWaterSolutions::SquareTerminal';

my $discovery_response = {
    ok => 1,
    locations => [
        {
            id       => 'LOCATION_USD',
            name     => 'Test Library',
            currency => 'USD',
            status   => 'ACTIVE',
        },
        {
            id       => 'LOCATION_CAD',
            name     => 'Other Library',
            currency => 'CAD',
            status   => 'ACTIVE',
        },
    ],
};

{
    no warnings qw(redefine once);

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::_discover_square_locations =
        sub { return $discovery_response };

    my %args = (
        token       => 'TEST_TOKEN',
        environment => 'sandbox',
        currency    => 'USD',
        version     => '2025-01-23',
    );

    my $errors = $plugin->_validate_cash_locations(
        %args,
        mapping => { 1 => 'LOCATION_USD' },
    );

    is(
        scalar @{$errors},
        0,
        'Valid USD location accepted'
    );

    $errors = $plugin->_validate_cash_locations(
        %args,
        mapping => { 1 => 'UNKNOWN_LOCATION' },
    );

    is(
        scalar @{$errors},
        1,
        'Unknown location rejected'
    );

    like(
        $errors->[0],
        qr/unavailable or inactive/,
        'Unknown location produces meaningful error'
    );

    $errors = $plugin->_validate_cash_locations(
        %args,
        mapping => { 1 => 'LOCATION_CAD' },
    );

    is(
        scalar @{$errors},
        1,
        'Currency mismatch rejected'
    );

    like(
        $errors->[0],
        qr/does not support USD/,
        'Currency mismatch produces meaningful error'
    );

    $errors = $plugin->_validate_cash_locations(
        %args,
        currency => 'CAD',
        mapping => { 1 => 'LOCATION_CAD' },
    );

    like(
        $errors->[0],
        qr/supports USD only/,
        'Unsupported currency rejected'
    );

    $errors = $plugin->_validate_cash_locations(
        %args,
        mapping => { 1 => 'LOCATION_USD', 2 => 'LOCATION_USD' },
    );

    is(
        scalar @{$errors},
        0,
        'Multiple registers can share a Square location'
    );

    $discovery_response = {
        ok    => 0,
        error => 'HTTP 401',
    };

    $errors = $plugin->_validate_cash_locations(
        %args,
        mapping => { 1 => 'LOCATION_USD' },
    );

    like(
        $errors->[0],
        qr/Unable to validate/,
        'Square discovery failure prevents validation'
    );
}


# Test cash synchronization activation boundaries.

my %stored_data;

{
    no warnings qw(redefine once);

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::retrieve_data =
        sub {
            my ( $self, $key ) = @_;
            return $stored_data{$key};
        };

    my %credentials = (
        token       => 'TEST_TOKEN',
        environment => 'sandbox',
        currency    => 'USD',
        version     => '2025-01-23',
    );

    my $fingerprint =
        $plugin->_cash_config_fingerprint(%credentials);

    my %args = (
        enabled        => 1,
        mapping        => { 1 => 'LOCATION_USD' },
        fingerprint    => $fingerprint,
        current_max_id => 1200,
    );

    is_deeply(
        $plugin->_cash_register_boundaries(%args),
        { 1 => 1200 },
        'Initial activation establishes a new boundary'
    );

    %stored_data = (
        EnableCashSync         => 1,
        CashLocationMapping    => "---\n1: LOCATION_USD\n",
        CashRegisterBoundaries => "---\n1: 915\n",
        CashConfigFingerprint  => $fingerprint,
    );

    is_deeply(
        $plugin->_cash_register_boundaries(%args),
        { 1 => 915 },
        'Unchanged configuration preserves existing boundary'
    );

    is_deeply(
        $plugin->_cash_register_boundaries(
            %args,
            mapping => {
                1 => 'LOCATION_USD',
                2 => 'LOCATION_USD',
            },
        ),
        { 1 => 915, 2 => 1200 },
        'New register receives an independent boundary'
    );

    is_deeply(
        $plugin->_cash_register_boundaries(
            %args,
            mapping => { 1 => 'NEW_LOCATION' },
        ),
        { 1 => 1200 },
        'Changed location establishes a new boundary'
    );

    is_deeply(
        $plugin->_cash_register_boundaries(
            %args,
            mapping => {},
        ),
        {},
        'Removed register no longer has an active boundary'
    );

    is_deeply(
        $plugin->_cash_register_boundaries(
            %args,
            enabled => 0,
        ),
        {},
        'Disabling synchronization clears active boundaries'
    );

    $stored_data{EnableCashSync} = 0;

    is_deeply(
        $plugin->_cash_register_boundaries(%args),
        { 1 => 1200 },
        'Re-enabling synchronization establishes a new boundary'
    );

    $stored_data{EnableCashSync} = 1;

    for my $change (
        [ token       => 'NEW_TOKEN' ],
        [ environment => 'production' ],
        [ currency    => 'CAD' ],
        [ version     => '2026-01-22' ],
    ) {
        my ( $key, $value ) = @{$change};

        my $changed_fingerprint =
            $plugin->_cash_config_fingerprint(
                %credentials,
                $key => $value,
            );

        isnt(
            $changed_fingerprint,
            $fingerprint,
            "Changing $key changes configuration fingerprint"
        );

        is_deeply(
            $plugin->_cash_register_boundaries(
                %args,
                fingerprint => $changed_fingerprint,
            ),
            { 1 => 1200 },
            "Changing $key establishes a new boundary"
        );
    }

    $stored_data{CashRegisterBoundaries} = "---\n1: invalid\n";

    is_deeply(
        $plugin->_cash_register_boundaries(%args),
        { 1 => 1200 },
        'Invalid stored boundary is replaced'
    );

    $stored_data{CashRegisterBoundaries} = '';

    is_deeply(
        $plugin->_cash_register_boundaries(%args),
        { 1 => 1200 },
        'Missing stored boundary is initialized'
    );
}


done_testing();

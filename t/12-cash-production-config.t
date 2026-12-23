#!/usr/bin/env perl

use Modern::Perl;
use Test::More;
use CGI;
use YAML qw(Load);
use LWP::UserAgent;

use Koha::Database;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my $dbh = Koha::Database->new->schema->storage->dbh;

my ($database) = $dbh->selectrow_array('SELECT DATABASE()');

plan skip_all => 'Requires the kohadev test database'
    unless $database eq 'koha_kohadev';

{
    package Local::SquareTestRegister;

    sub id { 123456 }
    sub archived { 0 }

    package Local::SquareTestRegisters;

    sub as_list {
        return bless {}, 'Local::SquareTestRegister';
    }
}

my @keys = qw(
    EnableCashSync
    AllowProductionCashSync
    PauseCashSync
    CashLocationMapping
    CashRegisterBoundaries
    SquareEnvironment
    EmergencyCashStop
);

my %real_before = map {
    $_ => $plugin->retrieve_data($_)
} @keys;

my %stored;
my $save_count = 0;
my $redirect_count = 0;
my $block_save = 0;
my $validation_errors;
my $api_calls = 0;

my $original_configure = $plugin->can('configure');

{
    no warnings qw(redefine once);

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::retrieve_data =
        sub {
            my ($self, $key) = @_;
            return $stored{$key};
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::store_data =
        sub {
            my ($self, $data) = @_;

            @stored{keys %{$data}} = values %{$data};

            $save_count++;

            return 1;
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::go_home =
        sub {
            $redirect_count++;
            return;
        };

    local *Koha::Cash::Registers::search =
        sub {
            return bless {}, 'Local::SquareTestRegisters';
        };

    local *Koha::Cash::Registers::find =
        sub {
            return bless {}, 'Local::SquareTestRegister';
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::_validate_cash_locations =
        sub {
            return [];
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::_cash_config_change_errors =
        sub {
            return $block_save
                ? ['Simulated outstanding cash payments']
                : [];
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::configure =
        sub {
            my ($self, $args) = @_;

            if ($args && $args->{validation_failed}) {
                $validation_errors = $args->{validation_errors};
                return;
            }

            return $original_configure->(@_);
        };

    local *LWP::UserAgent::request =
        sub {
            $api_calls++;
            die 'Real HTTP requests prohibited during configuration tests';
        };

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API::_square_request =
        sub {
            $api_calls++;
            die 'Real Square requests prohibited during configuration tests';
        };

    my $submit = sub {
        my (%overrides) = @_;

        my %params = (
            save                => 1,
            SquareAccessToken   => 'MOCK_CONFIGURATION_TOKEN',
            SquareEnvironment   => 'production',
            Currency            => 'USD',
            SquareVersion       => '2025-01-23',
            EnableCashSync      => 1,
            PauseCashSync       => 0,
            square_register_id  => 123456,
            square_device_id    => 'MOCK_TERMINAL',
            cash_location_123456 => 'MOCK_LOCATION',
            %overrides,
        );

        $validation_errors = undef;

        local $plugin->{cgi} = CGI->new(\%params);

        $plugin->configure();
    };

    $submit->();

    is(
        $stored{AllowProductionCashSync},
        0,
        'Production authorization defaults to disabled'
    );

    is($stored{EnableCashSync}, 1, 'Cash synchronization remains enabled');

    $submit->(AllowProductionCashSync => 1);

    is($stored{AllowProductionCashSync}, 1, 'Explicit authorization is saved');

    is($stored{SquareEnvironment}, 'production', 'Production environment preserved');

    my $boundaries = $stored{CashRegisterBoundaries};

    $submit->(
        AllowProductionCashSync => 1,
        PauseCashSync => 1,
    );

    is($stored{AllowProductionCashSync}, 1, 'Pause preserves authorization');

    is($stored{PauseCashSync}, 1, 'Pause setting saved');

    is(
        $stored{CashRegisterBoundaries},
        $boundaries,
        'Pause preserves activation boundaries'
    );

    $submit->();

    is($stored{AllowProductionCashSync}, 0, 'Unchecking revokes authorization');

    for my $invalid ('0', '2', 'yes') {
        $submit->(AllowProductionCashSync => $invalid);

        is(
            $stored{AllowProductionCashSync},
            0,
            "Invalid authorization value '$invalid' rejected"
        );
    }

    $submit->(AllowProductionCashSync => 1);

    $submit->(
        EnableCashSync => 0,
        AllowProductionCashSync => 1,
    );

    is($stored{EnableCashSync}, 0, 'Cash synchronization disabled');

    is(
        $stored{AllowProductionCashSync},
        0,
        'Disabling cash synchronization clears production authorization'
    );

    $submit->(AllowProductionCashSync => 1);

    $submit->(
        SquareEnvironment => 'sandbox',
        AllowProductionCashSync => 1,
    );

    is($stored{SquareEnvironment}, 'sandbox', 'Environment changed to Sandbox');

    is(
        $stored{AllowProductionCashSync},
        0,
        'Switching to Sandbox clears production authorization'
    );

    is_deeply(
        Load($stored{RegisterMapping}),
        { 123456 => 'MOCK_TERMINAL' },
        'Existing card payment mapping is unaffected'
    );

    my $before_failure = $save_count;

    $block_save = 1;

    $submit->(AllowProductionCashSync => 1);

    is($save_count, $before_failure, 'Blocked configuration change is not saved');

    is(
        $stored{AllowProductionCashSync},
        0,
        'Failed configuration change does not grant authorization'
    );

    is_deeply(
        $validation_errors,
        ['Simulated outstanding cash payments'],
        'Existing configuration protection error preserved'
    );

    is($redirect_count, $save_count, 'Successful saves return to plugin management');

    is($api_calls, 0, 'No live Square requests made');
}

is_deeply(
    { map { $_ => $plugin->retrieve_data($_) } @keys },
    \%real_before,
    'Actual saved plugin configuration remains unchanged'
);

done_testing();

#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use Koha::Database;
use C4::Context;
use UUID;

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my $schema = Koha::Database->new->schema;
my $dbh = $schema->storage->dbh;

my $uuid;
my $suffix;

UUID::generate($uuid);
UUID::unparse($uuid, $suffix);

my $key_one = "CashSyncTestOne_$suffix";
my $key_two = "CashSyncTestTwo_$suffix";

my ($context_id) = C4::Context->dbh->selectrow_array(
    'SELECT CONNECTION_ID()'
);

my ($schema_id) = $dbh->selectrow_array(
    'SELECT CONNECTION_ID()'
);

is(
    $context_id,
    $schema_id,
    'Configuration storage shares the schema connection'
);

my $success = eval {
    $plugin->_with_cash_sync_lock(
        dbh => $dbh,
        callback => sub {
            $schema->txn_do(sub {
                $plugin->store_data({
                    $key_one => 'temporary_value_one',
                    $key_two => 'temporary_value_two',
                });

                is(
                    $plugin->retrieve_data($key_one),
                    'temporary_value_one',
                    'First configuration value visible inside transaction'
                );

                is(
                    $plugin->retrieve_data($key_two),
                    'temporary_value_two',
                    'Second configuration value visible inside transaction'
                );

                die 'Simulated configuration save failure';
            });
        },
    );

    1;
};

my $error = $@;

ok(!$success, 'Configuration save failure propagated');

like(
    $error,
    qr/Simulated configuration save failure/,
    'Original configuration exception preserved'
);

my ($remaining) = $dbh->selectrow_array(
    q{
        SELECT COUNT(*)
        FROM plugin_data
        WHERE plugin_class = ?
          AND plugin_key IN (?, ?)
    },
    undef,
    ref($plugin),
    $key_one,
    $key_two,
);

is(
    $remaining,
    0,
    'Failed configuration save rolled back both values'
);

# Defensive cleanup, even if rollback did not work.

$dbh->do(
    q{
        DELETE FROM plugin_data
        WHERE plugin_class = ?
          AND plugin_key IN (?, ?)
    },
    undef,
    ref($plugin),
    $key_one,
    $key_two,
);

my ($free) = $dbh->selectrow_array(
    'SELECT IS_FREE_LOCK(?)',
    undef,
    $plugin->_cash_sync_lock_name($dbh),
);

is(
    $free,
    1,
    'Configuration failure released synchronization lock'
);

done_testing();

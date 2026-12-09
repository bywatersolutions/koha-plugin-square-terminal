#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use Koha::Database;

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;

my $plugin =
    Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

my $dbh = Koha::Database->new->schema->storage->dbh;

my $second_dbh = $dbh->clone({
    RaiseError => 1,
    PrintError => 0,
    AutoCommit => 1,
});

my $lock_name = $plugin->_cash_sync_lock_name($dbh);

ok(
    length($lock_name) <= 64,
    'Lock name fits database lock name limit'
);

is(
    $plugin->_cash_sync_lock_name($second_dbh),
    $lock_name,
    'Independent connections use the same lock name'
);

my $result = $plugin->_with_cash_sync_lock(
    dbh => $dbh,
    callback => sub {
        return 'SUCCESS';
    },
);

ok(
    $result->{acquired},
    'Synchronization lock acquired'
);

is(
    $result->{result},
    'SUCCESS',
    'Callback result preserved'
);

$result = $plugin->_with_cash_sync_lock(
    dbh => $dbh,
    callback => sub {
        my $second_result = $plugin->_with_cash_sync_lock(
            dbh => $second_dbh,
            timeout => 0,
            callback => sub {
                fail('Concurrent callback must not execute');
            },
        );

        ok(
            !$second_result->{acquired},
            'Concurrent worker cannot acquire the lock'
        );

        return 1;
    },
);

ok(
    $result->{acquired},
    'Original worker retains its lock'
);

$result = $plugin->_with_cash_sync_lock(
    dbh => $second_dbh,
    callback => sub {
        return 1;
    },
);

ok(
    $result->{acquired},
    'Lock becomes available after callback completes'
);

my $success = eval {
    $plugin->_with_cash_sync_lock(
        dbh => $dbh,
        callback => sub {
            die 'Simulated worker failure';
        },
    );

    1;
};

ok(
    !$success,
    'Callback exception propagated'
);

like(
    $@,
    qr/Simulated worker failure/,
    'Original exception preserved'
);

$result = $plugin->_with_cash_sync_lock(
    dbh => $second_dbh,
    callback => sub {
        return 1;
    },
);

ok(
    $result->{acquired},
    'Lock released after callback exception'
);

my ($free) = $dbh->selectrow_array(
    'SELECT IS_FREE_LOCK(?)',
    undef,
    $lock_name
);

is(
    $free,
    1,
    'No synchronization lock remains held'
);

$second_dbh->disconnect();

done_testing();

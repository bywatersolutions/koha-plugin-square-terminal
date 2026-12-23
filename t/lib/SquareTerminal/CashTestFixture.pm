package SquareTerminal::CashTestFixture;

use Modern::Perl;

sub create {
    my ( $class, %args ) = @_;

    my $dbh = $args{dbh}
        or die 'Database handle required';

    my ($database) = $dbh->selectrow_array(
        'SELECT DATABASE()'
    );

    die 'Cash fixtures require the kohadev test database'
        unless defined $database
            && $database eq 'koha_kohadev';

    die 'Cash fixtures require an active transaction'
        if $dbh->{AutoCommit};

    my ($branchcode) = $dbh->selectrow_array(
        q{
            SELECT branchcode
            FROM branches
            ORDER BY branchcode
            LIMIT 1
        }
    );

    die 'No test library available'
        unless defined $branchcode;

    my ($borrowernumber) = $dbh->selectrow_array(
        q{
            SELECT borrowernumber
            FROM borrowers
            WHERE branchcode = ?
            ORDER BY borrowernumber
            LIMIT 1
        },
        undef,
        $branchcode,
    );

    my $name = sprintf(
        'SQTEST_%08x%07x',
        time(),
        int(rand(0xFFFFFFF)),
    );

    $dbh->do(
        q{
            INSERT INTO cash_registers
                (name, description, branch,
                 branch_default, archived)
            VALUES (?, ?, ?, 0, 0)
        },
        undef,
        $name,
        'Temporary Square synchronization test register',
        $branchcode,
    );

    my ($register_id) = $dbh->selectrow_array(
        'SELECT LAST_INSERT_ID()'
    );

    die 'Unable to create test cash register'
        unless $register_id;

    my $insert_payment = sub {
        my (%payment) = @_;

        $dbh->do(
            q{
                INSERT INTO accountlines
                    (
                        borrowernumber,
                        date,
                        amount,
                        amountoutstanding,
                        description,
                        credit_type_code,
                        payment_type,
                        status,
                        register_id,
                        interface,
                        branchcode
                    )
                VALUES (
                    ?, CURRENT_TIMESTAMP,
                    ?, 0, ?, ?, 'CASH',
                    ?, ?, 'intranet', ?
                )
            },
            undef,
            $payment{borrowernumber},
            $payment{amount},
            'Temporary Square synchronization test payment',
            $payment{credit_type_code},
            $payment{status},
            $register_id,
            $branchcode,
        );

        my ($id) = $dbh->selectrow_array(
            'SELECT LAST_INSERT_ID()'
        );

        die 'Unable to create test payment'
            unless $id;

        return $id;
    };

    my $historical_id = $insert_payment->(
        credit_type_code => 'PURCHASE',
        amount           => -1,
    );

    my $purchase_id = $insert_payment->(
        credit_type_code => 'PURCHASE',
        amount           => -3,
    );

    my $payment_id = $insert_payment->(
        credit_type_code => 'PAYMENT',
        amount           => -5,
        borrowernumber   => $borrowernumber,
    );

    my $voided_id = $insert_payment->(
        credit_type_code => 'PURCHASE',
        amount           => -2,
        status           => 'VOID',
    );

    return {
        register_id    => $register_id,
        register_name  => $name,
        branchcode     => $branchcode,
        boundary       => $historical_id,
        historical_id  => $historical_id,
        purchase_id    => $purchase_id,
        payment_id     => $payment_id,
        voided_id      => $voided_id,
    };
}


sub create_committed {
    my ( $class, %args ) = @_;

    my $dbh = $args{dbh};

    die 'Committed fixtures require autocommit'
        unless $dbh->{AutoCommit};

    my $fixture;

    my $success = eval {
        $dbh->begin_work()
            or die 'Unable to begin fixture transaction';

        $fixture = $class->create(%args);

        $dbh->commit()
            or die 'Unable to commit fixture';

        1;
    };

    my $error = $@;

    unless ($success) {
        $dbh->rollback() unless $dbh->{AutoCommit};
        die $error;
    }

    return $fixture;
}

sub cleanup_committed {
    my ( $class, %args ) = @_;

    my $dbh     = $args{dbh};
    my $fixture = $args{fixture};
    my $table   = $args{table};

    my ($database) = $dbh->selectrow_array(
        'SELECT DATABASE()'
    );

    die 'Fixture cleanup requires the kohadev database'
        unless $database eq 'koha_kohadev';

    die 'Fixture cleanup requires autocommit'
        unless $dbh->{AutoCommit};

    die 'Invalid synchronization table'
        unless $table =~ /^\w+$/;

    my $register_id = $fixture->{register_id};

    my @ids = @{$fixture}{
        qw(historical_id purchase_id payment_id voided_id)
    };

    $dbh->begin_work()
        or die 'Unable to begin fixture cleanup';

    my $success = eval {

        my ($name) = $dbh->selectrow_array(
            'SELECT name FROM cash_registers WHERE id = ? FOR UPDATE',
            undef,
            $register_id,
        );

        die 'Unexpected fixture register'
            unless defined $name
                && $name eq $fixture->{register_name}
                && $name =~ /^SQTEST_/;

        my ($ledger_count) = $dbh->selectrow_array(
            "SELECT COUNT(*) FROM `$table` WHERE register_id = ?",
            undef,
            $register_id,
        );

        die 'Fixture synchronization records must be removed first'
            if $ledger_count;

        my $deleted = $dbh->do(
            q{
                DELETE FROM accountlines
                WHERE register_id = ?
                  AND accountlines_id IN (?, ?, ?, ?)
                  AND description =
                      'Temporary Square synchronization test payment'
            },
            undef,
            $register_id,
            @ids,
        );

        die 'Unexpected number of fixture payments'
            unless defined $deleted && $deleted == 4;

        my ($remaining) = $dbh->selectrow_array(
            'SELECT COUNT(*) FROM accountlines WHERE register_id = ?',
            undef,
            $register_id,
        );

        die 'Unexpected payments associated with fixture register'
            if $remaining;

        my $removed = $dbh->do(
            'DELETE FROM cash_registers WHERE id = ? AND name = ?',
            undef,
            $register_id,
            $name,
        );

        die 'Unable to remove fixture register'
            unless defined $removed && $removed == 1;

        $dbh->commit()
            or die 'Unable to commit fixture cleanup';

        1;
    };

    my $error = $@;

    unless ($success) {
        $dbh->rollback() unless $dbh->{AutoCommit};
        die $error;
    }

    return 1;
}


sub create_isolated {
    my ( $class, %args ) = @_;

    my $dbh = $args{dbh};
    my $source = $args{source_table};

    my ($database) = $dbh->selectrow_array(
        'SELECT DATABASE()'
    );

    die 'Isolated fixtures require the kohadev database'
        unless $database eq 'koha_kohadev';

    die 'Isolated fixtures require autocommit'
        unless $dbh->{AutoCommit};

    die 'Unexpected source ledger'
        unless $source eq
            'koha_plugin_com_bywatersolutions_squareterminal_cash_payments';

    my $table = sprintf(
        'sqcash_test_%08x%08x',
        time(),
        int(rand(0xFFFFFFFF)),
    );

    $dbh->do("CREATE TABLE `$table` LIKE `$source`")
        or die 'Unable to create isolated test ledger';

    my $fixture = eval {
        $class->create_committed(dbh => $dbh);
    };

    unless ($fixture) {
        my $error = $@;
        $dbh->do("DROP TABLE `$table`");
        die $error;
    }

    $fixture->{ledger_table} = $table;

    return $fixture;
}

sub drop_isolated_ledger {
    my ( $class, %args ) = @_;

    my $dbh = $args{dbh};
    my $table = $args{fixture}->{ledger_table};

    my ($database) = $dbh->selectrow_array(
        'SELECT DATABASE()'
    );

    die 'Isolated ledger cleanup requires kohadev'
        unless $database eq 'koha_kohadev';

    die 'Isolated ledger cleanup requires autocommit'
        unless $dbh->{AutoCommit};

    die 'Invalid isolated ledger name'
        unless $table =~ /^sqcash_test_[0-9a-f]{16}$/;

    my ($count) = $dbh->selectrow_array(
        "SELECT COUNT(*) FROM `$table`"
    );

    die 'Isolated ledger still contains test records'
        if $count;

    $dbh->do("DROP TABLE `$table`")
        or die 'Unable to remove isolated test ledger';

    return 1;
}

1;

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
        branchcode     => $branchcode,
        boundary       => $historical_id,
        historical_id  => $historical_id,
        purchase_id    => $purchase_id,
        payment_id     => $payment_id,
        voided_id      => $voided_id,
    };
}

1;

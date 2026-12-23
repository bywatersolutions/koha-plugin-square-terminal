package Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;

use Modern::Perl;

use Koha::Database;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API ();
use YAML qw(Load);
use UUID;
use Math::BigFloat;
use Mojo::JSON qw(encode_json decode_json);

=head1 NAME

Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments

=head1 DESCRIPTION

Select and synchronize eligible Koha cash payments with Square.

=cut

sub new {
    my ( $class, %args ) = @_;

    die 'A Square Terminal plugin instance is required'
        unless $args{plugin};

    return bless {
        plugin => $args{plugin},
        dbh    => Koha::Database->new->schema->storage->dbh,
    }, $class;
}

=head2 get_config

Retrieve the cash synchronization configuration.

=cut

sub get_config {
    my ($self) = @_;

    my $plugin = $self->{plugin};

    my $mapping_yaml =
        $plugin->retrieve_data('CashLocationMapping') // '';

    my $mapping = {};

    if ( $mapping_yaml =~ /\S/ ) {
        my $parsed = eval { Load($mapping_yaml) };

        die 'Invalid cash location mapping configuration'
            if $@ || ref($parsed) ne 'HASH';

        $mapping = $parsed;
    }

    my $boundaries_yaml =
        $plugin->retrieve_data('CashRegisterBoundaries') // '';

    my $boundaries = {};

    if ( $boundaries_yaml =~ /\S/ ) {
        my $parsed = eval { Load($boundaries_yaml) };

        die 'Invalid cash register activation boundaries'
            if $@ || ref($parsed) ne 'HASH';

        $boundaries = $parsed;
    }

    return {
        boundaries => $boundaries,
        enabled => $plugin->retrieve_data('EnableCashSync') ? 1 : 0,
        paused => $plugin->retrieve_data('PauseCashSync') ? 1 : 0,
        mapping => $mapping,
        config_fingerprint =>
            $plugin->retrieve_data('CashConfigFingerprint'),
        environment =>
            $plugin->retrieve_data('SquareEnvironment') || 'sandbox',
        currency =>
            $plugin->retrieve_data('Currency') || 'USD',
        square_version =>
            $plugin->retrieve_data('SquareVersion') || '2025-01-23',
    };
}

=head2 find_candidates

Return eligible cash payments that have not already been queued.

This method does not modify Koha or contact Square.

=cut

sub find_candidates {
    my ( $self, %args ) = @_;

    my $config = $args{config} || $self->get_config();

    return [] unless $config->{enabled};

    my $boundaries = $config->{boundaries};

    die 'Cash register activation boundaries are missing'
        unless ref($boundaries) eq 'HASH';

    my $mapping = $config->{mapping};

    die 'Invalid cash location mapping'
        unless ref($mapping) eq 'HASH';

    my @register_ids = sort { $a <=> $b } grep {
        /^\d+$/ && defined $mapping->{$_}
            && length $mapping->{$_}
    } keys %{$mapping};

    return [] unless @register_ids;

    my $limit = $args{limit} // 100;

    die 'Invalid candidate limit'
        unless $limit =~ /^\d+$/
            && $limit >= 1
            && $limit <= 1000;

    my $table = $self->{plugin}
        ->get_qualified_table_name('cash_payments');

    my @conditions;
    my @bind_values;

    for my $register_id (@register_ids) {

        my $boundary = $boundaries->{$register_id};

        die "Missing or invalid activation boundary for register $register_id"
            unless defined $boundary
                && $boundary =~ /^\d+$/;

        push @conditions,
            '(a.register_id = ? AND a.accountlines_id > ?)';

        push @bind_values, $register_id, $boundary;
    }

    my $register_conditions = join ' OR ', @conditions;

    my $sql = qq{
        SELECT
            a.accountlines_id,
            a.credit_type_code,
            a.payment_type,
            a.amount,
            a.register_id,
            a.branchcode,
            a.date,
            a.status
        FROM accountlines a
        INNER JOIN cash_registers r
            ON r.id = a.register_id
        LEFT JOIN `$table` s
            ON s.accountlines_id = a.accountlines_id
        WHERE a.payment_type = 'CASH'
            AND a.credit_type_code IN ('PAYMENT', 'PURCHASE')
            AND a.interface = 'intranet'
            AND a.amount < 0
            AND (a.status IS NULL OR a.status <> 'VOID')
            AND r.archived = 0
            AND ($register_conditions)
            AND s.accountlines_id IS NULL
        ORDER BY a.accountlines_id
        LIMIT $limit
    };

    my $rows = $self->{dbh}->selectall_arrayref(
        $sql,
        { Slice => {} },
        @bind_values
    );

    for my $row (@{$rows}) {
        $row->{location_id} =
            $mapping->{ $row->{register_id} };

        $row->{environment} = $config->{environment};
        $row->{currency} = $config->{currency};
        $row->{config_fingerprint} =
            $config->{config_fingerprint};
    }

    return $rows;
}

=head2 dry_run

Return candidate payments without making changes or contacting Square.

=cut

sub dry_run {
    my ( $self, %args ) = @_;

    my $config = $args{config} || $self->get_config();

    my $candidates = $self->find_candidates(
        %args,
        config => $config,
    );

    return {
        enabled        => $config->{enabled},
        environment    => $config->{environment},
        currency       => $config->{currency},
        boundaries     => $config->{boundaries},
        count          => scalar @{$candidates},
        candidates     => $candidates,
    };
}


=head2 amount_to_cents

Convert a negative Koha credit amount into positive integer cents.

Currently supports USD only.

=cut

sub amount_to_cents {
    my ( $self, $amount, $currency ) = @_;

    die 'Cash synchronization currently supports USD only'
        unless defined $currency && $currency eq 'USD';

    die 'Invalid Koha cash payment amount'
        unless defined $amount
            && $amount =~ /^-\d+(?:\.\d+)?$/;

    my $cents = Math::BigFloat->new($amount)
        ->babs()
        ->bmul(100);

    die 'Cash payment amount must be greater than zero'
        unless $cents->is_pos();

    die 'Cash payment contains fractional cents'
        unless $cents->is_int();

    die 'Cash payment amount exceeds supported integer range'
        if $cents->bcmp('9007199254740991') > 0;

    return 0 + $cents->bstr();
}

=head2 build_payment_payload

Prepare a Square cash payment request.

No API request is made by this method.

=cut

sub build_payment_payload {
    my ( $self, $candidate, $idempotency_key ) = @_;

    die 'Invalid payment candidate'
        unless ref($candidate) eq 'HASH';

    die 'Invalid accountline ID'
        unless defined $candidate->{accountlines_id}
            && $candidate->{accountlines_id} =~ /^\d+$/;

    die 'Square location ID is required'
        unless defined $candidate->{location_id}
            && length $candidate->{location_id};

    die 'Invalid credit type'
        unless ($candidate->{credit_type_code} // '') eq 'PAYMENT'
            || ($candidate->{credit_type_code} // '') eq 'PURCHASE';

    unless ($idempotency_key) {
        my $uuid;
        UUID::generate($uuid);
        UUID::unparse($uuid, $idempotency_key);
    }

    die 'Invalid idempotency key'
        unless length($idempotency_key) <= 45;

    my $amount_cents = $self->amount_to_cents(
        $candidate->{amount},
        $candidate->{currency},
    );

    my $description =
        $candidate->{credit_type_code} eq 'PURCHASE'
            ? 'Koha cash POS purchase'
            : 'Koha cash patron payment';

    return {
        idempotency_key => $idempotency_key,
        source_id       => 'CASH',
        amount_money    => {
            amount   => $amount_cents,
            currency => $candidate->{currency},
        },
        cash_details => {
            buyer_supplied_money => {
                amount   => $amount_cents,
                currency => $candidate->{currency},
            },
        },
        location_id  => $candidate->{location_id},
        reference_id => 'koha-' . $candidate->{accountlines_id},
        note         => $description
            . ' | Accountline: ' . $candidate->{accountlines_id}
            . ' | Register: ' . $candidate->{register_id},
    };
}

=head2 preview_queue

Prepare payment payloads without storing or submitting them.

=cut

sub preview_queue {
    my ( $self, %args ) = @_;

    my $result = $self->dry_run(%args);

    my @payments;

    for my $candidate (@{ $result->{candidates} }) {
        push @payments, {
            accountlines_id => $candidate->{accountlines_id},
            register_id     => $candidate->{register_id},
            environment     => $candidate->{environment},
            payload         => $self->build_payment_payload(
                $candidate
            ),
        };
    }

    $result->{payments} = \@payments;

    return $result;
}


=head2 _queue_candidate

Store a prepared cash payment in the synchronization table.

An existing accountline retains its original payload and
idempotency key.

This method does not contact Square.

=cut

sub _queue_candidate {
    my ( $self, $candidate ) = @_;

    my $dbh = $self->{dbh};

    my $table = $self->{plugin}
        ->get_qualified_table_name('cash_payments');

    my $existing = $dbh->selectrow_hashref(
        qq{
            SELECT *
            FROM `$table`
            WHERE accountlines_id = ?
        },
        undef,
        $candidate->{accountlines_id}
    );

    return $existing if $existing;

    die 'Missing or invalid cash configuration fingerprint'
        unless defined $candidate->{config_fingerprint}
            && $candidate->{config_fingerprint} =~ /^[a-f0-9]{64}$/;

    my $payload = $self->build_payment_payload($candidate);

    $dbh->do(
        qq{
            INSERT INTO `$table` (
                accountlines_id,
                register_id,
                location_id,
                environment,
                config_fingerprint,
                amount_cents,
                currency,
                idempotency_key,
                request_payload,
                status
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
            ON DUPLICATE KEY UPDATE id = id
        },
        undef,
        $candidate->{accountlines_id},
        $candidate->{register_id},
        $candidate->{location_id},
        $candidate->{environment},
        $candidate->{config_fingerprint},
        $payload->{amount_money}->{amount},
        $candidate->{currency},
        $payload->{idempotency_key},
        encode_json($payload)
    );

    my $queued = $dbh->selectrow_hashref(
        qq{
            SELECT *
            FROM `$table`
            WHERE accountlines_id = ?
        },
        undef,
        $candidate->{accountlines_id}
    );

    die 'Unable to retrieve queued cash payment'
        unless $queued;

    return $queued;
}


=head2 _submit_square_payment

Submit a previously prepared cash payment to Square.

The caller must validate the queued payment and current configuration
before invoking this method.

This method does not modify the synchronization table.

=cut

sub _submit_square_payment {
    my ( $self, %args ) = @_;

    my $payload = $args{payload};

    die 'Invalid Square cash payment payload'
        unless ref($payload) eq 'HASH'
            && ($payload->{source_id} // '') eq 'CASH'
            && $payload->{idempotency_key}
            && $payload->{location_id}
            && ref($payload->{amount_money}) eq 'HASH';

    die 'Square access token is required'
        unless $args{token};

    die 'Invalid Square environment'
        unless ($args{environment} // '') =~ /^(sandbox|production)$/;

    $self->_assert_production_authorized(
        config           => {
            environment => $args{environment},
        },
        allow_production => $args{allow_production},
    );

    my $result = eval {
        Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API::_square_request(
            token          => $args{token},
            environment    => $args{environment},
            square_version => $args{square_version},
            method         => 'POST',
            path           => '/v2/payments',
            payload        => $payload,
        );
    };

    unless (ref($result) eq 'HASH') {
        return {
            ok     => 0,
            status => 'needs_review',
            error  => 'Square request outcome could not be determined',
        };
    }

    unless ($result->{ok}) {
        return {
            ok          => 0,
            status      => 'needs_review',
            http_status => $result->{status},
            error       => 'Square payment request was unsuccessful',
        };
    }

    my $payment =
        ref($result->{json}) eq 'HASH'
        ? $result->{json}->{payment}
        : undef;

    unless (
        ref($payment) eq 'HASH'
        && $payment->{id}
        && ($payment->{status} // '') eq 'COMPLETED'
        && ($payment->{source_type} // '') eq 'CASH'
        && ($payment->{location_id} // '') eq $payload->{location_id}
        && ref($payment->{amount_money}) eq 'HASH'
        && defined $payment->{amount_money}->{amount}
        && $payment->{amount_money}->{amount}
            == $payload->{amount_money}->{amount}
        && ($payment->{amount_money}->{currency} // '')
            eq $payload->{amount_money}->{currency}
    ) {
        return {
            ok     => 0,
            status => 'needs_review',
            error  => 'Square payment response could not be verified',
            square_payment_id =>
                ref($payment) eq 'HASH' ? $payment->{id} : undef,
        };
    }

    return {
        ok                => 1,
        status            => 'synced',
        square_payment_id => $payment->{id},
    };
}



=head2 _validate_queued_payment

Validate a queued payment against the current configuration
and original Koha accountline before submission.

Returns an error message when validation fails, or undef
when the payment is eligible for submission.

This method does not contact Square or modify financial records.

=cut

sub _validate_queued_payment {
    my ( $self, %args ) = @_;

    my $queued = $args{queued};
    my $config = $args{config};
    my $line   = $args{accountline};

    return 'Invalid queued payment'
        unless ref($queued) eq 'HASH';

    return 'Cash synchronization is disabled'
        unless ref($config) eq 'HASH'
            && $config->{enabled};

    return 'Payment is not pending'
        unless ($queued->{status} // '') eq 'pending';

    return 'Payment already has a Square payment ID'
        if defined $queued->{square_payment_id};

    return 'Payment has already been attempted'
        if ($queued->{attempts} // 0) != 0;

    return 'Missing or invalid configuration fingerprint'
        unless ($queued->{config_fingerprint} // '')
            =~ /^[a-f0-9]{64}$/
            && ($config->{config_fingerprint} // '')
            =~ /^[a-f0-9]{64}$/;

    return 'Square configuration has changed'
        unless $queued->{config_fingerprint}
            eq $config->{config_fingerprint};

    return 'Square environment has changed'
        unless ($queued->{environment} // '')
            eq ($config->{environment} // '');

    return 'Square currency has changed'
        unless ($queued->{currency} // '')
            eq ($config->{currency} // '');

    my $register_id = $queued->{register_id};

    return 'Invalid register ID'
        unless defined $register_id
            && $register_id =~ /^\d+$/;

    return 'Cash register is no longer mapped'
        unless ref($config->{mapping}) eq 'HASH'
            && $config->{mapping}->{$register_id};

    return 'Square location assignment has changed'
        unless $config->{mapping}->{$register_id}
            eq ($queued->{location_id} // '');

    my $boundary =
        ref($config->{boundaries}) eq 'HASH'
        ? $config->{boundaries}->{$register_id}
        : undef;

    return 'Invalid register activation boundary'
        unless defined $boundary
            && $boundary =~ /^\d+$/;

    return 'Invalid accountline ID'
        unless defined $queued->{accountlines_id}
            && $queued->{accountlines_id} =~ /^\d+$/;

    return 'Payment predates current register activation'
        unless $queued->{accountlines_id} > $boundary;

    return 'Original Koha payment no longer exists'
        unless ref($line) eq 'HASH';

    return 'Original accountline does not match'
        unless ($line->{accountlines_id} // '')
            eq $queued->{accountlines_id};

    return 'Original Koha payment has been voided'
        if ($line->{status} // '') eq 'VOID';

    return 'Original payment is no longer a cash payment'
        unless ($line->{payment_type} // '') eq 'CASH';

    return 'Original payment has an unsupported credit type'
        unless ($line->{credit_type_code} // '')
            =~ /^(PAYMENT|PURCHASE)$/;

    return 'Original payment was not recorded in the staff interface'
        unless ($line->{interface} // '') eq 'intranet';

    return 'Original payment register has changed'
        unless ($line->{register_id} // '') eq $register_id;

    return 'Cash register is unavailable or archived'
        unless defined $line->{register_archived}
            && !$line->{register_archived};

    my $amount_cents = eval {
        $self->amount_to_cents(
            $line->{amount},
            $queued->{currency},
        );
    };

    return 'Original payment amount is invalid'
        if $@ || !defined $amount_cents;

    return 'Original payment amount has changed'
        unless $amount_cents == $queued->{amount_cents};

    my $payload = eval {
        decode_json($queued->{request_payload});
    };

    return 'Stored Square payload is invalid'
        if $@ || ref($payload) ne 'HASH';

    my $expected_payload = eval {
        $self->build_payment_payload(
            {
                %{$line},
                currency    => $queued->{currency},
                location_id => $queued->{location_id},
            },
            $queued->{idempotency_key},
        );
    };

    return 'Unable to validate stored Square payload'
        if $@ || ref($expected_payload) ne 'HASH';

    require JSON::PP;

    my $json = JSON::PP->new->canonical;

    return 'Stored Square payload does not match original payment'
        unless $json->encode($payload)
            eq $json->encode($expected_payload);

    return undef;
}



=head2 _get_verified_config

Retrieve the current configuration and verify that its
fingerprint matches the configured Square credentials.

Must be called while holding the synchronization lock.

=cut

sub _assert_production_authorized {
    my ( $self, %args ) = @_;

    my $environment = $args{config}->{environment} // '';

    return 1 if $environment eq 'sandbox';

    die 'Invalid Square environment'
        unless $environment eq 'production';

    die 'Production cash synchronization is not authorized'
        unless (
            $self->{plugin}->retrieve_data('AllowProductionCashSync') // ''
        ) eq '1';

    die 'Production cash synchronization requires --allow-production'
        unless ($args{allow_production} // 0) eq '1';

    return 1;
}

sub _get_verified_config {
    my ($self) = @_;

    my $config = $self->get_config();

    return $config unless $config->{enabled};

    my $plugin = $self->{plugin};

    my $token = $plugin->retrieve_data('SquareAccessToken');

    die 'Square access token is not configured'
        unless defined $token && length $token;

    die 'Invalid Square environment'
        unless $config->{environment} =~ /^(sandbox|production)$/;

    die 'Unsupported cash synchronization currency'
        unless $config->{currency} eq 'USD';

    my $fingerprint = $plugin->_cash_config_fingerprint(
        token       => $token,
        environment => $config->{environment},
        currency    => $config->{currency},
        version     => $config->{square_version},
    );

    die 'Cash synchronization configuration fingerprint mismatch'
        unless ($config->{config_fingerprint} // '') eq $fingerprint;

    return $config;
}

=head2 populate_queue

Discover and persist eligible cash payments while holding
the shared synchronization lock.

This method does not contact Square.

=cut

sub populate_queue {
    my ( $self, %args ) = @_;

    my $dbh = $self->{dbh};
    my $plugin = $self->{plugin};

    die 'Queue population requires an autocommit connection'
        unless $dbh->{AutoCommit};

    my $lock = $plugin->_with_cash_sync_lock(
        dbh     => $dbh,
        timeout => 0,
        callback => sub {

            my $config = $self->_get_verified_config();

            return {
                enabled => 0,
                queued  => 0,
            } unless $config->{enabled};

            $self->_assert_production_authorized(
                config           => $config,
                allow_production => $args{allow_production},
            );

            my $candidates = $self->find_candidates(
                config => $config,
                limit  => $args{limit} // 100,
            );

            my @queued;

            for my $candidate (@{$candidates}) {
                my $payment = $self->_queue_candidate($candidate);

                push @queued, {
                    id              => $payment->{id},
                    accountlines_id => $payment->{accountlines_id},
                    amount_cents    => $payment->{amount_cents},
                    status          => $payment->{status},
                };
            }

            return {
                enabled  => 1,
                queued   => scalar @queued,
                payments => \@queued,
            };
        },
    );

    return {
        acquired => 0,
        queued   => 0,
        reason   => 'Cash synchronization is already running',
    } unless $lock->{acquired};

    return {
        acquired => 1,
        %{ $lock->{result} },
    };
}



=head2 _get_original_accountline

Retrieve the original Koha payment and current register status.

=cut

sub _get_original_accountline {
    my ( $self, $accountlines_id ) = @_;

    return $self->{dbh}->selectrow_hashref(
        q{
            SELECT
                a.accountlines_id,
                a.credit_type_code,
                a.payment_type,
                a.amount,
                a.register_id,
                a.interface,
                a.status,
                r.archived AS register_archived
            FROM accountlines a
            LEFT JOIN cash_registers r
                ON r.id = a.register_id
            WHERE a.accountlines_id = ?
        },
        undef,
        $accountlines_id,
    );
}

=head2 _process_pending_payment

Validate and submit a single pending cash payment.

Must be called while holding the synchronization lock
and using an autocommit database connection.

=cut

sub _process_pending_payment {
    my ( $self, %args ) = @_;

    my $queued = $args{queued};
    my $config = $args{config};

    my $dbh = $self->{dbh};
    my $plugin = $self->{plugin};

    die 'Payment submission requires autocommit'
        unless $dbh->{AutoCommit};

    die 'Cash synchronization is paused'
        if $config->{paused};

    $self->_assert_production_authorized(
        config           => $config,
        allow_production => $args{allow_production},
    );

    my $lock_name = $plugin->_cash_sync_lock_name($dbh);

    my ($owns_lock) = $dbh->selectrow_array(
        'SELECT IS_USED_LOCK(?) = CONNECTION_ID()',
        undef,
        $lock_name,
    );

    die 'Cash synchronization lock is required'
        unless $owns_lock;

    my $table =
        $plugin->get_qualified_table_name('cash_payments');

    my $line = $self->_get_original_accountline(
        $queued->{accountlines_id}
    );

    my $validation_error = $self->_validate_queued_payment(
        queued      => $queued,
        config      => $config,
        accountline => $line,
    );

    if ($validation_error) {

        my $status =
            $validation_error eq 'Original Koha payment has been voided'
            && !$queued->{attempts}
            ? 'cancelled'
            : 'needs_review';

        my $updated = $dbh->do(
            qq{
                UPDATE `$table`
                SET status = ?,
                    last_error = ?,
                    next_attempt_at = NULL
                WHERE id = ?
                  AND status = 'pending'
            },
            undef,
            $status,
            $validation_error,
            $queued->{id},
        );

        die 'Unable to persist payment validation outcome'
            unless defined $updated && $updated == 1;

        return {
            id              => $queued->{id},
            accountlines_id => $queued->{accountlines_id},
            status          => $status,
            error           => $validation_error,
        };
    }

    my $token = $plugin->retrieve_data('SquareAccessToken');

    die 'Square access token is not configured'
        unless defined $token && length $token;

    my $fingerprint = $plugin->_cash_config_fingerprint(
        token       => $token,
        environment => $config->{environment},
        currency    => $config->{currency},
        version     => $config->{square_version},
    );

    die 'Cash synchronization configuration fingerprint mismatch'
        unless $fingerprint eq $config->{config_fingerprint};

    my $payload = decode_json($queued->{request_payload});

    if ($self->_emergency_stop_active()) {
        return {
            id              => $queued->{id},
            accountlines_id => $queued->{accountlines_id},
            status          => 'pending',
            emergency_stopped => 1,
        };
    }

    $self->_assert_production_authorized(
        config           => $config,
        allow_production => $args{allow_production},
    );

    # Persist the submission attempt before contacting Square.

    my $claimed = $dbh->do(
        qq{
            UPDATE `$table`
            SET status = 'submitting',
                attempts = attempts + 1,
                last_error = NULL,
                next_attempt_at = NULL
            WHERE id = ?
              AND status = 'pending'
              AND attempts = 0
              AND square_payment_id IS NULL
        },
        undef,
        $queued->{id},
    );

    die 'Unable to claim pending payment'
        unless defined $claimed && $claimed == 1;

    my $result = eval {
        $self->_submit_square_payment(
            token            => $token,
            environment      => $config->{environment},
            square_version   => $config->{square_version},
            payload          => $payload,
            allow_production => $args{allow_production},
        );
    };

    unless (ref($result) eq 'HASH') {
        $result = {
            ok     => 0,
            status => 'needs_review',
            error  => 'Square submission outcome is uncertain',
        };
    }

    my $status =
        $result->{ok}
        && $result->{square_payment_id}
        && ($result->{status} // '') eq 'synced'
        ? 'synced'
        : 'needs_review';

    my $error = $status eq 'synced'
        ? undef
        : ($result->{error} // 'Square payment requires review');

    # Preserve the Square payment ID even when verification fails.

    my $updated = $dbh->do(
        qq{
            UPDATE `$table`
            SET status = ?,
                square_payment_id = ?,
                last_error = ?,
                synced_on = CASE
                    WHEN ? = 'synced' THEN CURRENT_TIMESTAMP
                    ELSE NULL
                END
            WHERE id = ?
              AND status = 'submitting'
        },
        undef,
        $status,
        $result->{square_payment_id},
        $error,
        $status,
        $queued->{id},
    );

    die 'Unable to persist Square submission outcome'
        unless defined $updated && $updated == 1;

    return {
        id                => $queued->{id},
        accountlines_id   => $queued->{accountlines_id},
        status            => $status,
        square_payment_id => $result->{square_payment_id},
        error             => $error,
    };
}

=head2 process_pending_payments

Process pending cash payments under the shared synchronization lock.

Interrupted or uncertain submissions are not automatically retried.

=cut

sub _emergency_stop_active {
    my ($self) = @_;

    return $self->{plugin}->retrieve_data('EmergencyCashStop')
        ? 1 : 0;
}

sub process_pending_payments {
    my ( $self, %args ) = @_;

    my $dbh = $self->{dbh};
    my $plugin = $self->{plugin};

    die 'Payment processing requires autocommit'
        unless $dbh->{AutoCommit};

    my $limit = $args{limit} // 10;

    die 'Invalid payment processing limit'
        unless $limit =~ /^\d+$/
            && $limit >= 1
            && $limit <= 100;

    my $lock = $plugin->_with_cash_sync_lock(
        dbh     => $dbh,
        timeout => 0,
        callback => sub {

            return {
                emergency_stopped => 1,
                processed         => 0,
            } if $self->_emergency_stop_active();

            my $config = $self->_get_verified_config();

            return {
                enabled   => 0,
                processed => 0,
            } unless $config->{enabled};

            return {
                enabled   => 1,
                paused    => 1,
                processed => 0,
            } if $config->{paused};

            $self->_assert_production_authorized(
                config           => $config,
                allow_production => $args{allow_production},
            );

            my $table =
                $plugin->get_qualified_table_name('cash_payments');

            my $pending = $dbh->selectall_arrayref(
                qq{
                    SELECT *
                    FROM `$table`
                    WHERE status = 'pending'
                      AND attempts = 0
                    ORDER BY id
                    LIMIT $limit
                },
                { Slice => {} },
            );

            my @results;
            my $emergency_stopped = 0;

            for my $queued (@{$pending}) {

                if ($self->_emergency_stop_active()) {
                    $emergency_stopped = 1;
                    last;
                }

                my $result = $self->_process_pending_payment(
                    queued           => $queued,
                    config           => $config,
                    allow_production => $args{allow_production},
                );

                if ($result->{emergency_stopped}) {
                    $emergency_stopped = 1;
                    last;
                }

                push @results, $result;
            }

            return {
                enabled           => 1,
                emergency_stopped => $emergency_stopped,
                processed         => scalar @results,
                payments          => \@results,
            };
        },
    );

    return {
        acquired  => 0,
        processed => 0,
        reason    => 'Cash synchronization is already running',
    } unless $lock->{acquired};

    return {
        acquired => 1,
        %{ $lock->{result} },
    };
}



=head2 reconciliation_summary

Return counts and amounts grouped by synchronization status.
Does not modify Koha or contact Square.

=cut

sub reconciliation_summary {
    my ($self) = @_;

    my $table =
        $self->{plugin}->get_qualified_table_name('cash_payments');

    return $self->{dbh}->selectall_arrayref(
        qq{
            SELECT
                status,
                environment,
                currency,
                COUNT(*) AS payment_count,
                COALESCE(SUM(amount_cents), 0) AS total_cents
            FROM `$table`
            GROUP BY status, environment, currency
            ORDER BY environment, currency, status
        },
        { Slice => {} },
    );
}

=head2 reconciliation_history

Return recent cash synchronization records and identify discrepancies
with the original Koha accountlines.

=cut

sub reconciliation_history {
    my ( $self, %args ) = @_;

    my $limit = $args{limit} // 100;

    die 'Invalid reconciliation history limit'
        unless $limit =~ /^\d+$/
            && $limit >= 1
            && $limit <= 1000;

    my $table =
        $self->{plugin}->get_qualified_table_name('cash_payments');

    my @conditions;
    my @bind_values;

    if (defined $args{status} && length $args{status}) {
        die 'Invalid reconciliation status'
            unless $args{status} =~
                /^(pending|submitting|synced|needs_review|cancelled)$/;

        push @conditions, 's.status = ?';
        push @bind_values, $args{status};
    }

    if (defined $args{environment} && length $args{environment}) {
        die 'Invalid reconciliation environment'
            unless $args{environment} =~ /^(sandbox|production)$/;

        push @conditions, 's.environment = ?';
        push @bind_values, $args{environment};
    }

    my $where = @conditions
        ? 'WHERE ' . join(' AND ', @conditions)
        : '';

    my $rows = $self->{dbh}->selectall_arrayref(
        qq{
            SELECT
                s.id,
                s.accountlines_id,
                s.register_id,
                r.name AS register_name,
                s.location_id,
                s.environment,
                s.amount_cents,
                s.currency,
                s.status,
                s.attempts,
                s.square_payment_id,
                s.last_error,
                s.created_on,
                s.updated_on,
                s.synced_on,
                a.accountlines_id AS original_accountline_id,
                a.amount AS original_amount,
                a.status AS original_status,
                a.payment_type AS original_payment_type,
                a.credit_type_code AS original_credit_type,
                a.register_id AS original_register_id,
                a.interface AS original_interface
            FROM `$table` s
            LEFT JOIN accountlines a
                ON a.accountlines_id = s.accountlines_id
            LEFT JOIN cash_registers r
                ON r.id = s.register_id
            $where
            ORDER BY s.id DESC
            LIMIT $limit
        },
        { Slice => {} },
        @bind_values,
    );

    for my $row (@{$rows}) {
        my @issues;

        unless (defined $row->{original_accountline_id}) {
            push @issues, 'Original Koha payment is missing';
        }
        else {
            if (($row->{original_status} // '') eq 'VOID') {
                push @issues, 'Original Koha payment has been voided';
            }

            if (($row->{original_payment_type} // '') ne 'CASH') {
                push @issues, 'Original payment type has changed';
            }

            if (($row->{original_credit_type} // '')
                    !~ /^(PAYMENT|PURCHASE)$/) {
                push @issues, 'Original credit type is unsupported';
            }

            if (($row->{original_interface} // '') ne 'intranet') {
                push @issues, 'Original payment interface has changed';
            }

            if (($row->{original_register_id} // '')
                    ne $row->{register_id}) {
                push @issues, 'Original cash register has changed';
            }

            my $original_cents = eval {
                $self->amount_to_cents(
                    $row->{original_amount},
                    $row->{currency},
                );
            };

            if ($@ || !defined $original_cents) {
                push @issues, 'Original payment amount is invalid';
            }
            elsif ($original_cents != $row->{amount_cents}) {
                push @issues, 'Original payment amount has changed';
            }
        }

        if ($row->{status} eq 'pending') {
            if (($row->{attempts} // 0) > 0) {
                push @issues,
                    'Pending payment has previous submission attempts';
            }

            if (defined $row->{square_payment_id}) {
                push @issues,
                    'Pending payment already has a Square payment ID';
            }
        }

        if ($row->{status} eq 'submitting') {
            push @issues,
                'Submission is in progress or was interrupted';
        }

        if ($row->{status} eq 'needs_review') {
            push @issues, 'Payment requires manual review';
        }

        if ($row->{status} eq 'synced'
                && !$row->{square_payment_id}) {
            push @issues, 'Square payment ID is missing';
        }

        $row->{reconciliation_issues} = \@issues;
        $row->{requires_attention} = @issues ? 1 : 0;

        $row->{amount_display} =
            sprintf('%.2f', $row->{amount_cents} / 100);
    }

    return $rows;
}


1;

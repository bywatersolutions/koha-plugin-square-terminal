package Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;

use Modern::Perl;

use Koha::Database;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;
use Digest::SHA qw(sha256_hex);

use base qw(Koha::Plugins::Base);

use C4::Auth;
use Koha::Token;
use C4::Context;
use Koha::Cash::Registers;
use Koha::Notice::Messages;
use YAML qw(Load Dump);

use HTTP::Request::Common;
use LWP::UserAgent;
use Mojo::JSON qw(decode_json);
use Encode;

## Here we set our plugin version
our $VERSION         = "1.2.0";
our $MINIMUM_VERSION = "25.11";

## Here is our metadata, some keys are required, some are optional
our $metadata = {
    name            => 'Square Terminal Plugin',
    author          => 'Laura Escamilla',
    date_authored   => '2026-03-02',
    date_updated    => "2026-12-23",
    minimum_version => $MINIMUM_VERSION,
    maximum_version => undef,
    version         => $VERSION,
    description =>
      'Send card-present payments to Square Terminal hardware and post payments to Koha.',
};

sub new {
    my ( $class, $args ) = @_;

    ## We need to add our metadata here so our base class can access it
    $args->{'metadata'} = $metadata;
    $args->{'metadata'}->{'class'} = $class;

    ## Here, we call the 'new' method for our base class
    ## This runs some additional magic and checking
    ## and returns our actual $self
    my $self = $class->SUPER::new($args);

    return $self;
}

sub configure {
    my ( $self, $args ) = @_;
    $args ||= {};
    my $cgi = $self->{'cgi'};

    my $op = scalar $cgi->param('op') // '';

    if (
        $op eq 'cud-emergency-cash-stop'
        || $op eq 'cud-emergency-cash-resume'
    ) {
        die 'Emergency cash controls require POST'
            unless ($cgi->request_method // '') eq 'POST';

        die 'Invalid CSRF token'
            unless Koha::Token->new->check_csrf({
                session_id => scalar $cgi->cookie('CGISESSID'),
                token      => scalar $cgi->param('csrf_token'),
            });

        my $stopped =
            $op eq 'cud-emergency-cash-stop' ? 1 : 0;

        $self->store_data({
            EmergencyCashStop => $stopped,
        });

        my $class = ref($self);

        print $cgi->redirect(
            -uri => '/cgi-bin/koha/plugins/run.pl'
                . '?class=' . $class
                . '&method=configure',
            -status => '303 See Other',
        );

        return;
    }

    unless ( $cgi->param('save') && !$cgi->param('discover') && !$args->{validation_failed} ) {
        my $template = $self->get_template( { file => 'configure.tt' } );

        my $discovery;
        my $location_discovery;

        if ( $cgi->param('discover') ) {
            $discovery = $self->_discover_square_devices(
                token => scalar($cgi->param('SquareAccessToken'))
                    || $self->retrieve_data('SquareAccessToken'),
                environment => scalar($cgi->param('SquareEnvironment'))
                    || $self->retrieve_data('SquareEnvironment')
                    || 'sandbox',
                version => scalar($cgi->param('SquareVersion'))
                    || $self->retrieve_data('SquareVersion')
                    || '2025-01-23',
            );
        }

        if ( $cgi->param('discover') ) {
            $location_discovery = $self->_discover_square_locations(
                token => scalar($cgi->param('SquareAccessToken'))
                    || $self->retrieve_data('SquareAccessToken'),
                environment => scalar($cgi->param('SquareEnvironment'))
                    || $self->retrieve_data('SquareEnvironment')
                    || 'sandbox',
                version => scalar($cgi->param('SquareVersion'))
                    || $self->retrieve_data('SquareVersion')
                    || '2025-01-23',
            );
        }

        my $mapping_yaml = $self->retrieve_data('RegisterMapping') // '';

        my $mapping = {};
        if ( $mapping_yaml =~ /\S/ ) {
            my $parsed = eval { Load($mapping_yaml) };

            $mapping = $parsed
                if ref($parsed) eq 'HASH';
        }

        if ( $cgi->param('discover') ) {
            my @register_ids = $cgi->multi_param('square_register_id');
            my @device_ids   = $cgi->multi_param('square_device_id');

            if ( @register_ids == @device_ids ) {
                my %submitted_mapping;

                for my $index ( 0 .. $#register_ids ) {
                    my $register_id = $register_ids[$index] // '';
                    my $device_id   = $device_ids[$index] // '';

                    next unless $register_id =~ /^\d+$/;
                    next unless length $device_id;

                    $submitted_mapping{$register_id} = $device_id;
                }

                $mapping = \%submitted_mapping;
            }
        }

        my $cash_mapping = {};
        my $cash_mapping_yaml =
            $self->retrieve_data('CashLocationMapping') // '';

        if ( $cash_mapping_yaml =~ /\S/ ) {
            my $parsed = eval { Load($cash_mapping_yaml) };
            $cash_mapping = $parsed if ref($parsed) eq 'HASH';
        }

        if ( $cgi->param('discover') || $args->{validation_failed} ) {
            my %submitted_cash_mapping;

            for my $register ( Koha::Cash::Registers->search->as_list ) {
                my $location_id =
                    scalar $cgi->param('cash_location_' . $register->id) // '';

                $submitted_cash_mapping{ $register->id } = $location_id
                    if length $location_id;
            }

            $cash_mapping = \%submitted_cash_mapping;
        }

        my $cash_boundaries = eval {
            Load($self->retrieve_data('CashRegisterBoundaries') // '')
        };

        $cash_boundaries = {}
            unless ref($cash_boundaries) eq 'HASH';

        my @registers = map {
            {
                id        => $_->id,
                name      => $_->name,
                branch    => $_->branch,
                device_id => $mapping->{ $_->id } // '',
                cash_location_id => $cash_mapping->{ $_->id } // '',
                cash_start_after_id => $cash_boundaries->{ $_->id },
            }
        } Koha::Cash::Registers->search(
            {},
            { order_by => [ 'branch', 'name' ] }
        )->as_list;

        my $discovering = $cgi->param('discover') ? 1 : 0;
        my $validation_failed = $args && $args->{validation_failed} ? 1 : 0;
        my $use_submitted = $discovering || $validation_failed;

        my @assignment_rows;

        if ($use_submitted) {
            my @register_ids = $cgi->multi_param('square_register_id');
            my @device_ids   = $cgi->multi_param('square_device_id');

            for my $index ( 0 .. $#register_ids ) {
                push @assignment_rows, {
                    register_id => $register_ids[$index] // '',
                    device_id   => $device_ids[$index] // '',
                };
            }
        }
        else {
            @assignment_rows = map {
                {
                    register_id => $_->{id},
                    device_id   => $_->{device_id},
                }
            } grep { $_->{device_id} } @registers;
        }

        my %form_values;
        for my $field (
            qw(SquareEnvironment Currency SquareVersion RegisterMapping WebhookUrl)
        ) {
            $form_values{$field} = $use_submitted
                ? scalar($cgi->param($field))
                : $self->retrieve_data($field);
        }

        my $enable_cash_sync = $use_submitted
            ? ( $cgi->param('EnableCashSync') ? 1 : 0 )
            : ( $self->retrieve_data('EnableCashSync') ? 1 : 0 );

        my $pause_cash_sync = $use_submitted
            ? ( $cgi->param('PauseCashSync') ? 1 : 0 )
            : ( $self->retrieve_data('PauseCashSync') ? 1 : 0 );

        my $allow_production_cash_sync = $use_submitted
            ? (($cgi->param('AllowProductionCashSync') // '') eq '1' ? 1 : 0)
            : (($self->retrieve_data('AllowProductionCashSync') // '') eq '1' ? 1 : 0);

        my $cash_summary = [];
        my $cash_history = [];
        my $cash_history_error;

        my $history_loaded = eval {
            my $cash =
                Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments->new(
                    plugin => $self,
                );

            $cash_summary = $cash->reconciliation_summary();

            for my $group (@{$cash_summary}) {
                $group->{total_display} =
                    sprintf('%.2f', $group->{total_cents} / 100);
            }

            $cash_history = $cash->reconciliation_history(
                limit => 100,
            );

            1;
        };

        unless ($history_loaded) {
            $cash_summary = [];
            $cash_history = [];
            $cash_history_error =
                'Unable to load cash synchronization history. '
                . 'Please contact support.';
        }

        $template->param(
            CashReconciliationSummary => $cash_summary,
            CashReconciliationHistory => $cash_history,
            CashReconciliationError   => $cash_history_error,
            EnableCashSync      => $enable_cash_sync,
            PauseCashSync       => $pause_cash_sync,
            AllowProductionCashSync => $allow_production_cash_sync,
            EmergencyCashStop   =>
                $self->retrieve_data('EmergencyCashStop') ? 1 : 0,
            LocationDiscoveryAttempted => $discovering,
            LocationDiscoveryError =>
                $location_discovery && !$location_discovery->{ok}
                    ? $location_discovery->{error} : undef,
            SquareLocations =>
                $location_discovery && $location_discovery->{ok}
                    ? $location_discovery->{locations} : [],
            KohaRegisters       => \@registers,
            AssignmentRows      => \@assignment_rows,
            ValidationErrors    => $validation_failed
                ? $args->{validation_errors} : [],
            DiscoveryAttempted  => $discovering,
            DiscoveryError      => $discovery && !$discovery->{ok}
                ? $discovery->{error} : undef,
            SquareDevices       => $discovery && $discovery->{ok}
                ? $discovery->{devices} : [],
            SquareEnvironment   => $form_values{SquareEnvironment} || 'sandbox',
            Currency            => $form_values{Currency} || 'USD',
            SquareVersion       => $form_values{SquareVersion} || '2025-01-23',
            RegisterMapping     => $form_values{RegisterMapping},
            WebhookUrl          => $form_values{WebhookUrl},
            WebhookSignatureKey => undef,
        );

        $self->output_html( $template->output() );
    }
    else {
        my $access_token =
            scalar $cgi->param('SquareAccessToken') // '';
        
        my $signature_key =
            scalar $cgi->param('WebhookSignatureKey') // '';

         # Keep existing secrets when the corresponding fields are left blank.
        $access_token ||= $self->retrieve_data('SquareAccessToken') // '';
        $signature_key ||= $self->retrieve_data('WebhookSignatureKey') // '';

        my $environment =
            scalar $cgi->param('SquareEnvironment') // 'sandbox';

        # Only permit known environment values.
        $environment = 'sandbox'
            unless $environment eq 'sandbox'
                || $environment eq 'production';

        my @register_ids = $cgi->multi_param('square_register_id');
        my @device_ids   = $cgi->multi_param('square_device_id');

        my %mapping;
        my @errors;

        if ( @register_ids != @device_ids ) {
            push @errors, 'Register and device selections do not match';
        }
        else {
            for my $index ( 0 .. $#register_ids ) {
                my $register_id = $register_ids[$index] // '';
                my $device_id   = $device_ids[$index] // '';

                next if $register_id eq '' && $device_id eq '';

                if ( $register_id eq '' || $device_id eq '' ) {
                    push @errors, 'Each assignment needs a register and a device';
                    next;
                }

                if ( $register_id !~ /^\d+$/ ) {
                    push @errors, 'Invalid Koha register ID';
                    next;
                }

                unless ( Koha::Cash::Registers->find($register_id) ) {
                    push @errors, "Koha register $register_id does not exist";
                    next;
                }

                if ( exists $mapping{$register_id} ) {
                    push @errors, "Koha register $register_id is assigned more than once";
                    next;
                }

                $mapping{$register_id} = $device_id;
            }
        }

        my $enable_cash_sync =
            $cgi->param('EnableCashSync') ? 1 : 0;

        my %cash_mapping;

        for my $register ( Koha::Cash::Registers->search->as_list ) {
            my $location_id =
                scalar $cgi->param('cash_location_' . $register->id) // '';

            $location_id =~ s/^\s+|\s+$//g;

            next unless length $location_id;

            if ( $location_id !~ /^[A-Za-z0-9_-]{1,255}$/ ) {
                push @errors,
                    "Invalid Square location ID for register " . $register->id;
                next;
            }

            if ( $register->archived ) {
                push @errors,
                    "Cannot assign an archived cash register: " . $register->id;
                next;
            }

            $cash_mapping{ $register->id } = $location_id;
        }

        if ($enable_cash_sync) {
            push @errors, 'Cash synchronization requires a Square access token'
                unless $access_token;

            push @errors, 'Assign at least one Square location for cash synchronization'
                unless keys %cash_mapping;
        }

        if ($enable_cash_sync && !@errors) {
            my $location_errors = $self->_validate_cash_locations(
                mapping     => \%cash_mapping,
                token       => $access_token,
                environment => $environment,
                currency    => scalar $cgi->param('Currency') || 'USD',
                version     => scalar $cgi->param('SquareVersion')
                    || '2025-01-23',
            );

            push @errors, @{$location_errors};
        }

        if (@errors) {
            return $self->configure({
                validation_failed => 1,
                validation_errors => \@errors,
            });
        }

        my $mapping_yaml = Dump(\%mapping);

        my $data = {
                SquareAccessToken   => $access_token,
                SquareEnvironment   => $environment,
                Currency            => scalar $cgi->param('Currency') || 'USD',
                SquareVersion       => scalar $cgi->param('SquareVersion') || '2025-01-23',
                RegisterMapping     => $mapping_yaml,
                WebhookSignatureKey => $signature_key,
                WebhookUrl          => scalar $cgi->param('WebhookUrl'),
        };

        my $schema = Koha::Database->new->schema;
        my $save_result;
        my $cash_change_errors = [];

        my $saved = eval {
            $save_result = $self->_with_cash_sync_lock(
                dbh     => $schema->storage->dbh,
                timeout => 5,
                callback => sub {
                    $schema->txn_do(sub {
                        my $cash_fingerprint =
                            $self->_cash_config_fingerprint(
                                token       => $access_token,
                                environment => $environment,
                                currency    => $data->{Currency},
                                version     => $data->{SquareVersion},
                            );

                        $cash_change_errors =
                            $self->_cash_config_change_errors(
                                dbh         => $schema->storage->dbh,
                                enabled     => $enable_cash_sync,
                                mapping     => \%cash_mapping,
                                fingerprint => $cash_fingerprint,
                            );

                        die 'Outstanding cash payments prevent configuration change'
                            if @{$cash_change_errors};

                        my $cash_boundaries = {};

                        if ($enable_cash_sync) {
                            my $dbh = Koha::Database->new->schema->storage->dbh;

                            my ($current_max_id) = $dbh->selectrow_array(
                                'SELECT COALESCE(MAX(accountlines_id), 0) FROM accountlines'
                            );

                            $cash_boundaries = $self->_cash_register_boundaries(
                                enabled        => $enable_cash_sync,
                                mapping        => \%cash_mapping,
                                fingerprint    => $cash_fingerprint,
                                current_max_id => $current_max_id,
                            );
                        }

                        $data->{CashRegisterBoundaries} = Dump($cash_boundaries);
                        $data->{CashConfigFingerprint} = $cash_fingerprint;

                        $data->{EnableCashSync} = $enable_cash_sync;
                        $data->{PauseCashSync} =
                            $cgi->param('PauseCashSync') ? 1 : 0;
                        $data->{AllowProductionCashSync} =
                            $enable_cash_sync
                            && $environment eq 'production'
                            && ($cgi->param('AllowProductionCashSync') // '') eq '1'
                            ? 1 : 0;

                        $data->{CashLocationMapping} = Dump(\%cash_mapping);

                        $self->store_data($data);

                        return 1;
                    });

                    return 1;
                },
            );

            1;
        };

        unless ($saved) {
            return $self->configure({
                validation_failed => 1,
                validation_errors => @{$cash_change_errors}
                    ? $cash_change_errors
                    : [
                        'Unable to save Square configuration. '
                        . 'Please try again or contact support.'
                    ],
            });
        }

        unless ($save_result->{acquired}) {
            return $self->configure({
                validation_failed => 1,
                validation_errors => [
                    'Cash synchronization is currently running. '
                    . 'Please try saving again shortly.'
                ],
            });
        }
        $self->go_home();
    }
}

sub _discover_square_devices {
    my ( $self, %args ) = @_;

    my $token = $args{token}
        // $self->retrieve_data('SquareAccessToken');

    my $environment = $args{environment}
        // $self->retrieve_data('SquareEnvironment')
        // 'sandbox';

    my $version = $args{version}
        // $self->retrieve_data('SquareVersion')
        // '2025-01-23';

    return {
        ok    => 0,
        error => 'A Square access token is required to discover devices',
    } unless $token;

    return {
        ok    => 0,
        error => 'Invalid Square environment',
    } unless $environment eq 'sandbox'
          || $environment eq 'production';

    my $base = $environment eq 'production'
        ? 'https://connect.squareup.com'
        : 'https://connect.squareupsandbox.com';

    my $request = HTTP::Request->new(
        'GET',
        "$base/v2/devices"
    );

    $request->header( 'Authorization'  => "Bearer $token" );
    $request->header( 'Accept'         => 'application/json' );
    $request->header( 'Square-Version' => $version );

    my $ua = LWP::UserAgent->new( timeout => 30 );
    my $response = $ua->request($request);

    unless ( $response->is_success ) {
        return {
            ok    => 0,
            error => 'Square device discovery failed (HTTP '
                . $response->code . ')',
        };
    }

    my $data;
    eval {
        $data = decode_json( $response->decoded_content );
        1;
    } or return {
        ok    => 0,
        error => 'Square returned an invalid JSON response',
    };

    return {
        ok    => 0,
        error => 'Square returned an unexpected device response',
    } unless ref($data) eq 'HASH'
          && ( !exists $data->{devices} || ref($data->{devices}) eq 'ARRAY' );

    my $devices = $data->{devices} || [];


    return {
        ok      => 1,
        devices => $devices,
    };
}


=head2 _cash_sync_lock_name

Return a database-specific advisory lock name for cash synchronization.

=cut

sub _cash_sync_lock_name {
    my ( $self, $dbh ) = @_;

    my ($database) = $dbh->selectrow_array(
        'SELECT DATABASE()'
    );

    die 'Unable to determine Koha database'
        unless defined $database && length $database;

    return 'square_cash_' . substr(
        sha256_hex($database),
        0,
        48
    );
}

=head2 _with_cash_sync_lock

Execute a callback while holding the cash synchronization lock.

The lock is released even if the callback throws an exception.

=cut

sub _with_cash_sync_lock {
    my ( $self, %args ) = @_;

    my $dbh = $args{dbh}
        || Koha::Database->new->schema->storage->dbh;

    my $callback = $args{callback};
    my $timeout = $args{timeout} // 0;

    die 'Cash synchronization callback is required'
        unless ref($callback) eq 'CODE';

    die 'Invalid cash synchronization lock timeout'
        unless $timeout =~ /^\d+$/ && $timeout <= 60;

    my $lock_name = $self->_cash_sync_lock_name($dbh);

    my ($acquired) = $dbh->selectrow_array(
        'SELECT GET_LOCK(?, ?)',
        undef,
        $lock_name,
        $timeout
    );

    return {
        acquired => 0,
    } unless defined $acquired && $acquired == 1;

    my $result;

    my $success = eval {
        $result = $callback->($dbh);
        1;
    };

    my $error = $@;

    my ($released) = $dbh->selectrow_array(
        'SELECT RELEASE_LOCK(?)',
        undef,
        $lock_name
    );

    die $error unless $success;

    die 'Unable to release cash synchronization lock'
        unless defined $released && $released == 1;

    return {
        acquired => 1,
        result   => $result,
    };
}


=head2 _cash_config_change_errors

Prevent configuration changes from abandoning outstanding
cash payments associated with an existing register configuration.

Must be called while holding the cash synchronization lock.

=cut

sub _cash_config_change_errors {
    my ( $self, %args ) = @_;

    my $dbh = $args{dbh}
        || Koha::Database->new->schema->storage->dbh;

    my $old_enabled =
        $self->retrieve_data('EnableCashSync');

    return [] unless $old_enabled;

    my $old_mapping = eval {
        Load($self->retrieve_data('CashLocationMapping') // '')
    };

    return ['Invalid existing cash location mapping']
        unless ref($old_mapping) eq 'HASH';

    my $old_boundaries = eval {
        Load($self->retrieve_data('CashRegisterBoundaries') // '')
    };

    return ['Invalid existing cash activation boundaries']
        unless ref($old_boundaries) eq 'HASH';

    my $old_fingerprint =
        $self->retrieve_data('CashConfigFingerprint') // '';

    my $new_mapping = $args{mapping};

    return ['Invalid proposed cash location mapping']
        unless ref($new_mapping) eq 'HASH';

    my $table =
        $self->get_qualified_table_name('cash_payments');

    my @errors;

    for my $register_id (sort keys %{$old_mapping}) {

        my $affected =
            !$args{enabled}
            || $old_fingerprint ne ($args{fingerprint} // '')
            || !exists $new_mapping->{$register_id}
            || $new_mapping->{$register_id}
                ne $old_mapping->{$register_id};

        next unless $affected;

        my $boundary = $old_boundaries->{$register_id};

        unless (
            defined $boundary
            && $boundary =~ /^\d+$/
        ) {
            push @errors,
                "Invalid existing activation boundary for register "
                . $register_id;

            next;
        }

        my ($queued_count) = $dbh->selectrow_array(
            qq{
                SELECT COUNT(*)
                FROM `$table`
                WHERE register_id = ?
                  AND status NOT IN ('synced', 'cancelled')
            },
            undef,
            $register_id,
        );

        my ($unqueued_count) = $dbh->selectrow_array(
            qq{
                SELECT COUNT(*)
                FROM accountlines a
                LEFT JOIN `$table` s
                    ON s.accountlines_id = a.accountlines_id
                WHERE a.register_id = ?
                  AND a.accountlines_id > ?
                  AND a.payment_type = 'CASH'
                  AND a.credit_type_code IN ('PAYMENT', 'PURCHASE')
                  AND a.interface = 'intranet'
                  AND a.amount < 0
                  AND (a.status IS NULL OR a.status <> 'VOID')
                  AND s.accountlines_id IS NULL
            },
            undef,
            $register_id,
            $boundary,
        );

        my $outstanding =
            $queued_count + $unqueued_count;

        if ($outstanding) {
            push @errors,
                "Cannot change cash synchronization for register "
                . "$register_id: $outstanding outstanding payment(s) "
                . "must be reconciled first "
                . "($queued_count queued, $unqueued_count unqueued).";
        }
    }

    return \@errors;
}

sub _cash_config_fingerprint {
    my ( $self, %args ) = @_;

    return sha256_hex(
        join "\0",
        map { defined $_ ? $_ : '' }
            @args{qw(token environment currency version)}
    );
}

sub _cash_register_boundaries {
    my ( $self, %args ) = @_;

    return {} unless $args{enabled};

    my $mapping = $args{mapping};

    my $old_mapping = eval {
        Load($self->retrieve_data('CashLocationMapping') // '')
    };

    $old_mapping = {}
        unless ref($old_mapping) eq 'HASH';

    my $old_boundaries = eval {
        Load($self->retrieve_data('CashRegisterBoundaries') // '')
    };

    $old_boundaries = {}
        unless ref($old_boundaries) eq 'HASH';

    my $old_fingerprint =
        $self->retrieve_data('CashConfigFingerprint') // '';

    my $preserve =
        $self->retrieve_data('EnableCashSync')
        && $old_fingerprint eq $args{fingerprint};

    my %boundaries;

    for my $register_id (keys %{$mapping}) {

        if (
            $preserve
            && exists $old_mapping->{$register_id}
            && $old_mapping->{$register_id} eq $mapping->{$register_id}
            && defined $old_boundaries->{$register_id}
            && $old_boundaries->{$register_id} =~ /^\d+$/
        ) {
            $boundaries{$register_id} =
                $old_boundaries->{$register_id};
        }
        else {
            $boundaries{$register_id} =
                $args{current_max_id};
        }
    }

    return \%boundaries;
}

sub _validate_cash_locations {
    my ( $self, %args ) = @_;

    my @errors;

    my $mapping = $args{mapping};
    my $currency = $args{currency} || 'USD';

    return ['Invalid cash location mapping']
        unless ref($mapping) eq 'HASH';

    return ['Cash synchronization currently supports USD only']
        unless $currency eq 'USD';

    my $result = $self->_discover_square_locations(
        token       => $args{token},
        environment => $args{environment},
        version     => $args{version},
    );

    unless ($result->{ok}) {
        return [
            'Unable to validate Square cash locations: '
                . ($result->{error} // 'Unknown error')
        ];
    }

    my %locations = map {
        $_->{id} => $_
    } @{ $result->{locations} };

    for my $register_id (sort keys %{$mapping}) {

        my $location_id = $mapping->{$register_id};
        my $location = $locations{$location_id};

        unless ($location) {
            push @errors,
                "Square location $location_id for register "
                . "$register_id is unavailable or inactive";

            next;
        }

        unless (($location->{currency} // '') eq $currency) {
            push @errors,
                "Square location $location_id for register "
                . "$register_id does not support $currency";
        }
    }

    return \@errors;
}

sub _discover_square_locations {
    my ( $self, %args ) = @_;

    my $token = $args{token}
        // $self->retrieve_data('SquareAccessToken');

    my $environment = $args{environment}
        // $self->retrieve_data('SquareEnvironment')
        // 'sandbox';

    my $version = $args{version}
        // $self->retrieve_data('SquareVersion')
        // '2025-01-23';

    return {
        ok    => 0,
        error => 'A Square access token is required to discover locations',
    } unless $token;

    return {
        ok    => 0,
        error => 'Invalid Square environment',
    } unless $environment eq 'sandbox'
          || $environment eq 'production';

    my $base = $environment eq 'production'
        ? 'https://connect.squareup.com'
        : 'https://connect.squareupsandbox.com';

    my $request = HTTP::Request->new(
        'GET',
        "$base/v2/locations"
    );

    $request->header( 'Authorization'  => "Bearer $token" );
    $request->header( 'Accept'         => 'application/json' );
    $request->header( 'Square-Version' => $version );

    my $ua = LWP::UserAgent->new( timeout => 30 );
    my $response = $ua->request($request);

    unless ( $response->is_success ) {
        return {
            ok    => 0,
            error => 'Square location discovery failed (HTTP '
                . $response->code . ')',
        };
    }

    my $data;

    eval {
        $data = decode_json( $response->decoded_content );
        1;
    } or return {
        ok    => 0,
        error => 'Square returned an invalid JSON response',
    };

    return {
        ok    => 0,
        error => 'Square returned an unexpected location response',
    } unless ref($data) eq 'HASH'
          && ( !exists $data->{locations}
               || ref($data->{locations}) eq 'ARRAY' );

    my @locations = grep {
        ref($_) eq 'HASH'
            && $_->{id}
            && ( $_->{status} // '' ) eq 'ACTIVE'
    } @{ $data->{locations} || [] };

    return {
        ok        => 1,
        locations => \@locations,
    };
}

sub intranet_js {
    my ($self) = @_;

    my $js = Encode::decode_utf8( $self->mbf_read('intranet.js') );
    return qq{<script>$js</script>};
}

sub _create_cash_sync_table {
    my ($self) = @_;

    my $table = $self->get_qualified_table_name('cash_payments');
    my $dbh = Koha::Database->new->schema->storage->dbh;

    $dbh->do(qq{
        CREATE TABLE IF NOT EXISTS `$table` (
            id INT UNSIGNED NOT NULL AUTO_INCREMENT,
            accountlines_id INT NOT NULL,
            register_id INT NOT NULL,
            location_id VARCHAR(255) NOT NULL,
            environment VARCHAR(20) NOT NULL,
            config_fingerprint CHAR(64) DEFAULT NULL,
            amount_cents BIGINT NOT NULL,
            currency CHAR(3) NOT NULL,
            idempotency_key VARCHAR(45) NOT NULL,
            square_payment_id VARCHAR(255) DEFAULT NULL,
            request_payload LONGTEXT NOT NULL,
            status VARCHAR(30) NOT NULL DEFAULT 'pending',
            attempts INT UNSIGNED NOT NULL DEFAULT 0,
            last_error TEXT DEFAULT NULL,
            next_attempt_at DATETIME DEFAULT NULL,
            created_on DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
            updated_on DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                ON UPDATE CURRENT_TIMESTAMP,
            synced_on DATETIME DEFAULT NULL,
            PRIMARY KEY (id),
            UNIQUE KEY accountline_unique (accountlines_id),
            UNIQUE KEY idempotency_unique (idempotency_key),
            KEY status_retry_idx (status, next_attempt_at)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
    });

    my $columns = $dbh->selectall_arrayref(
        "SHOW COLUMNS FROM `$table`",
        { Slice => {} }
    );

    unless (grep { $_->{Field} eq 'config_fingerprint' } @{$columns}) {
        $dbh->do(qq{
            ALTER TABLE `$table`
            ADD COLUMN config_fingerprint CHAR(64) DEFAULT NULL
            AFTER environment
        });
    }

    return 1;
}

sub install {
    my ( $self, $args ) = @_;

    $self->_create_cash_sync_table();

    return 1;
}

sub upgrade {
    my ( $self, $args ) = @_;

    $self->_create_cash_sync_table();

    return 1;
}

sub uninstall {
    my ( $self, $args ) = @_;

    # Preserve payment synchronization records for reconciliation
    # and duplicate prevention if the plugin is reinstalled.

    return 1;
}

sub api_routes {
    my ( $self, $args ) = @_;

    my $spec_str = $self->mbf_read('openapi.json');
    my $spec     = decode_json($spec_str);

    return $spec;
}

sub api_namespace {
    my ($self) = @_;

    return 'square_terminal';
}

1;

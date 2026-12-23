#!/usr/bin/env perl

BEGIN {
    die "Cash synchronization requires command-line execution\n"
        if exists $ENV{REQUEST_METHOD}
        || exists $ENV{GATEWAY_INTERFACE};
}

use Modern::Perl;

use Cwd qw(abs_path);
use File::Basename qw(dirname);

use lib dirname(abs_path(__FILE__)) . '/../../../../..';

use Getopt::Long qw(GetOptions);
use Pod::Usage qw(pod2usage);
use JSON::PP;

use C4::Context;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal;
use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;

my $dry_run;
my $queue_only;
my $sync;
my $allow_production;
my $help;
my $limit = 10;

Getopt::Long::Configure(
    'no_auto_abbrev',
    'no_ignore_case',
);

GetOptions(
    'dry-run'    => \$dry_run,
    'queue-only' => \$queue_only,
    'sync'       => \$sync,
    'allow-production' => \$allow_production,
    'limit=i'    => \$limit,
    'help'       => \$help,
) or pod2usage(2);

pod2usage(0) if $help;

pod2usage(
    -message => 'Select only one operating mode.',
    -exitval => 2,
) if grep($_, $dry_run, $queue_only, $sync) > 1;

pod2usage(
    -message => 'Limit must be between 1 and 100.',
    -exitval => 2,
) unless $limit >= 1 && $limit <= 100;

pod2usage(
    -message => 'Unexpected command-line arguments.',
    -exitval => 2,
) if @ARGV;

$dry_run = 1 unless $queue_only || $sync;

my $json = JSON::PP->new->canonical->pretty;
my $exit_code = 0;

my $success = eval {

    die 'Koha plugins are disabled'
        unless C4::Context->config('enable_plugins');

    my $plugin =
        Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});

    die 'Square Terminal plugin is disabled'
        unless $plugin->is_enabled;

    my $cash =
        Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments->new(
            plugin => $plugin,
        );

    my $result;

    if ($dry_run) {

        $result = {
            mode    => 'dry-run',
            preview => $cash->dry_run(
                limit => $limit,
            ),
        };

    }
    elsif ($queue_only) {

        $result = {
            mode  => 'queue-only',
            queue => $cash->populate_queue(
                limit            => $limit,
                allow_production => $allow_production,
            ),
        };

    }
    elsif ($sync) {

        my $config = $cash->_get_verified_config();

        if ($config->{enabled}) {
            $cash->_assert_production_authorized(
                config           => $config,
                allow_production => $allow_production,
            );
        }

        my $queue = $cash->populate_queue(
            limit            => $limit,
            allow_production => $allow_production,
        );

        $result = {
            mode  => 'sync',
            queue => $queue,
        };

        if ($queue->{acquired} && $queue->{enabled}) {

            my $submission =
                $cash->process_pending_payments(
                    limit            => $limit,
                    allow_production => $allow_production,
                );

            $result->{submission} = $submission;

            for my $payment (
                @{ $submission->{payments} || [] }
            ) {
                if (($payment->{status} // '') eq 'needs_review') {
                    $exit_code = 3;
                }
            }
        }
    }

    print $json->encode($result);

    1;
};

unless ($success) {

    warn "Cash synchronization failed. Review the configuration "
        . "and synchronization ledger before continuing.\n";

    exit 1;
}

exit $exit_code;

__END__

=head1 NAME

cash-sync.pl - Synchronize Koha cash payments with Square

=head1 SYNOPSIS

cash-sync.pl [options]

 Options:
   --dry-run       Preview eligible payments (default)
   --queue-only    Queue payments without contacting Square
   --sync          Queue and submit eligible payments
   --allow-production
                   Explicitly authorize production queueing and submission
   --limit         Maximum batch size (default: 10)
   --help          Display this help message

=head1 DESCRIPTION

Synchronizes eligible staff-interface cash payments and POS purchases
with Square using the configured cash register location mappings.

Dry-run mode does not modify the synchronization ledger.

Queue-only mode persists eligible payments without contacting Square.

Production queueing and synchronization require both saved plugin
authorization and the explicit --allow-production option.
Dry-run mode remains read-only in either environment.

Payments with uncertain submission outcomes are not automatically
retried.

=head1 EXIT STATUS

  0 - Command completed
  1 - Worker execution failed
  2 - Invalid command-line arguments
  3 - One or more submitted payments require manual review

=cut

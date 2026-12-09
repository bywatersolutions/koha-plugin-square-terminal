#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use Storable qw(dclone);
use Mojo::JSON qw(encode_json decode_json);

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;

my $cash_payments = bless {},
    'Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments';

my $line = {
    accountlines_id   => 1144,
    register_id       => 1,
    register_archived => 0,
    credit_type_code  => 'PURCHASE',
    payment_type      => 'CASH',
    interface         => 'intranet',
    amount            => '-3.000000',
    status            => undef,
};

my $config = {
    enabled            => 1,
    config_fingerprint => ('a' x 64),
    environment        => 'sandbox',
    currency           => 'USD',
    mapping            => { 1 => 'TEST_LOCATION' },
    boundaries         => { 1 => 915 },
};

my $payload = $cash_payments->build_payment_payload(
    {
        %{$line},
        currency    => 'USD',
        location_id => 'TEST_LOCATION',
    },
    'TEST-IDEMPOTENCY-KEY',
);

my $queued = {
    accountlines_id    => 1144,
    register_id        => 1,
    location_id        => 'TEST_LOCATION',
    environment        => 'sandbox',
    currency           => 'USD',
    config_fingerprint => ('a' x 64),
    amount_cents       => 300,
    status             => 'pending',
    idempotency_key    => 'TEST-IDEMPOTENCY-KEY',
    request_payload    => encode_json($payload),
};

my $original = {
    queued      => $queued,
    config      => $config,
    accountline => $line,
};

is(
    $cash_payments->_validate_queued_payment(%{$original}),
    undef,
    'Valid queued payment accepted'
);

my @cases = (
    [
        'Synchronization disabled',
        qr/synchronization is disabled/,
        sub { $_[0]->{config}->{enabled} = 0 },
    ],
    [
        'Already synchronized',
        qr/not pending/,
        sub { $_[0]->{queued}->{status} = 'synced' },
    ],
    [
        'Existing Square payment ID',
        qr/already has a Square payment ID/,
        sub {
            $_[0]->{queued}->{square_payment_id} = 'EXISTING_PAYMENT';
        },
    ],
    [
        'Empty but non-null Square payment ID',
        qr/already has a Square payment ID/,
        sub {
            $_[0]->{queued}->{square_payment_id} = '';
        },
    ],
    [
        'Previously attempted pending payment',
        qr/already been attempted/,
        sub {
            $_[0]->{queued}->{attempts} = 1;
        },
    ],
    [
        'Existing Square payment ID on voided payment',
        qr/already has a Square payment ID/,
        sub {
            $_[0]->{queued}->{square_payment_id} = 'EXISTING_PAYMENT';
            $_[0]->{accountline}->{status} = 'VOID';
        },
    ],
    [
        'Missing fingerprint',
        qr/invalid configuration fingerprint/,
        sub { delete $_[0]->{queued}->{config_fingerprint} },
    ],
    [
        'Changed credentials',
        qr/configuration has changed/,
        sub { $_[0]->{config}->{config_fingerprint} = 'b' x 64 },
    ],
    [
        'Changed environment',
        qr/environment has changed/,
        sub { $_[0]->{config}->{environment} = 'production' },
    ],
    [
        'Changed currency',
        qr/currency has changed/,
        sub { $_[0]->{config}->{currency} = 'CAD' },
    ],
    [
        'Removed register mapping',
        qr/no longer mapped/,
        sub { $_[0]->{config}->{mapping} = {} },
    ],
    [
        'Changed Square location',
        qr/location assignment has changed/,
        sub { $_[0]->{config}->{mapping}->{1} = 'OTHER_LOCATION' },
    ],
    [
        'Missing activation boundary',
        qr/Invalid register activation boundary/,
        sub { $_[0]->{config}->{boundaries} = {} },
    ],
    [
        'Payment predates activation',
        qr/predates current register activation/,
        sub { $_[0]->{config}->{boundaries}->{1} = 1200 },
    ],
    [
        'Deleted original payment',
        qr/no longer exists/,
        sub { $_[0]->{accountline} = undef },
    ],
    [
        'Incorrect original accountline',
        qr/accountline does not match/,
        sub { $_[0]->{accountline}->{accountlines_id} = 999 },
    ],
    [
        'Voided payment',
        qr/payment has been voided/,
        sub { $_[0]->{accountline}->{status} = 'VOID' },
    ],
    [
        'Changed payment type',
        qr/no longer a cash payment/,
        sub { $_[0]->{accountline}->{payment_type} = 'CREDITCARD' },
    ],
    [
        'Unsupported credit type',
        qr/unsupported credit type/,
        sub { $_[0]->{accountline}->{credit_type_code} = 'REFUND' },
    ],
    [
        'Unsupported interface',
        qr/not recorded in the staff interface/,
        sub { $_[0]->{accountline}->{interface} = 'api' },
    ],
    [
        'Changed register',
        qr/register has changed/,
        sub { $_[0]->{accountline}->{register_id} = 2 },
    ],
    [
        'Archived register',
        qr/unavailable or archived/,
        sub { $_[0]->{accountline}->{register_archived} = 1 },
    ],
    [
        'Changed payment amount',
        qr/amount has changed/,
        sub { $_[0]->{accountline}->{amount} = '-5.000000' },
    ],
    [
        'Invalid payment amount',
        qr/amount is invalid/,
        sub { $_[0]->{accountline}->{amount} = '3.000000' },
    ],
    [
        'Corrupted JSON payload',
        qr/payload is invalid/,
        sub { $_[0]->{queued}->{request_payload} = '{invalid' },
    ],
    [
        'Modified payload amount',
        qr/payload does not match/,
        sub {
            my $p = decode_json($_[0]->{queued}->{request_payload});
            $p->{amount_money}->{amount} = 999;
            $_[0]->{queued}->{request_payload} = encode_json($p);
        },
    ],
    [
        'Modified idempotency key',
        qr/payload does not match/,
        sub {
            $_[0]->{queued}->{idempotency_key} = 'DIFFERENT_KEY';
        },
    ],
);

for my $case (@cases) {
    my ($description, $expected, $modify) = @{$case};

    my $args = dclone($original);
    $modify->($args);

    like(
        $cash_payments->_validate_queued_payment(%{$args}),
        $expected,
        "$description rejected"
    );
}

done_testing();

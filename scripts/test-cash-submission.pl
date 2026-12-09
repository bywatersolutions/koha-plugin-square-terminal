#!/usr/bin/env perl

use Modern::Perl;

use FindBin;
use lib "$FindBin::Bin/..";

use Test::More;
use Storable qw(dclone);

use Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments;

my $cash_payments = bless {},
    'Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::CashPayments';

my $payload = {
    source_id       => 'CASH',
    idempotency_key => 'TEST-IDEMPOTENCY-KEY',
    location_id     => 'TEST_LOCATION',
    reference_id    => 'koha-1144',
    amount_money    => {
        amount   => 300,
        currency => 'USD',
    },
    cash_details => {
        buyer_supplied_money => {
            amount   => 300,
            currency => 'USD',
        },
    },
};

my %args = (
    token          => 'TEST_TOKEN',
    environment    => 'sandbox',
    square_version => '2025-01-23',
    payload        => $payload,
);

my $success_response = {
    ok     => 1,
    status => 200,
    json   => {
        payment => {
            id          => 'TEST_PAYMENT_ID',
            status      => 'COMPLETED',
            source_type => 'CASH',
            location_id => 'TEST_LOCATION',
            amount_money => {
                amount   => 300,
                currency => 'USD',
            },
        },
    },
};

my $response = dclone($success_response);
my %request;
my $simulate_exception = 0;

{
    no warnings qw(redefine once);

    local *Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API::_square_request =
        sub {
            %request = @_;

            die 'Simulated connection failure'
                if $simulate_exception;

            return $response;
        };

    my $result = $cash_payments->_submit_square_payment(%args);

    ok($result->{ok}, 'Completed cash payment accepted');

    is(
        $result->{status},
        'synced',
        'Successful response marked as synced'
    );

    is(
        $result->{square_payment_id},
        'TEST_PAYMENT_ID',
        'Square payment ID returned'
    );

    is(
        $request{path},
        '/v2/payments',
        'Payments API endpoint used'
    );

    is($request{method}, 'POST', 'POST request used');

    is(
        $request{environment},
        'sandbox',
        'Sandbox environment preserved'
    );

    is_deeply(
        $request{payload},
        $payload,
        'Original queued payload submitted unchanged'
    );

    for my $case (
        ['Incorrect amount', sub {
            $_[0]->{json}->{payment}->{amount_money}->{amount} = 500;
        }],
        ['Incorrect currency', sub {
            $_[0]->{json}->{payment}->{amount_money}->{currency} = 'CAD';
        }],
        ['Incorrect location', sub {
            $_[0]->{json}->{payment}->{location_id} = 'OTHER_LOCATION';
        }],
        ['Incorrect payment type', sub {
            $_[0]->{json}->{payment}->{source_type} = 'CARD';
        }],
        ['Incomplete payment', sub {
            $_[0]->{json}->{payment}->{status} = 'PENDING';
        }],
        ['Missing payment ID', sub {
            delete $_[0]->{json}->{payment}->{id};
        }],
        ['Missing payment response', sub {
            delete $_[0]->{json}->{payment};
        }],
        ['Invalid JSON response', sub {
            delete $_[0]->{json};
        }],
    ) {
        my ($description, $modify) = @{$case};

        $response = dclone($success_response);
        $modify->($response);

        $result = $cash_payments->_submit_square_payment(%args);

        ok(!$result->{ok}, "$description rejected");

        is(
            $result->{status},
            'needs_review',
            "$description requires review"
        );
    }

    for my $http_status (400, 401, 429, 500, 503) {
        $response = {
            ok     => 0,
            status => $http_status,
        };

        $result = $cash_payments->_submit_square_payment(%args);

        is(
            $result->{status},
            'needs_review',
            "HTTP $http_status requires review"
        );
    }

    $simulate_exception = 1;

    $result = $cash_payments->_submit_square_payment(%args);

    is(
        $result->{status},
        'needs_review',
        'Connection failure requires review'
    );

    ok(
        !$result->{ok},
        'Connection failure not marked as successful'
    );
}

done_testing();

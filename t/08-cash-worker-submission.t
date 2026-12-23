#!/usr/bin/env perl

use Modern::Perl;
use FindBin;

my $script =
    "$FindBin::Bin/../scripts/test-cash-worker-submission.pl";

die "Cash queue test not found\n"
    unless -f $script;

my @include_paths =
    map { "-I$_" }
    grep { !ref($_) }
    @INC;

exec $^X, @include_paths, $script
    or die "Unable to execute cash queue test: $!";

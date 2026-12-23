#!/usr/bin/env perl

use Modern::Perl;
use FindBin;

my $script =
    "$FindBin::Bin/../scripts/test-cash-worker-config.pl";

die "Cash test script not found\n"
    unless -f $script;

my @include_paths =
    map { "-I$_" }
    grep { !ref($_) }
    @INC;

exec $^X, @include_paths, $script
    or die "Unable to execute cash test: $!";

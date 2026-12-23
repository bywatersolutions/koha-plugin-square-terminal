#!/usr/bin/env perl

use Modern::Perl;

use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Spec;

my $worker = File::Spec->catfile(
    dirname(abs_path(__FILE__)),
    '..',
    'Koha',
    'Plugin',
    'Com',
    'ByWaterSolutions',
    'SquareTerminal',
    'cash-sync.pl',
);

die "Packaged cash synchronization worker not found\n"
    unless -f $worker;

local $0 = $worker;

do $worker;

die $@ if $@;

die "Unable to execute cash synchronization worker: $!\n";

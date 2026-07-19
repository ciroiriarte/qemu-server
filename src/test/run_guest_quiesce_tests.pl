#!/usr/bin/perl

use strict;
use warnings;

use lib qw(..);

use Test::MockModule;
use Test::More;

use PVE::QemuServer::BlockJob;

# run_with_guest_quiesced(): how the guest is quiesced, that it is always released, and
# that a failed release ends the task with a warning instead of failing it.

my @calls;
my %fail; # name of a call => error it raises, or an arrayref of errors for successive calls
my @warnings; # what log_warn() got
my $status = 'running';
my $freeze_applicable = 1;

my $call = sub {
    my ($name) = @_;
    push @calls, $name;
    my $f = $fail{$name};
    $f = shift(@$f) if ref($f) eq 'ARRAY';
    die $f if $f;
};

my $blockjob = Test::MockModule->new('PVE::QemuServer::BlockJob');
$blockjob->redefine(
    mon_cmd => sub { die "qmp timeout\n" if $status eq 'DIE'; return { status => $status } },
    log_warn => sub { push @warnings, $_[0] },
);
my $agent = Test::MockModule->new('PVE::QemuServer::Agent');
$agent->redefine(
    guest_fs_freeze_applicable => sub { $freeze_applicable },
    guest_fs_freeze => sub { $call->('freeze') },
    guest_fs_thaw => sub { $call->('thaw') },
);
my $runstate = Test::MockModule->new('PVE::QemuServer::RunState');
$runstate->redefine(
    vm_suspend => sub { $call->('suspend') },
    vm_resume => sub { $call->('resume') },
);

my $tests = [
    {
        name => 'agent freeze, then thaw',
        calls => ['freeze', 'code', 'thaw'],
        quiesced => 1,
    },
    {
        name => 'no agent: suspend, then resume',
        freeze_applicable => 0,
        calls => ['suspend', 'code', 'resume'],
        quiesced => 1,
    },
    {
        name => 'failed freeze falls back to suspend',
        fail => { freeze => "agent timeout\n" },
        calls => ['freeze', 'thaw', 'suspend', 'code', 'resume'],
        quiesced => 1,
    },
    {
        name => 'nothing quiesces: code runs unquiesced',
        fail => { freeze => "agent timeout\n", suspend => "qmp timeout\n" },
        calls => ['freeze', 'thaw', 'suspend', 'code'],
        quiesced => 0,
    },
    {
        name => 'a paused guest is left paused',
        status => 'paused',
        calls => ['code'],
        quiesced => 1,
    },
    {
        name => 'state unknown: not quiesced, so a paused guest is not resumed',
        status => 'DIE',
        calls => ['code'],
        quiesced => 0,
    },
    {
        name => 'error from code: the guest is still thawed',
        fail => { code => "copy failed\n" },
        calls => ['freeze', 'code', 'thaw'],
        error => qr/^copy failed$/,
    },
    {
        name => 'failed thaw warns, the operation stands',
        fail => { thaw => "agent gone\n" },
        calls => ['freeze', 'code', 'thaw'],
        quiesced => 1,
        warning => qr/failed to thaw the guest filesystems of VM 100.*agent gone/s,
    },
    {
        name => 'failed resume warns, the operation stands',
        freeze_applicable => 0,
        fail => { resume => "qmp gone\n" },
        calls => ['suspend', 'code', 'resume'],
        quiesced => 1,
        warning => qr/failed to resume VM 100, it may still be paused - qmp gone/,
    },
    {
        name => 'failed freeze whose thaw fails: thawed again after the resume',
        fail => { freeze => "agent timeout\n", thaw => ["agent busy\n", undef] },
        calls => ['freeze', 'thaw', 'suspend', 'code', 'resume', 'thaw'],
        quiesced => 1,
    },
    {
        name => 'failed freeze whose thaw keeps failing: warns',
        fail => { freeze => "agent timeout\n", thaw => "agent gone\n" },
        calls => ['freeze', 'thaw', 'suspend', 'code', 'resume', 'thaw'],
        quiesced => 1,
        warning => qr/failed to thaw the guest filesystems/,
    },
];

for my $t (@$tests) {
    @calls = ();
    @warnings = ();
    %fail = map { $_ => (ref($t->{fail}->{$_}) ? [$t->{fail}->{$_}->@*] : $t->{fail}->{$_}) }
        keys(($t->{fail} // {})->%*);
    $status = $t->{status} // 'running';
    $freeze_applicable = $t->{freeze_applicable} // 1;

    my $quiesced;
    local $SIG{__WARN__} = sub { };
    eval {
        PVE::QemuServer::BlockJob::run_with_guest_quiesced(
            100, undef,
            sub {
                ($quiesced) = @_;
                $call->('code');
            },
        );
    };
    my $err = $@;

    is_deeply(\@calls, $t->{calls}, "$t->{name}: calls");
    if ($t->{error}) {
        like($err, $t->{error}, "$t->{name}: error");
    } else {
        is($err, '', "$t->{name}: no error");
        is($quiesced ? 1 : 0, $t->{quiesced}, "$t->{name}: quiesced flag");
    }
    if ($t->{warning}) {
        like(join('', @warnings), $t->{warning}, "$t->{name}: warning");
    } else {
        is(scalar(@warnings), 0, "$t->{name}: no warning");
    }
}

done_testing();

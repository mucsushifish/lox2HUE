#!/usr/bin/perl
# Several bridges: configuration helpers and the controller per bridge

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../bin/lib";
use Test::More;
use Lox2Hue::Bridges qw(bridge_list bridge_key channel_bridge);
use Lox2Hue::Controller;
use Lox2Hue::MultiController;
use Lox2Hue::Wakeup;

package FakeDriver {
	sub new { my ($c, $name) = @_; bless { name => $name, sent => [] }, $c }
	sub set_light { my ($s, $id, $c) = @_; push @{ $s->{sent} }, [ 'light', $id, {%$c} ]; 1 }
	sub set_group { my ($s, $id, $c) = @_; push @{ $s->{sent} }, [ 'group', $id, {%$c} ]; 1 }
	sub all_off   { my ($s) = @_; push @{ $s->{sent} }, ['alloff']; 1 }
	sub get_light { undef }
	sub take      { my ($s) = @_; my @x = @{ $s->{sent} }; $s->{sent} = []; @x }
}

package DyingDriver {
	our @ISA = ('FakeDriver');
	sub all_off { die "bridge unreachable\n" }
}

# --- bridge_list ---------------------------------------------------------

my @b = bridge_list({ bridge => { host => '10.0.0.2', user => 'u' } });
is(scalar @b, 1, 'old config: one bridge');
is($b[0]{id}, '1', 'old config: id 1');
is($b[0]{host}, '10.0.0.2', 'old config: host kept');
is($b[0]{driver}, 'huev2', 'old config: default driver');

@b = bridge_list({});
is(scalar @b, 1, 'empty config: one empty bridge');

@b = bridge_list({
	bridge  => { host => 'ignored' },
	bridges => [
		{ id => 'og', host => '10.0.0.3', driver => 'huev1' },
		{ id => 'eg', host => '10.0.0.4' },
		{ id => 'og', host => 'duplicate' },
		{ host => 'no id' },
	],
});
is_deeply([ map { $_->{id} } @b ], [ 'og', 'eg' ], 'bridges: order kept, duplicates and missing ids dropped');
is($b[0]{driver}, 'huev1', 'bridges: driver kept');
is($b[1]{driver}, 'huev2', 'bridges: default driver');

isnt(bridge_key($b[0]), bridge_key($b[1]), 'bridge_key differs');
is(bridge_key({ %{ $b[0] }, name => 'x' }), bridge_key($b[0]), 'bridge_key ignores the name');

is(channel_bridge({ id => 1 }, 'og'), 'og', 'channel without bridge: default');
is(channel_bridge({ id => 1, bridge => 'eg' }, 'og'), 'eg', 'channel with bridge');

# --- MultiController -----------------------------------------------------

my @log;
my $logger = sub { push @log, [@_] };
my $t = 0;
my ($d1, $d2) = (FakeDriver->new('og'), FakeDriver->new('eg'));
my $c1 = Lox2Hue::Controller->new(driver => $d1, now => sub { $t }, log => $logger, channels => [
	{ id => '1', type => 'rgb_hs',     target_id => 3 },
	{ id => '2', type => 'brightness', target_id => 4 },
]);
my $c2 = Lox2Hue::Controller->new(driver => $d2, now => sub { $t }, log => $logger, channels => [
	{ id => '10', type => 'rgb_hs', target_id => 3 },
	{ id => 'g',  type => 'onoff',  target => 'group', target_id => 1 },
	{ id => '1',  type => 'onoff',  target_id => 9 },
]);
my $m = Lox2Hue::MultiController->new(controllers => [ [ 'og', $c1 ], [ 'eg', $c2 ] ], log => $logger);

is_deeply([ sort $m->channel_ids ], [ sort qw(1 2 10 g) ], 'channel ids of all bridges, without duplicates');
ok((grep { $_->[0] == 4 && $_->[1] =~ /more than one bridge/ } @log), 'duplicate channel id is logged');
is($m->channel_type('10'), 'rgb_hs', 'channel_type from second bridge');
is($m->channel_type('1'), 'rgb_hs', 'duplicate channel id: first bridge wins');
is($m->channel_type('x'), undef, 'channel_type unknown');
is($m->controller('eg'), $c2, 'controller by bridge id');
is_deeply([ $m->bridge_ids ], [ 'og', 'eg' ], 'bridge ids in order');

$m->value('10', 100);
is(scalar $d1->take, 0, 'value for bridge eg: nothing on og');
my @s = $d2->take;
is(scalar @s, 1, 'value for bridge eg: sent on eg');
is($s[0][1], 3, 'value for bridge eg: lamp 3 of eg');

$m->value('1', 100);
is(scalar $d1->take, 1, 'channel 1 goes to og');
is(scalar $d2->take, 0, 'channel 1 not to eg');

@log = ();
$m->value('nope', 1);
ok((grep { $_->[1] =~ /Unknown or disabled channel 'nope'/ } @log), 'unknown channel logged');

$m->all_off;
is_deeply([ $d1->take ], [ ['alloff'] ], 'all_off on og');
is_deeply([ $d2->take ], [ ['alloff'] ], 'all_off on eg');

# a failing bridge does not stop all_off on the others
my $d3 = DyingDriver->new('dead');
my $c3 = Lox2Hue::Controller->new(driver => $d3, now => sub { $t }, channels => []);
my $m2 = Lox2Hue::MultiController->new(controllers => [ [ 'dead', $c3 ], [ 'og', $c1 ] ], log => $logger);
@log = ();
$m2->all_off;
is_deeply([ $d1->take ], [ ['alloff'] ], 'all_off continues after a failing bridge');
ok((grep { $_->[0] == 3 && $_->[1] =~ /Bridge dead/ } @log), 'failing bridge logged');

$m->tick;
pass('tick over all bridges');

# --- Wake-up through the MultiController ---------------------------------

my $w = Lox2Hue::Wakeup->new(
	controller => $m,
	now        => sub { $t },
	wakeups    => [ { id => 'w1', channel => '10', ramp_min => 1, r => 100, g => 0, b => 0 } ],
);
$w->value('w1', 1);
$t += 30000;
$w->tick;
@s = $d2->take;
ok(scalar @s >= 1, 'wake-up drives a channel of the second bridge');
is(scalar $d1->take, 0, 'wake-up does not touch the first bridge');

done_testing;

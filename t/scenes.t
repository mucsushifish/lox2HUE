#!/usr/bin/perl
# Scene channels, scene recall in the controller and the scene lists of both drivers

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../bin/lib";
use Test::More;
use JSON;
use Lox2Hue::Controller;
use Lox2Hue::MultiController;
use Lox2Hue::Scenes;
use Lox2Hue::Wakeup;
use Lox2Hue::Driver::HueV1;
use Lox2Hue::Driver::HueV2;

package FakeDriver {
	sub new { bless { sent => [], state => {} }, shift }
	sub set_light    { my ($s, $id, $c) = @_; push @{ $s->{sent} }, [ 'light', $id, {%$c} ]; 1 }
	sub set_group    { my ($s, $id, $c) = @_; push @{ $s->{sent} }, [ 'group', $id, {%$c} ]; 1 }
	sub all_off      { my ($s) = @_; push @{ $s->{sent} }, [ 'alloff' ]; 1 }
	sub get_light    { my ($s, $id) = @_; $s->{state}{$id} }
	sub recall_scene { my ($s, $g, $id) = @_; push @{ $s->{sent} }, [ 'scene', $g, $id ]; 1 }
	sub group_lights { my ($s, $g) = @_; $g == 1 ? (3, 4) : () }
	sub take         { my ($s) = @_; my @x = @{ $s->{sent} }; $s->{sent} = []; @x }
}

my $t = 0;
my @log;
my $drv = FakeDriver->new;
my $ctl = Lox2Hue::Controller->new(
	driver   => $drv,
	now      => sub { $t },
	log      => sub { push @log, $_[1] },
	channels => [
		{ id => '3', type => 'rgb_hs', target_id => 3, powermode => 'plug' },
		{ id => '5', type => 'rgb_hs', target_id => 5, powermode => 'plug' },
	],
);
my $multi = Lox2Hue::MultiController->new(controllers => [ [ '1', $ctl ] ]);
my $sc = Lox2Hue::Scenes->new(
	controller => $multi,
	log        => sub { push @log, $_[1] },
	scenes     => [
		{ id => 's1', bridge => '1', group => 1, enabled => 1, map => { 1 => 'S-READ', 2 => 'S-RELAX' } },
		{ id => 's2', bridge => '1', group => 2, enabled => 0, map => { 1 => 'X' } },
		{ id => 's3', bridge => '9', group => 1, enabled => 1, map => { 1 => 'X' } },
	],
);

ok($sc->has('s1'), 'scene channel known');
ok(!$sc->has('s2'), 'disabled scene channel ignored');
ok(!$sc->value('3', 1), 'lamp channel is not a scene channel');

# Lamp 3 on via Loxone: burst running
$ctl->value('3', 100);
$drv->take;
ok($ctl->{slots}{'light:3'}{burst}, 'burst running before the scene');

ok($sc->value('s1', 2), 'value handled');
is_deeply([ $drv->take ], [ [ 'scene', 1, 'S-RELAX' ] ], 'number 2 recalls the mapped scene of group 1');
my $slot = $ctl->{slots}{'light:3'};
ok(!$slot->{burst} && !$slot->{cmd} && $slot->{on}, 'scene ends burst and forgets the Loxone command of lamp 3');
for (1 .. 100) { $t += 100; $ctl->tick }
is_deeply([ $drv->take ], [], 'no burst or watch resend after the scene');

$sc->value('s1', 0);
is_deeply([ $drv->take ], [ [ 'group', 1, { on => 0 } ] ], '0 switches the group off');
ok(!$ctl->{slots}{'light:3'}{on}, 'lamp 3 marked off');
$ctl->value('3', 100);
ok(scalar(grep { $_->[0] eq 'light' } $drv->take), 'next Loxone value for lamp 3 is sent again');

$sc->value('s1', -1);
$sc->value('s1', 7);
$sc->value('s1', 'abc');
is_deeply([ $drv->take ], [], 'negative, unmapped and invalid values send nothing');
ok(grep({ /no scene for number 7/ } @log), 'unmapped number logged');

@log = ();
$sc->value('s3', 1);
ok(grep({ /bridge '9' is not configured/ } @log), 'unknown bridge logged');

# Scene lists
my $v2 = Lox2Hue::Driver::HueV2::scenes_from_v2(
	[
		{ id => 'S2', metadata => { name => 'lesen' },   group => { rid => 'R1', rtype => 'room' } },
		{ id => 'S1', metadata => { name => 'Energie' }, group => { rid => 'R1', rtype => 'room' } },
		{ id => 'S3', metadata => { name => 'Hell' },    group => { rid => 'Z1', rtype => 'zone' } },
		{ id => 'S4', metadata => { name => 'Ent' },     group => { rid => 'E1', rtype => 'entertainment_configuration' } },
	],
	[ { id => 'R1', id_v1 => '/groups/1' } ],
	[ { id => 'Z1', id_v1 => '/groups/7' } ],
);
is_deeply($v2, { 1 => [ { id => 'S1', name => 'Energie' }, { id => 'S2', name => 'lesen' } ], 7 => [ { id => 'S3', name => 'Hell' } ] },
	'v2 scenes per room/zone, sorted by name, others left out');

my $v1 = Lox2Hue::Driver::HueV1::scenes_from_v1({
	abc => { name => 'Relax', type => 'GroupScene', group => '2' },
	def => { name => 'Alt',   type => 'LightScene' },
	ghi => { name => 'Weg',   type => 'GroupScene', group => '2', recycle => JSON::true },
});
is_deeply($v1, { 2 => [ { id => 'abc', name => 'Relax' } ] }, 'v1 group scenes only');

# v2 requests with a stubbed bridge
my $d = Lox2Hue::Driver::HueV2->new(host => 'x', user => 'k', no_events => 1);
my @req;
{
	no warnings 'redefine';
	*Lox2Hue::Driver::HueV2::_request = sub {
		my ($self, $m, $path, $data) = @_;
		push @req, [ $m, $path, $data ];
		return { data => [ { id => 'R1', id_v1 => '/groups/1', children => [ { rid => 'D3', rtype => 'device' }, { rid => 'D9', rtype => 'device' } ] } ] } if $path eq 'resource/room';
		return { data => [ { id => 'Z1', id_v1 => '/groups/7', children => [ { rid => 'L4', rtype => 'light' } ] } ] } if $path eq 'resource/zone';
		return { data => [] };
	};
}
$d->{mapped} = 1;
$d->{v1_of}  = { L3 => 3, L4 => 4, L5 => 5 };
$d->{device} = { L3 => 'D3', L5 => 'D3', L4 => 'D4' };
ok($d->recall_scene(1, 'S1'), 'v2 recall ok');
is_deeply($req[0], [ 'PUT', 'resource/scene/S1', { recall => { action => 'active' } } ], 'v2 recall request');
is_deeply([ $d->group_lights(1) ], [ 3, 5 ], 'v2 room lamps via devices, device with two lights');
is_deeply([ $d->group_lights(7) ], [ 4 ], 'v2 zone lamps');
is_deeply([ $d->group_lights(9) ], [], 'v2 unknown group');

# A scene or room off from Loxone takes over from a running light alarm on a
# lamp of that room, as a value on the lamp channel itself does
{
	my $tw = 0;
	my $wdrv = FakeDriver->new;
	my $wakeup;
	my $wctl = Lox2Hue::Controller->new(
		driver   => $wdrv,
		now      => sub { $tw },
		options  => { enable_burst => 0, enable_watch => 0 },
		channels => [
			{ id => '3', type => 'brightness', target_id => 3 },
			{ id => '5', type => 'brightness', target_id => 5 },
		],
		on_group => sub { $wakeup->channel_used($_) for @_ },
	);
	my $wmulti = Lox2Hue::MultiController->new(controllers => [ [ '1', $wctl ] ]);
	$wakeup = Lox2Hue::Wakeup->new(controller => $wmulti, now => sub { $tw },
		wakeups => [
			{ id => 'w3', channel => '3', ramp_min => 10, enabled => 1 },
			{ id => 'w5', channel => '5', ramp_min => 10, enabled => 1 },
		]);
	my $wsc = Lox2Hue::Scenes->new(controller => $wmulti,
		scenes => [ { id => 's1', bridge => '1', group => 1, enabled => 1, map => { 2 => 'S-RELAX' } } ]);
	my $lamp_on = sub { my $n = shift; grep { $_->[0] eq 'light' && $_->[1] == $n && $_->[2]{on} } @_ };

	$wakeup->value('w3', 1);
	$wakeup->value('w5', 1);
	$tw = 300_000;
	$wakeup->tick;
	$wdrv->take;
	$wsc->value('s1', 0);
	is_deeply([ $wdrv->take ], [ [ 'group', 1, { on => 0 } ] ], 'room 1 off during the light alarm');
	is_deeply([ sort keys %{ $wakeup->running } ], ['w5'], 'room off stops the alarm of lamp 3 in room 1, not of lamp 5');
	$tw += 5000;
	$wakeup->tick;
	my @sent = $wdrv->take;
	ok(!$lamp_on->(3, @sent), 'lamp 3 stays off');
	ok($lamp_on->(5, @sent), 'alarm of lamp 5 outside the room goes on');

	$wakeup->value('w3', 0);
	is_deeply([ grep { $_->[1] == 3 } $wdrv->take ], [], 'alarm end after the room off sends nothing to lamp 3');

	$wakeup->value('w3', 1);
	$tw += 300_000;
	$wakeup->tick;
	$wdrv->take;
	$wsc->value('s1', 2);
	is_deeply([ $wdrv->take ], [ [ 'scene', 1, 'S-RELAX' ] ], 'scene recalled during the light alarm');
	ok(!$wakeup->running->{w3}, 'scene stops the alarm of lamp 3');
	$tw += 5000;
	$wakeup->tick;
	ok(!$lamp_on->(3, $wdrv->take), 'the alarm does not override the scene');
}

done_testing;

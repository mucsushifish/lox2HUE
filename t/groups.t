#!/usr/bin/perl
# A value for a group channel also counts for the lamps of the group: burst,
# watch and light alarms of a lamp must not undo it

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../bin/lib";
use Test::More;
use Lox2Hue::Controller;
use Lox2Hue::MultiController;
use Lox2Hue::Wakeup;
use Lox2Hue::Driver::HueV2;

# Bridge with room 1 (lamps 3, 4) and lamp 5 outside; lamps follow commands
package RoomDriver {
	sub new { bless { sent => [], asked => 0, room => [ 3, 4 ], state => { map { $_ => { reachable => 1, on => 0 } } 3 .. 5 } }, shift }
	sub _apply { my ($s, $id, $c) = @_; my $st = $s->{state}{$id}; $st->{$_} = $c->{$_} for grep { exists $c->{$_} } qw(on bri ct); $st->{colormode} = 'ct' if $c->{ct}; }
	sub set_light { my ($s, $id, $c) = @_; push @{ $s->{sent} }, [ 'light', $id, {%$c} ]; $s->_apply($id, $c); 1 }
	sub set_group {
		my ($s, $id, $c) = @_;
		return 0 if $s->{down};
		push @{ $s->{sent} }, [ 'group', $id, {%$c} ];
		$s->_apply($_, $c) for @{ $s->{room} };
		1;
	}
	sub get_light { my ($s, $id) = @_; $s->{state}{$id} }
	sub group_lights { my ($s) = @_; $s->{asked}++; return $s->{no_answer} ? () : @{ $s->{room} } }
	sub take { my ($s) = @_; my @x = @{ $s->{sent} }; $s->{sent} = []; @x }
}

my $t = 0;
sub setup {
	my $drv = RoomDriver->new;
	my $c = Lox2Hue::Controller->new(
		driver   => $drv,
		now      => sub { $t },
		channels => [
			{ id => '3', type => 'brightness', target_id => 3, powermode => 'plug' },
			{ id => '4', type => 'brightness', target_id => 4, powermode => 'cut' },
			{ id => '5', type => 'brightness', target_id => 5, powermode => 'plug' },
			{ id => '3b', type => 'bulb',      target_id => 3, powermode => 'plug' },
			{ id => 'g', type => 'brightness', target => 'group', target_id => 1 },
			{ id => 'gw', type => 'bulb',      target => 'group', target_id => 1 },
		],
	);
	my $run = sub { my $end = $t + shift; while ($t < $end) { $t += 100; $c->tick } };
	return ($drv, $c, $run);
}
sub lamps { return map { $_->[1] } grep { $_->[0] eq 'light' } @_ }

subtest 'watch does not switch a lamp on again after the room was switched off' => sub {
	my ($drv, $c, $run) = setup();
	$c->value($_, 80) for qw(3 5);
	$run->(20_000);
	$drv->take;
	$c->value('g', 0);
	$run->(30_000);
	is_deeply([ lamps($drv->take) ], [], 'nothing sent to a lamp');
	is($drv->{state}{3}{on}, 0, 'lamp 3 is still off');
	$drv->{state}{5}{on} = 0;
	$run->(20_000);
	ok(scalar(grep { $_ == 5 } lamps($drv->take)), 'lamp 5 outside the room is still watched');
};

subtest 'room off ends a running burst' => sub {
	my ($drv, $c, $run) = setup();
	$c->value('4', 80);
	$run->(500);
	$c->value('g', 0);
	$drv->take;
	$run->(10_000);
	is_deeply([ lamps($drv->take) ], [], 'no burst after room off');
	$c->value('4', 80);
	$run->(10_000);
	is(scalar lamps($drv->take), 6, 'switched on again: command and burst');
};

subtest 'new brightness for the room is not reset to the old one of a lamp' => sub {
	my ($drv, $c, $run) = setup();
	$c->value('3b', 100);
	$run->(20_000);
	my $ct = $drv->{state}{3}{ct};
	$drv->take;
	$c->value('g', 40);
	$run->(20_000);
	is_deeply([ lamps($drv->take) ], [], 'watch accepts the brightness of the room');
	$drv->{state}{3}{on} = 0;
	$run->(5_000);
	my ($fix) = grep { $_->[0] eq 'light' } $drv->take;
	is($fix->[2]{bri}, $drv->{state}{4}{bri}, 'watch repeats the brightness of the room');
	is($fix->[2]{ct}, $ct, '... with the colour of the lamp');
	$c->value('gw', 20);
	$run->(20_000);
	is_deeply([ lamps($drv->take) ], [], 'colour of the room replaces the colour of the lamp');
};

subtest 'off for a lamp right after the room was switched on' => sub {
	my ($drv, $c, $run) = setup();
	$c->value('3', 80);
	$c->value('3', 0);
	$run->(1_000);
	$c->value('g', 80);
	$drv->take;
	$c->value('3', 0);
	is_deeply([ lamps($drv->take) ], [3], 'not suppressed as a repeated off');
};

subtest 'room on does not count as switching on the lamp' => sub {
	my ($drv, $c, $run) = setup();
	$c->value('g', 80);
	$run->(10_000);
	is_deeply([ lamps($drv->take) ], [], 'no burst for lamps without a command of their own');
	$c->value('4', 80);
	$run->(10_000);
	is(scalar lamps($drv->take), 6, 'the own channel still starts the burst');
};

subtest 'failed group command changes nothing' => sub {
	my ($drv, $c, $run) = setup();
	$c->value('3', 80);
	$run->(20_000);
	$drv->{down} = 1;
	$c->value('g', 0);
	ok($c->{slots}{'light:3'}{cmd}, 'command of the lamp kept');
};

subtest 'the bridge is not asked for every value' => sub {
	my ($drv, $c) = setup();
	for (1 .. 50) { $t += 200; $c->value('g', $_) }
	is($drv->{asked}, 1, '50 values in 10 s: one question');
	$t += 60_000;
	$drv->{room} = [ 3, 4, 5 ];
	$c->value('5', 80);
	$c->value('g', 0);
	is($drv->{asked}, 2, 'asked again after a minute');
	ok(!$c->{slots}{'light:5'}{on}, 'lamp added to the room is known');
	$t += 60_000;
	$drv->{no_answer} = 1;
	$c->value('5', 80);
	$c->value('g', 0);
	ok(!$c->{slots}{'light:5'}{on}, 'no answer: previous list is used');

	my $d2 = RoomDriver->new;
	my $c2 = Lox2Hue::Controller->new(driver => $d2, now => sub { $t },
		channels => [ { id => 'g', type => 'brightness', target => 'group', target_id => 1 } ]);
	$c2->value('g', 50);
	is($d2->{asked}, 0, 'only group channels: never asked');
};

subtest 'light alarms' => sub {
	my ($drv, $c) = setup();
	my $multi = Lox2Hue::MultiController->new(controllers => [ [ '1', $c ] ]);
	is_deeply([ $multi->affected_channels('g') ], [qw(3 4 3b g gw)], 'group: its channels and those of its lamps');
	is_deeply([ $multi->affected_channels('3') ], [qw(3 3b)], 'lamp: channels of the same lamp, not the group');
	is_deeply([ $multi->affected_channels('nope') ], [], 'unknown channel');

	my $w = Lox2Hue::Wakeup->new(controller => $multi, now => sub { $t }, wakeups => [
		map { { id => "w$_", channel => $_, ramp_min => 10, enabled => 1 } } qw(3b 5 g) ]);
	my $loxone = sub { my ($id, $v) = @_; $w->channel_used($_) for $multi->affected_channels($id); $multi->value($id, $v) };
	$w->value("w$_", 1) for qw(3b 5);
	$t += 300_000;
	$w->tick;
	$loxone->('g', 0);
	is_deeply([ sort keys %{ $w->running } ], ['w5'], 'room off stops the alarm of a lamp in the room only');
	$drv->take;
	$t += 30_000;
	$w->tick;
	is_deeply([ lamps($drv->take) ], [5], 'lamp 3 stays off');

	$w->value('w3b', 1);
	$loxone->('3', 50);
	ok(!$w->running->{w3b}, 'value on another channel of the same lamp stops the alarm');

	$w->value('wg', 1);
	$t += 60_000;
	$w->tick;
	ok($w->running->{wg}, 'an alarm on the room does not stop itself');
};

subtest 'API v2: group 0 contains all lamps' => sub {
	my $d = Lox2Hue::Driver::HueV2->new(host => 'x', user => 'x', no_events => 1);
	$d->{mapped} = 1;
	$d->{lights} = { 10 => 'a', 2 => 'b' };
	is_deeply([ $d->group_lights(0) ], [ 2, 10 ], 'all lamps');
};

done_testing;

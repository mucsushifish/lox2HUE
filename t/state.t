#!/usr/bin/perl
# Publishing bridge states to MQTT (Lox2Hue::State)

use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../bin/lib";
use Test::More;
use JSON;
use Lox2Hue::State;

my $t = 0;
my @out;
my $st = Lox2Hue::State->new(
	prefix  => 'lox2hue/state/1',
	now     => sub { $t },
	publish => sub { push @out, [@_] },
);
sub take { my @x = @out; @out = (); return { map { $_->[0] => $_->[1] } @x }; }

my $T = JSON::true;
my $F = JSON::false;
my @all = (
	{ id => 'L1', type => 'light', metadata => { name => 'Stehlampe' }, owner => { rid => 'D1', rtype => 'device' },
	  on => { on => $T }, dimming => { brightness => 49.8 }, color_temperature => { mirek => 370, mirek_valid => $T },
	  color => { xy => { x => 0.45, y => 0.41 } } },
	{ id => 'D1', type => 'device', metadata => { name => 'Stehlampe' }, services => [ { rid => 'L1', rtype => 'light' }, { rid => 'C1', rtype => 'zigbee_connectivity' } ] },
	{ id => 'C1', type => 'zigbee_connectivity', owner => { rid => 'D1', rtype => 'device' }, status => 'connected' },
	{ id => 'D2', type => 'device', metadata => { name => 'Flur Sensor' },
	  services => [ map { { rid => $_->[0], rtype => $_->[1] } } [ 'M2', 'motion' ], [ 'T2', 'temperature' ], [ 'LL2', 'light_level' ], [ 'P2', 'device_power' ], [ 'C2', 'zigbee_connectivity' ] ] },
	{ id => 'M2', type => 'motion', owner => { rid => 'D2' }, motion => { motion => $F, motion_report => { motion => $F, changed => 'x' } } },
	{ id => 'T2', type => 'temperature', owner => { rid => 'D2' }, temperature => { temperature => 21.37 } },
	{ id => 'LL2', type => 'light_level', owner => { rid => 'D2' }, light => { light_level_report => { light_level => 20001 } } },
	{ id => 'P2', type => 'device_power', owner => { rid => 'D2' }, power_state => { battery_level => 87, battery_state => 'normal' } },
	{ id => 'C2', type => 'zigbee_connectivity', owner => { rid => 'D2' }, status => 'connectivity_issue' },
	{ id => 'D3', type => 'device', metadata => { name => 'Schalter Küche' },
	  services => [ { rid => 'B1', rtype => 'button' }, { rid => 'B2', rtype => 'button' }, { rid => 'R3', rtype => 'relative_rotary' } ] },
	{ id => 'B1', type => 'button', owner => { rid => 'D3' }, metadata => { control_id => 1 }, button => { last_event => 'short_release' } },
	{ id => 'B2', type => 'button', owner => { rid => 'D3' }, metadata => { control_id => 2 }, button => {} },
	{ id => 'R3', type => 'relative_rotary', owner => { rid => 'D3' }, relative_rotary => {} },
	{ id => 'D4', type => 'device', metadata => { name => 'Flur-Sensor' }, services => [ { rid => 'K4', rtype => 'contact' }, { rid => 'X4', rtype => 'tamper' } ] },
	{ id => 'K4', type => 'contact', owner => { rid => 'D4' }, contact_report => { state => 'no_contact' } },
	{ id => 'X4', type => 'tamper', owner => { rid => 'D4' }, tamper_reports => [ { state => 'not_tampered' } ] },
	{ id => 'RM', type => 'room', metadata => { name => 'Wohnzimmer' } },
	{ id => 'BH', type => 'bridge_home' },
	{ id => 'G1', type => 'grouped_light', owner => { rid => 'RM', rtype => 'room' }, on => { on => $T }, dimming => { brightness => 30 } },
	{ id => 'G0', type => 'grouped_light', owner => { rid => 'BH', rtype => 'bridge_home' }, on => { on => $F } },
	{ id => 'XX', type => 'entertainment', owner => { rid => 'D9' } },
);
my $all_json = JSON->new->encode(\@all);    # the tests below change @all
$st->load(\@all);
my $p = 'lox2hue/state/1';
is_deeply(take(), {
	"$p/light/stehlampe/on"      => 1,
	"$p/light/stehlampe/bri"     => 50,
	"$p/light/stehlampe/kelvin"  => 2703,
	"$p/light/stehlampe/x"       => 0.45,
	"$p/light/stehlampe/y"       => 0.41,
	"$p/light/stehlampe/online"  => 1,
	"$p/sensor/flur_sensor/motion"        => 0,
	"$p/sensor/flur_sensor/temperature"   => 21.4,
	"$p/sensor/flur_sensor/lux"           => 100,
	"$p/sensor/flur_sensor/battery"       => 87,
	"$p/sensor/flur_sensor/battery_state" => 0,
	"$p/sensor/flur_sensor/online"        => 0,
	"$p/sensor/flur_sensor_2/contact"     => 0,
	"$p/sensor/flur_sensor_2/tamper"      => 0,
	"$p/group/wohnzimmer/on"  => 1,
	"$p/group/wohnzimmer/bri" => 30,
	"$p/group/all/on"         => 0,
}, 'full state: lamps, sensors, groups; equal names numbered; no button events from the snapshot');
ok(!grep({ !$_->[2] } @out), 'states are retained');

$st->load(\@all);
is_deeply(take(), {}, 'unchanged values are not published again');

# events
$st->update([ { id => 'M2', type => 'motion', motion => { motion_report => { motion => $T } } } ]);
is_deeply(take(), { "$p/sensor/flur_sensor/motion" => 1 }, 'motion event');
$st->update([ { id => 'L1', type => 'light', dimming => { brightness => 100 } }, { id => 'C1', type => 'zigbee_connectivity', status => 'connectivity_issue' } ]);
is_deeply(take(), { "$p/light/stehlampe/bri" => 100, "$p/light/stehlampe/online" => 0 }, 'light and connectivity events');

$st->update([ { id => 'B2', type => 'button', button => { button_report => { event => 'long_press', updated => 'x' } } } ]);
is_deeply(\@out, [ [ "$p/sensor/schalter_kueche/button2", 6, 0 ] ], 'button event: code, not retained');
@out = ();
$t = 200; $st->tick;
is_deeply(\@out, [], 'no reset before 300 ms');
$t = 300; $st->tick;
is_deeply(\@out, [ [ "$p/sensor/schalter_kueche/button2", 0, 0 ] ], 'reset to 0 after 300 ms');
@out = ();
$st->update([ { id => 'R3', type => 'relative_rotary', relative_rotary => { rotary_report => { action => 'start', rotation => { direction => 'counter_clock_wise', steps => 30 } } } } ]);
is_deeply(take(), { "$p/sensor/schalter_kueche/rotary" => -30 }, 'rotary event with sign');

$st->update([ { id => 'D2', type => 'device', metadata => { name => 'Diele' } } ]);
my $r = take();
is($r->{"$p/sensor/diele/motion"}, 1, 'renamed device: values under the new name');

$st->update([ { id => 'NEW', type => 'light', on => { on => $T } } ]);
ok(!$st->{loaded}, 'unknown resource: read again');

# sync with a driver
package FakeDrv {
	sub new { bless { resync => 1, ev => [], all => undef, reads => 0 }, shift }
	sub take_events { my ($s) = @_; my @e = @{ $s->{ev} }; $s->{ev} = []; my $r = $s->{resync}; $s->{resync} = 0; ($r, @e) }
	sub all_resources { my ($s) = @_; $s->{reads}++; $s->{all} }
}
my $d = FakeDrv->new;
my $s2 = Lox2Hue::State->new(prefix => 'x', now => sub { $t }, publish => sub { push @out, [@_] });
$t = 0;
$s2->sync($d);
is($d->{reads}, 1, 'sync reads all resources');
ok(!$s2->{loaded}, 'bridge did not answer');
$d->{all} = [ $all[0] ];
$t = 5000; $s2->sync($d);
is($d->{reads}, 1, 'no new read within 10 s');
$t = 10000; $s2->sync($d);
ok($s2->{loaded}, 'loaded on retry');
@out = ();
$d->{ev} = [ { id => 'L1', type => 'light', on => { on => JSON::false } } ];
$s2->sync($d);
is_deeply(take(), { 'x/light/stehlampe/on' => 0 }, 'events published via sync');
ok($s2->take_changed, 'overview marked changed');
ok(!$s2->take_changed, 'changed flag reset');

# the bridge connects its event stream right after the first read and asks for
# another one; until that is allowed, events of known resources still count
@out = ();
$d->{all} = JSON->new->decode($all_json);
$s2 = Lox2Hue::State->new(prefix => 'x', now => sub { $t }, publish => sub { push @out, [@_] });
$t = 20000; $s2->sync($d);
@out = ();
$d->{resync} = 1; $d->{reads} = 0;
$t = 20100; $s2->sync($d);
is($d->{reads}, 0, 'reconnected event stream: next read has to wait');
$d->{ev} = [ { id => 'B1', type => 'button', button => { button_report => { event => 'initial_press' } } },
	{ id => 'M2', type => 'motion', motion => { motion_report => { motion => $T } } } ];
$s2->sync($d);
is_deeply(take(), { 'x/sensor/schalter_kueche/button1' => 1, 'x/sensor/flur_sensor/motion' => 1 }, 'button and motion published while waiting');
$t = 30000; $s2->sync($d);
is($d->{reads}, 1, 'read again after 10 s');

# broker away: everything known is published again, once
my %before = %{ $s2->published };
@out = ();
$s2->republish;
ok(!grep({ !$_->[2] } @out), 'republish: only retained states, no button events');
my $again = take();
is(scalar(keys %$again), scalar(grep { !/button|rotary/ } keys %before), 'republish: all states');
is_deeply([ grep { $again->{$_} ne $before{$_} } keys %$again ], [], 'republish: current values');
$s2->load($d->{all});
is_deeply(take(), {}, 'republish: afterwards only changes again');

is(Lox2Hue::State::slug('Bad – Spiegel Ü'), 'bad_spiegel_ue', 'slug');
done_testing;

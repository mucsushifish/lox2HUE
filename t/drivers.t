#!/usr/bin/perl
# Request bodies of both drivers and the SSE parser of the v2 event stream

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../bin/lib";
use Test::More;
use JSON;
use Lox2Hue::Driver::HueV1;
use Lox2Hue::Driver::HueV2;
use Lox2Hue::Driver::HueV2::EventStream;

my $j = JSON->new->canonical;
my $cmd = { on => 1, bri => 254, xy => [ 0.7236, 0.2609 ], transition_ms => 1000 };

is($j->encode(Lox2Hue::Driver::HueV1::body($cmd)),
	'{"bri":254,"on":true,"transitiontime":10,"xy":[0.7236,0.2609]}', 'v1 body');
is($j->encode(Lox2Hue::Driver::HueV1::body({ on => 1, bri => 100, hue => 30000, sat => 200, transition_ms => 0 })),
	'{"bri":100,"hue":30000,"on":true,"sat":200,"transitiontime":0}', 'v1 body hue/sat');

is($j->encode(Lox2Hue::Driver::HueV2::body($cmd)),
	'{"color":{"xy":{"x":0.7236,"y":0.2609}},"dimming":{"brightness":100},"dynamics":{"duration":1000},"on":{"on":true}}', 'v2 body xy');
is($j->encode(Lox2Hue::Driver::HueV2::body({ on => 1, bri => 1, ct => 370, transition_ms => 0 })),
	'{"color_temperature":{"mirek":370},"dimming":{"brightness":0.4},"dynamics":{"duration":0},"on":{"on":true}}', 'v2 body ct, minimum brightness');
is($j->encode(Lox2Hue::Driver::HueV2::body({ on => 0 })), '{"on":{"on":false}}', 'v2 body off');

# Event stream parser: chunked transfer encoding, split at arbitrary places
my @events;
my $es = Lox2Hue::Driver::HueV2::EventStream->new(host => 'x', key => 'k', on_event => sub { push @events, shift });
my $sse = qq{: hi\n\nid: 1:0\ndata: [{"type":"update","data":[{"id":"L3","type":"light","on":{"on":true}}]}]\n\n}
	. qq{id: 2:0\ndata: [{"type":"update","data":[{"id":"L4","type":"light"}]},{"type":"add","data":[]}]\n\n};
my $body = join '', map { sprintf("%x\r\n%s\r\n", length $_, $_) } (substr($sse, 0, 30), substr($sse, 30));
my $wire = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n$body";
$es->{sock} = 1;    # pretend to be connected
for my $piece ($wire =~ /(.{1,7})/gs) {
	$es->{raw} .= $piece;
	$es->_parse;
}
is(scalar @events, 3, 'three events parsed');
is($events[0]{data}[0]{id}, 'L3', 'first event');
is($events[2]{type}, 'add', 'second message holds two events');
is($es->{last_id}, '2:0', 'last event id kept for reconnect');

# v2 driver: state from events, reachability from zigbee_connectivity
my $d = Lox2Hue::Driver::HueV2->new(host => 'x', user => 'k', no_events => 1);
$d->{mapped} = 1;
$d->{lights} = { 3 => 'L3' };
$d->{v1_of}  = { L3 => 3 };
$d->{device} = { L3 => 'D3' };
$d->{conn}   = { D3 => 'connected' };
$d->_update_state({ id => 'L3', on => { on => JSON::false }, dimming => { brightness => 50 }, color => { xy => { x => 0.3, y => 0.3 } } });
$d->_event({ type => 'update', data => [ { id => 'L3', type => 'light', on => { on => JSON::true }, color_temperature => { mirek => 366, mirek_valid => JSON::true } } ] });
is_deeply([ $d->changed ], [ 3 ], 'light event marks lamp 3 as changed');
my $s = $d->get_light(3);
is_deeply([ @$s{qw(on bri ct colormode reachable)} ], [ 1, 127, 366, 'ct', 1 ], 'state merged from event');
$d->_event({ type => 'update', data => [ { id => 'Z', type => 'zigbee_connectivity', owner => { rid => 'D3' }, status => 'connectivity_issue' } ] });
is($d->get_light(3)->{reachable}, 0, 'connectivity issue -> not reachable');
is_deeply([ $d->changed ], [ 3 ], 'connectivity event marks lamp as changed');

# Group lists: only rooms and zones with lamps
my $v1g = Lox2Hue::Driver::HueV1::groups_from_v1({
	1  => { name => 'Ambient_Front OG', type => 'Room', lights => [ '26', '27' ], recycle => JSON::false },
	6  => { name => 'Terrasse', type => 'Room', lights => [] },
	7  => { name => 'Schranklicht', type => 'Zone', lights => [ '3' ] },
	12 => { name => 'Custom group for $lights', type => 'LightGroup', lights => [ '5' ], recycle => JSON::true },
	13 => { name => 'Entertainment-Bereich 1', type => 'Entertainment', lights => [ '5' ] },
});
is_deeply($v1g, {
	1 => { name => 'Ambient_Front OG', kind => 'room', lights => 2 },
	7 => { name => 'Schranklicht', kind => 'zone', lights => 1 },
}, 'v1 groups: rooms and zones with lamps only');

my $v2g = Lox2Hue::Driver::HueV2::groups_from_v2(
	[ { id => 'R1', id_v1 => '/groups/1', metadata => { name => 'Ambient_Front OG' },
	    children => [ { rid => 'D26', rtype => 'device' }, { rid => 'D27', rtype => 'device' }, { rid => 'DS', rtype => 'device' } ] },
	  { id => 'R6', id_v1 => '/groups/6', metadata => { name => 'Terrasse' }, children => [] },
	  { id => 'R9', metadata => { name => 'no v1 number' }, children => [ { rid => 'D26', rtype => 'device' } ] } ],
	[ { id => 'Z7', id_v1 => '/groups/7', metadata => { name => 'Schranklicht' }, children => [ { rid => 'L3', rtype => 'light' } ] } ],
	[ { id => 'L26', owner => { rid => 'D26' } }, { id => 'L27', owner => { rid => 'D27' } }, { id => 'L3', owner => { rid => 'D3' } } ],
);
is_deeply($v2g, {
	1 => { name => 'Ambient_Front OG', kind => 'room', lights => 2 },
	7 => { name => 'Schranklicht', kind => 'zone', lights => 1 },
}, 'v2 groups: lamps counted via devices (rooms) and lights (zones), sensors and empty rooms ignored');

# raw events for Lox2Hue::State: kept only once someone takes them
my $e = Lox2Hue::Driver::HueV2->new(host => 'x', user => 'k', no_events => 1);
$e->_event({ type => 'update', data => [ { id => 'M', type => 'motion' } ] });
my ($rs, @got) = $e->take_events;
ok($rs && !@got, 'first take: resync, earlier events not kept');
$e->_event({ type => 'update', data => [ { id => 'M', type => 'motion' }, { id => 'B', type => 'button' } ] });
($rs, @got) = $e->take_events;
is_deeply([ $rs, map { $_->{id} } @got ], [ 0, 'M', 'B' ], 'update events handed over');
$e->_event({ type => 'add', data => [ { id => 'N', type => 'light' } ] });
($rs) = $e->take_events;
ok($rs, 'added resource -> resync');

# v2 tables: an event-stream reconnect right after a re-read does not drop commands,
# unknown groups and added resources make the driver read the tables again
{
	my $t = 100;
	my (@get, @put);
	my $m = Lox2Hue::Driver::HueV2->new(host => 'x', user => 'k', no_events => 1, now => sub { $t });
	my %answer = (
		'resource/light'               => { data => [ { id => 'L3', id_v1 => '/lights/3', owner => { rid => 'D3' } } ] },
		'resource/grouped_light'       => { data => [ { id => 'G1', id_v1 => '/groups/1' } ] },
		'resource/zigbee_connectivity' => { data => [] },
	);
	my $up = 1;
	no warnings 'redefine';
	local *Lox2Hue::Driver::HueV2::_request = sub {
		my (undef, $method, $path) = @_;
		return undef if !$up;
		if ($method eq 'GET') { push @get, $path; return $answer{$path} }
		push @put, $path;
		return { data => [] };
	};
	ok($m->set_light(3, { on => 1 }), 'first command reads the tables and is sent');
	$m->{mapped} = 0;    # what on_connect does after a reconnect of the event stream
	$t = 103;
	ok($m->set_light(3, { on => 0 }), 'command 3 s later is still sent');
	ok($m->set_group(1, { on => 0 }), 'group command 3 s later is still sent');
	is(scalar @put, 3, 'three PUTs');
	is(scalar @get, 3, 'tables read only once within 10 s');
	$t = 111;
	ok($m->set_light(3, { on => 1 }), 'after 10 s the tables are read again');
	is(scalar @get, 6, 'second read');

	ok(!$m->set_group(7, { on => 0 }), 'unknown group 7');
	ok(!$m->{mapped}, 'unknown group -> tables are read again');
	$m->{mapped} = 1;
	$m->_event({ type => 'add', data => [ { id => 'G7', type => 'grouped_light', id_v1 => '/groups/7' } ] });
	ok(!$m->{mapped}, 'added resource -> tables are read again');
	$m->{mapped} = 1;
	$m->_event({ type => 'update', data => [ { id => 'G9', type => 'grouped_light', on => { on => JSON::true } } ] });
	ok(!$m->{mapped}, 'update of an unknown grouped_light -> tables are read again');
	$m->{mapped} = 1;
	$m->_event({ type => 'update', data => [ { id => 'G1', type => 'grouped_light', on => { on => JSON::true } } ] });
	ok($m->{mapped}, 'update of a known grouped_light keeps the tables');

	$up = 0;
	$m->{mapped} = 0;
	$t = 130;
	ok(!$m->set_light(3, { on => 1 }), 'unreachable bridge: command rejected');
	$t = 131;
	ok(!$m->set_light(3, { on => 1 }), 'within 10 s after a failed read: rejected at once');
	is(scalar @put, 4, 'no PUT to an unreachable bridge');
}

# overloaded bridge (429/503): try again, but not forever
{
	package FakeHttp;
	sub new { my ($c, @s) = @_; return bless { status => [@s], count => 0 }, $c }
	sub request {
		my ($self) = @_;
		$self->{count}++;
		my $s = @{ $self->{status} } > 1 ? shift @{ $self->{status} } : $self->{status}[0];
		return { status => $s, reason => 'x', success => $s == 200, content => $s == 200 ? '{"data":[],"errors":[]}' : '' };
	}
	package main;
	my $t = 100;
	my @slept;
	my $driver = sub {
		my $d = Lox2Hue::Driver::HueV2->new(host => 'x', user => 'k', no_events => 1, now => sub { $t }, sleep => sub { push @slept, shift });
		@$d{qw(mapped lights http)} = (1, { 3 => 'L3' }, FakeHttp->new(@_));
		@slept = ();
		return $d;
	};
	my $b = $driver->(429, 503, 200);
	ok($b->set_light(3, { on => 0 }), 'command is sent after 429 and 503');
	is_deeply([ $b->{http}{count}, @slept ], [ 3, 0.25, 0.5 ], 'three tries with a growing pause');
	$b = $driver->(503);
	ok(!$b->set_light(3, { on => 0 }), 'bridge stays overloaded: gives up');
	is($b->{http}{count}, 5, 'after five tries');
	ok(!$b->set_light(3, { on => 0 }), 'next command within 10 s');
	is($b->{http}{count}, 6, 'only one try');
	$t = 111;
	$b->{http} = FakeHttp->new(503, 200);
	ok($b->set_light(3, { on => 0 }), 'after 10 s it tries several times again');
	for my $status (400, 404, 599) {
		$b = $driver->($status);
		ok(!$b->set_light(3, { on => 0 }) && $b->{http}{count} == 1, "status $status is not repeated");
	}
}

done_testing();

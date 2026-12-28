package Lox2Hue::Driver::HueV2;

# Driver for the Hue Bridge CLIP API v2 (HTTPS only, square bridge with
# firmware 1948086000 or newer, Bridge Pro).
#
# Same interface as Lox2Hue::Driver::HueV1. Lamps and groups keep their v1
# numbers in the configuration; the driver maps them to v2 resource IDs via
# the id_v1 field. Lamp states are kept up to date from the bridge's event
# stream, so get_light() answers from memory without asking the bridge.
#
# Reference used for paths and fields: the aiohue library
# (github.com/home-assistant-libs/aiohue), because the official API reference
# requires a developer login.

use strict;
use warnings;
use HTTP::Tiny;
use JSON;
use Time::HiRes ();
use Lox2Hue::Driver::HueV2::EventStream;

sub new {
	my ($class, %args) = @_;
	my $self = bless {
		host   => $args{host},
		user   => $args{user},
		log    => $args{log} || sub {},
		now    => $args{now} || sub { time() },
		http   => HTTP::Tiny->new(
			timeout         => $args{timeout} || 3,
			verify_SSL      => 0,    # the bridge uses its own certificate
			default_headers => { 'hue-application-key' => $args{user} },
		),
		json    => JSON->new->canonical,
		# seconds to wait before each new try when the bridge is overloaded
		busy_wait  => $args{busy_wait} || [ 0.25, 0.5, 0.75, 1 ],
		busy_until => 0,
		sleep      => $args{sleep} || \&Time::HiRes::sleep,
		lights  => {},   # v1 number -> uuid
		groups  => {},   # v1 number -> grouped_light uuid
		v1_of   => {},   # light uuid -> v1 number
		device  => {},   # light uuid -> device uuid
		conn    => {},   # device uuid -> zigbee status
		state   => {},   # light uuid -> { on, bri, xy, ct, colormode }
		changed => {},   # v1 numbers with new state since the last changed()
		mapped  => 0,
		map_ok  => 0,   # the last re-read of the tables succeeded
		next_map_try => 0,
		# raw events for Lox2Hue::State, only kept once take_events() was called
		collect => 0,
		events_in => [],
		resync  => 1,
	}, $class;
	$self->{events} = Lox2Hue::Driver::HueV2::EventStream->new(
		host     => $args{host},
		key      => $args{user},
		log      => $self->{log},
		on_event => sub { $self->_event(@_) },
		# after a (re)connect, events may have been missed: re-read everything
		on_connect => sub { $self->{mapped} = 0; $self->{resync} = 1; },
	) if !$args{no_events};
	return $self;
}

sub _log { my $self = shift; $self->{log}->(@_); }

# Hue v2 has no hue/sat, the controller sends xy instead
sub color_space { 'xy' }

sub _request {
	my ($self, $method, $path, $data) = @_;
	my %opts;
	$opts{content} = $self->{json}->encode($data) if $data;
	$opts{headers} = { 'Content-Type' => 'application/json' } if $data;
	# 429 or 503: the bridge is overloaded, e.g. by many commands or other apps, and
	# has not taken the command. Try again shortly, otherwise the lamp stays as it
	# is. After giving up, only one try per request for 10 s, so an overloaded
	# bridge does not hold up the daemon with every command.
	my @wait = $self->{now}->() < $self->{busy_until} ? () : @{ $self->{busy_wait} };
	my $res;
	for my $s (@wait, undef) {
		$res = $self->{http}->request($method, "https://$self->{host}/clip/v2/$path", \%opts);
		if ($res->{status} !~ /^(?:429|503)$/) {
			$self->{busy_until} = 0;
			last;
		}
		if (!defined $s) {
			$self->{busy_until} = $self->{now}->() + 10 if @wait;
			last;
		}
		$self->_log(7, "$method $path: bridge is busy ($res->{status}), next try in $s s");
		$self->{sleep}->($s);
	}
	my $out = eval { decode_json($res->{content}) };
	if (!$res->{success}) {
		my @err = $out && ref $out->{errors} eq 'ARRAY' ? map { $_->{description} } @{ $out->{errors} } : ();
		$self->_log(3, "$method $path failed: $res->{status} $res->{reason}" . (@err ? " (@err)" : ''));
		return undef;
	}
	if (!$out) {
		$self->_log(3, "$method $path: invalid JSON from bridge");
		return undef;
	}
	for (@{ $out->{errors} || [] }) {
		$self->_log(4, "$method $path: $_->{description}");
	}
	return $out;
}

# Builds the v1 -> v2 ID tables and the current lamp states
sub refresh {
	my ($self) = @_;
	my $lights = $self->_request('GET', 'resource/light') or return 0;
	my $glight = $self->_request('GET', 'resource/grouped_light') or return 0;
	my $conn   = $self->_request('GET', 'resource/zigbee_connectivity') or return 0;

	my (%l, %v1, %dev);
	for my $r (@{ $lights->{data} || [] }) {
		my ($n) = ($r->{id_v1} // '') =~ m{^/lights/(\d+)$} or next;
		$l{$n} = $r->{id};
		$v1{ $r->{id} } = $n;
		$dev{ $r->{id} } = $r->{owner}{rid} if $r->{owner};
		$self->_update_state($r);
	}
	my %g;
	for my $r (@{ $glight->{data} || [] }) {
		my ($n) = ($r->{id_v1} // '') =~ m{^/groups/(\d+)$} or next;
		$g{$n} = $r->{id};
	}
	$self->{conn} = {};
	for my $r (@{ $conn->{data} || [] }) {
		$self->{conn}{ $r->{owner}{rid} } = $r->{status} if $r->{owner};
	}
	@$self{qw(lights v1_of device groups)} = (\%l, \%v1, \%dev, \%g);
	$self->{mapped} = 1;
	$self->_log(6, sprintf('Bridge: %d lights, %d groups', scalar keys %l, scalar keys %g));
	return 1;
}

sub _ensure_mapped {
	my ($self) = @_;
	return 1 if $self->{mapped};
	# Re-read the tables at most every 10 s, so neither an unreachable bridge nor a
	# channel with a deleted lamp is hammered. In between, keep working with the
	# tables of the last successful read: an event-stream reconnect right after a
	# re-read must not drop commands for 10 s. Only after a failed read are
	# commands rejected at once.
	return $self->{map_ok} if $self->{now}->() < $self->{next_map_try};
	$self->{next_map_try} = $self->{now}->() + 10;
	$self->{map_ok} = $self->refresh ? 1 : 0;
	return $self->{map_ok};
}

# Lamp state from a GET answer or an event (events only carry changed fields)
sub _update_state {
	my ($self, $r) = @_;
	my $s = $self->{state}{ $r->{id} } ||= {};
	$s->{on} = $r->{on}{on} ? 1 : 0 if $r->{on};
	if ($r->{dimming} && defined $r->{dimming}{brightness}) {
		my $bri = sprintf('%.0f', $r->{dimming}{brightness} * 2.54);
		$s->{bri} = $bri < 1 ? 1 : $bri > 254 ? 254 : $bri + 0;
	}
	if ($r->{color} && $r->{color}{xy}) {
		$s->{xy} = [ $r->{color}{xy}{x}, $r->{color}{xy}{y} ];
		$s->{colormode} = 'xy';
	}
	if ($r->{color_temperature}) {
		if ($r->{color_temperature}{mirek_valid} && defined $r->{color_temperature}{mirek}) {
			$s->{ct} = $r->{color_temperature}{mirek};
			$s->{colormode} = 'ct';
		} elsif (exists $r->{color_temperature}{mirek_valid}) {
			$s->{colormode} = 'xy' if $r->{color};
		}
	}
	return;
}

sub _event {
	my ($self, $ev) = @_;
	if ($self->{collect}) {
		if (($ev->{type} // '') eq 'update') {
			push @{ $self->{events_in} }, @{ $ev->{data} || [] };
			# a stalled consumer must not fill the memory
			if (@{ $self->{events_in} } > 5000) {
				$self->{events_in} = [];
				$self->{resync} = 1;
			}
		} else {
			# resources added or deleted
			$self->{resync} = 1;
		}
	}
	if (($ev->{type} // '') ne 'update') {
		# a lamp, room or zone added or deleted in the Hue app: read the tables again
		$self->{mapped} = 0;
		return;
	}
	for my $r (@{ $ev->{data} || [] }) {
		my $type = $r->{type} // '';
		if ($type eq 'light' && $self->{state}{ $r->{id} }) {
			$self->_update_state($r);
			my $n = $self->{v1_of}{ $r->{id} };
			$self->{changed}{$n} = 1 if defined $n;
		} elsif ($type eq 'zigbee_connectivity' && $r->{owner} && $r->{status}) {
			$self->{conn}{ $r->{owner}{rid} } = $r->{status};
			for my $light (keys %{ $self->{device} }) {
				next if $self->{device}{$light} ne $r->{owner}{rid};
				my $n = $self->{v1_of}{$light};
				$self->{changed}{$n} = 1 if defined $n;
				$self->_log(7, "light $n: $r->{status}");
			}
		} elsif ($type eq 'light' || $type eq 'grouped_light') {
			# unknown resource, e.g. a lamp, room or zone added after start
			$self->{mapped} = 0 if $type eq 'light' || !grep { $_ eq $r->{id} } values %{ $self->{groups} };
		}
	}
	return;
}

# Reads the event stream; call often from the main loop. Never blocks long.
sub poll {
	my ($self) = @_;
	$self->{events}->poll if $self->{events} && $self->{host} && $self->{user};
	return;
}

# v1 numbers of lamps whose state changed since the last call
sub changed {
	my ($self) = @_;
	my @n = keys %{ $self->{changed} };
	$self->{changed} = {};
	return @n;
}

# Lox2Hue command -> v2 body
sub body {
	my ($cmd) = @_;
	my %b;
	$b{on} = { on => $cmd->{on} ? JSON::true : JSON::false } if exists $cmd->{on};
	if (defined $cmd->{bri}) {
		# v2 counts brightness in percent; 0 would mean "lowest", not off
		my $pct = sprintf('%.1f', $cmd->{bri} / 2.54) + 0;
		$b{dimming} = { brightness => $pct < 0.4 ? 0.4 : $pct > 100 ? 100 : $pct };
	}
	$b{color} = { xy => { x => $cmd->{xy}[0] + 0, y => $cmd->{xy}[1] + 0 } } if $cmd->{xy};
	$b{color_temperature} = { mirek => $cmd->{ct} + 0 } if defined $cmd->{ct};
	$b{dynamics} = { duration => $cmd->{transition_ms} + 0 } if defined $cmd->{transition_ms} && $cmd->{on};
	return \%b;
}

sub _put {
	my ($self, $rtype, $uuid, $cmd, $label) = @_;
	my $body = body($cmd);
	my $res = $self->_request('PUT', "resource/$rtype/$uuid", $body);
	$self->_log(7, "PUT $label " . $self->{json}->encode($body) . ($res ? ' -> ok' : ' -> error'));
	return $res ? 1 : 0;
}

sub set_light {
	my ($self, $id, $cmd) = @_;
	$self->_ensure_mapped or return 0;
	my $uuid = $self->{lights}{$id};
	if (!$uuid) {
		$self->_log(4, "Light $id is unknown to the bridge");
		$self->{mapped} = 0;
		return 0;
	}
	return $self->_put('light', $uuid, $cmd, "light $id");
}

sub set_group {
	my ($self, $id, $cmd) = @_;
	$self->_ensure_mapped or return 0;
	my $uuid = $self->{groups}{$id};
	if (!$uuid) {
		$self->_log(4, "Group $id is unknown to the bridge");
		$self->{mapped} = 0;
		return 0;
	}
	return $self->_put('grouped_light', $uuid, $cmd, "group $id");
}

# Group 0 is the bridge's group of all lights
sub all_off {
	my ($self) = @_;
	return $self->set_group(0, { on => 0 });
}

sub get_light {
	my ($self, $id) = @_;
	$self->_ensure_mapped or return undef;
	my $uuid = $self->{lights}{$id} or return undef;
	my $s = $self->{state}{$uuid} or return undef;
	my $status = $self->{conn}{ $self->{device}{$uuid} // '' } // 'connected';
	return { %$s, reachable => $status eq 'connected' ? 1 : 0 };
}

sub list_lights {
	my ($self) = @_;
	my $res = $self->_request('GET', 'resource/light') or return {};
	my %out;
	for my $r (@{ $res->{data} || [] }) {
		my ($n) = ($r->{id_v1} // '') =~ m{^/lights/(\d+)$} or next;
		$out{$n} = $r->{metadata}{name} // $n;
	}
	return \%out;
}

# Rooms and zones that contain lamps: { v1 number => { name, kind, lights } }.
# Entertainment configurations are no rooms or zones in v2 and do not appear.
sub list_groups {
	my ($self) = @_;
	my $rooms  = $self->_request('GET', 'resource/room') or return {};
	my $zones  = $self->_request('GET', 'resource/zone') or return {};
	my $lights = $self->_request('GET', 'resource/light') or return {};
	return groups_from_v2($rooms->{data}, $zones->{data}, $lights->{data});
}

sub groups_from_v2 {
	my ($rooms, $zones, $lights) = @_;
	# rooms list devices, zones list lights
	my (%device_has_light, %is_light);
	for my $l (@{ $lights || [] }) {
		$is_light{ $l->{id} } = 1;
		$device_has_light{ $l->{owner}{rid} } = 1 if $l->{owner};
	}
	my %out;
	for my $pair ([ room => $rooms ], [ zone => $zones ]) {
		my ($kind, $list) = @$pair;
		for my $g (@{ $list || [] }) {
			my ($n) = ($g->{id_v1} // '') =~ m{^/groups/(\d+)$} or next;
			my $count = 0;
			for my $c (@{ $g->{children} || [] }) {
				my $rid = $c->{rid} // '';
				$count++ if ($c->{rtype} // '') eq 'device' ? $device_has_light{$rid} : $is_light{$rid};
			}
			next if !$count;
			$out{$n} = { name => $g->{metadata}{name} // $n, kind => $kind, lights => $count };
		}
	}
	return \%out;
}

# Scenes of the rooms and zones: { group v1 number => [ { id => uuid, name } ] },
# sorted by name. Scenes of other groups (entertainment) are left out.
sub list_scenes {
	my ($self) = @_;
	my $scenes = $self->_request('GET', 'resource/scene') or return {};
	my $rooms  = $self->_request('GET', 'resource/room') or return {};
	my $zones  = $self->_request('GET', 'resource/zone') or return {};
	return scenes_from_v2($scenes->{data}, $rooms->{data}, $zones->{data});
}

sub scenes_from_v2 {
	my ($scenes, $rooms, $zones) = @_;
	my %num;
	for my $g (@{ $rooms || [] }, @{ $zones || [] }) {
		my ($n) = ($g->{id_v1} // '') =~ m{^/groups/(\d+)$} or next;
		$num{ $g->{id} } = $n;
	}
	my %out;
	for my $s (@{ $scenes || [] }) {
		my $n = $num{ $s->{group}{rid} // '' } // next;
		push @{ $out{$n} }, { id => $s->{id}, name => $s->{metadata}{name} // $s->{id} };
	}
	@$_ = sort { lc $a->{name} cmp lc $b->{name} || $a->{id} cmp $b->{id} } @$_ for values %out;
	return \%out;
}

# Activates a scene; the group is only needed by the v1 driver
sub recall_scene {
	my ($self, $group, $scene) = @_;
	my $res = $self->_request('PUT', "resource/scene/$scene", { recall => { action => 'active' } });
	$self->_log(7, "PUT scene $scene (group $group)" . ($res ? ' -> ok' : ' -> error'));
	return $res ? 1 : 0;
}

# v1 numbers of the lamps in a room or zone (rooms list devices, zones lights)
sub group_lights {
	my ($self, $group) = @_;
	$self->_ensure_mapped or return ();
	for my $kind (qw(room zone)) {
		my $res = $self->_request('GET', "resource/$kind") or next;
		for my $g (@{ $res->{data} || [] }) {
			next if ($g->{id_v1} // '') ne "/groups/$group";
			my %lights_of;
			push @{ $lights_of{ $self->{device}{$_} } }, $_ for keys %{ $self->{device} };
			my %n;
			for my $c (@{ $g->{children} || [] }) {
				my $rid = $c->{rid} // '';
				my @l = ($c->{rtype} // '') eq 'device' ? @{ $lights_of{$rid} || [] } : ($rid);
				defined $self->{v1_of}{$_} and $n{ $self->{v1_of}{$_} } = 1 for @l;
			}
			return sort { $a <=> $b } keys %n;
		}
	}
	return ();
}

# For Lox2Hue::State: (resync, partial resources from update events since the
# last call). resync is true at the start, after a reconnect of the event
# stream and after resources were added or deleted; the caller should then
# read everything with all_resources().
sub take_events {
	my ($self) = @_;
	$self->{collect} = 1;
	my @ev = @{ $self->{events_in} };
	$self->{events_in} = [];
	my $resync = $self->{resync};
	$self->{resync} = 0;
	return ($resync, @ev);
}

# Every resource of the bridge, or undef
sub all_resources {
	my ($self) = @_;
	my $res = $self->_request('GET', 'resource') or return undef;
	return $res->{data} || [];
}

1;

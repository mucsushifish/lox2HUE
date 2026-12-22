package Lox2Hue::State;

# Publishes what a Hue bridge (API v2) reports to MQTT, one topic per value:
#
#   <prefix>/light/<lamp>/on|bri|kelvin|x|y|online
#   <prefix>/group/<room or zone>/on|bri        ("all" = every lamp of the bridge)
#   <prefix>/sensor/<device>/motion|temperature|lux|contact|tamper|battery|
#                            battery_state|online|button<n>|rotary
#
# <prefix> is "<topic>/state/<bridge id>". Names are the names from the Hue app
# in lower case, with umlauts written out and other characters replaced by "_";
# equal names get "_2", "_3", ... in the order of their resource ids.
#
# States are published retained and only when they change, and all of them again
# after the connection to the broker was lost (republish). Button and rotary
# events are pulses: the event code (or the signed rotary steps) followed by 0
# after reset_ms, not retained.
#   button codes: 1 initial_press, 2 repeat, 3 short_release, 4 long_release,
#                 5 double_short_release, 6 long_press
#   battery_state: 0 normal, 1 low, 2 critical
#
# Field paths of the resources as in the Hue API v2 (cross-checked with the
# aiohue library and the Hue2Lox plugin); newer bridges send "*_report"
# objects, older ones the plain fields, both are read.

use strict;
use warnings;
use Time::HiRes ();

my %BUTTON_CODE = (
	initial_press        => 1,
	repeat               => 2,
	short_release        => 3,
	long_release         => 4,
	double_short_release => 5,
	long_press           => 6,
);
my %BATTERY_STATE = (normal => 0, low => 1, critical => 2);

# Service types that are published under the device ("sensor")
my %SENSOR_TYPE = map { $_ => 1 } qw(motion camera_motion temperature light_level contact tamper
	device_power button relative_rotary);

sub new {
	my ($class, %args) = @_;
	return bless {
		publish  => $args{publish},    # sub ($topic, $value, $retain)
		prefix   => $args{prefix},
		log      => $args{log} || sub {},
		now      => $args{now} || sub { int(Time::HiRes::time() * 1000) },
		reset_ms => $args{reset_ms} // 300,
		retry_s  => $args{retry_s} // 10,
		res      => {},    # id -> resource (merged from events)
		names    => {},    # "kind:id" -> topic name
		last     => {},    # topic -> last published value
		stale    => {},    # topic -> 1: publish again even if unchanged
		resets   => {},    # topic -> time (ms) to publish 0
		loaded   => 0,
		next_try => 0,
		changed  => 0,     # set when "last" changed, for the overview file
	}, $class;
}

sub _log { my $self = shift; $self->{log}->(@_); }

# Glue for the daemon: reads the driver's events and publishes. Call often.
sub sync {
	my ($self, $drv) = @_;
	return if !$drv->can('take_events');
	my ($resync, @ev) = $drv->take_events;
	$self->{loaded} = 0 if $resync;
	# Also while waiting for the next read (every 10 s at most): without this, the
	# first seconds after the start would miss button presses and motion.
	$self->update(\@ev) if @ev && !$resync && %{ $self->{res} };
	if (!$self->{loaded}) {
		my $now = $self->{now}->();
		if ($now >= $self->{next_try}) {
			$self->{next_try} = $now + 1000 * $self->{retry_s};
			my $all = $drv->all_resources;
			$self->load($all) if $all;
		}
	}
	$self->tick;
	return;
}

# All resources of the bridge (GET /resource)
sub load {
	my ($self, $list) = @_;
	$self->{res} = {};
	for my $r (@{ $list || [] }) {
		next if ref $r ne 'HASH' || !defined $r->{id};
		$self->{res}{ $r->{id} } = $r;
	}
	$self->_build_names;
	$self->_publish_state($_) for sort { $a->{id} cmp $b->{id} } values %{ $self->{res} };
	$self->{loaded} = 1;
	$self->_log(6, sprintf('State: %d resources read, %d values published', scalar keys %{ $self->{res} }, scalar keys %{ $self->{last} }));
	return;
}

# Partial resources from update events
sub update {
	my ($self, $list) = @_;
	my $renamed = 0;
	for my $p (@$list) {
		next if ref $p ne 'HASH' || !defined $p->{id};
		my $r = $self->{res}{ $p->{id} };
		if (!$r) {
			# unknown resource: read everything again with the next sync
			$self->{loaded} = 0;
			next;
		}
		_merge($r, $p);
		my $type = $r->{type} // '';
		if ($type eq 'button' || $type eq 'relative_rotary') {
			$self->_publish_event($r, $p);
		} elsif ($p->{metadata} && $type =~ /^(?:device|light|room|zone)$/) {
			$renamed = 1;
		} else {
			$self->_publish_state($r);
		}
	}
	if ($renamed) {
		# a name changed in the Hue app: new topics from now on
		$self->_build_names;
		$self->_publish_state($_) for sort { $a->{id} cmp $b->{id} } values %{ $self->{res} };
	}
	return;
}

# The broker was away: what was published meanwhile is lost, and it may have
# dropped its retained values. Publishes all known states again.
sub republish {
	my ($self) = @_;
	$self->{stale} = { map { $_ => 1 } keys %{ $self->{last} } };
	$self->_publish_state($_) for sort { $a->{id} cmp $b->{id} } values %{ $self->{res} };
	return;
}

# Publishes the 0 after button and rotary pulses
sub tick {
	my ($self) = @_;
	return if !%{ $self->{resets} };
	my $now = $self->{now}->();
	for my $t (sort keys %{ $self->{resets} }) {
		next if $now < $self->{resets}{$t};
		delete $self->{resets}{$t};
		$self->_send($t, 0, 0);
	}
	return;
}

# topic -> value of everything published so far
sub published { return { %{ $_[0]{last} } }; }

# Whether values() changed since the last call
sub take_changed {
	my ($self) = @_;
	my $c = $self->{changed};
	$self->{changed} = 0;
	return $c;
}

sub _send {
	my ($self, $topic, $value, $retain) = @_;
	$self->{publish}->($topic, $value, $retain);
	$self->{last}{$topic} = $value;
	delete $self->{stale}{$topic};
	$self->{changed} = 1;
	return;
}

sub _merge {
	my ($dst, $src) = @_;
	for my $k (keys %$src) {
		if (ref $src->{$k} eq 'HASH' && ref $dst->{$k} eq 'HASH') {
			_merge($dst->{$k}, $src->{$k});
		} else {
			$dst->{$k} = $src->{$k};
		}
	}
	return;
}

# ---------------------------------------------------------------- names

sub slug {
	my ($name) = @_;
	my $s = lc($name // '');
	my %tr = ("\x{e4}" => 'ae', "\x{f6}" => 'oe', "\x{fc}" => 'ue', "\x{df}" => 'ss');
	$s =~ s/([\x{e4}\x{f6}\x{fc}\x{df}])/$tr{$1}/g;
	$s =~ s/[^a-z0-9]+/_/g;
	$s =~ s/^_+|_+$//g;
	return $s;
}

sub _build_names {
	my ($self) = @_;
	my $res = $self->{res};
	my %cand;    # kind -> [ [ name, id ] ]
	for my $r (values %$res) {
		my $type = $r->{type} // '';
		my $name = ref $r->{metadata} eq 'HASH' ? $r->{metadata}{name} : undef;
		if ($type eq 'light') {
			push @{ $cand{light} }, [ $name, $r->{id} ];
		} elsif ($type eq 'room' || $type eq 'zone') {
			push @{ $cand{group} }, [ $name, $r->{id} ];
		} elsif ($type eq 'bridge_home') {
			push @{ $cand{group} }, [ 'all', $r->{id} ];
		} elsif ($type eq 'device' && grep { $SENSOR_TYPE{ $_->{rtype} // '' } } @{ $r->{services} || [] }) {
			push @{ $cand{sensor} }, [ $name, $r->{id} ];
		}
	}
	my %names;
	for my $kind (keys %cand) {
		my %used;
		for my $c (sort { $a->[1] cmp $b->[1] } @{ $cand{$kind} }) {
			my $base = slug($c->[0]);
			$base = substr($c->[1], 0, 8) if $base eq '';
			my ($n, $i) = ($base, 1);
			$n = $base . '_' . ++$i while $used{$n};
			$used{$n} = 1;
			$names{"$kind:$c->[1]"} = $n;
		}
	}
	$self->{names} = \%names;
	return;
}

# Topic bases ("<prefix>/<kind>/<name>") a resource is published under
sub _bases {
	my ($self, $r) = @_;
	my $type  = $r->{type} // '';
	my $owner = ref $r->{owner} eq 'HASH' ? $r->{owner}{rid} // '' : '';
	my @nodes;
	if ($type eq 'light') {
		@nodes = ([ light => $r->{id} ]);
	} elsif ($type eq 'grouped_light') {
		@nodes = ([ group => $owner ]);
	} elsif ($type eq 'zigbee_connectivity' || $type eq 'zgp_connectivity') {
		# lamps: under each light of the device, sensors: under the device
		my $dev = $self->{res}{$owner} || {};
		my @lights = map { $_->{rid} } grep { ($_->{rtype} // '') eq 'light' } @{ $dev->{services} || [] };
		@nodes = @lights ? map { [ light => $_ ] } @lights : ([ sensor => $owner ]);
	} elsif ($SENSOR_TYPE{$type}) {
		@nodes = ([ sensor => $owner ]);
	}
	return map { "$self->{prefix}/$_->[0]/$self->{names}{qq{$_->[0]:$_->[1]}}" }
		grep { defined $self->{names}{"$_->[0]:$_->[1]"} } @nodes;
}

# ---------------------------------------------------------------- values

sub _num { my ($fmt, $v) = @_; return sprintf($fmt, $v) + 0; }

# [ field, value ] of the states a resource reports
sub fields {
	my ($r) = @_;
	my $type = $r->{type} // '';
	my @f;
	if ($type eq 'light' || $type eq 'grouped_light') {
		push @f, [ on => $r->{on}{on} ? 1 : 0 ] if ref $r->{on} eq 'HASH' && exists $r->{on}{on};
		push @f, [ bri => _num('%.0f', $r->{dimming}{brightness}) ]
			if ref $r->{dimming} eq 'HASH' && defined $r->{dimming}{brightness};
		return @f if $type eq 'grouped_light';
		my $ct = $r->{color_temperature};
		if (ref $ct eq 'HASH' && exists $ct->{mirek_valid}) {
			push @f, [ kelvin => $ct->{mirek_valid} && $ct->{mirek} ? int(1000000 / $ct->{mirek} + 0.5) : 0 ];
		}
		my $xy = ref $r->{color} eq 'HASH' ? $r->{color}{xy} : undef;
		push @f, [ x => _num('%.4f', $xy->{x}) ], [ y => _num('%.4f', $xy->{y}) ]
			if ref $xy eq 'HASH' && defined $xy->{x} && defined $xy->{y};
	} elsif ($type eq 'motion' || $type eq 'camera_motion') {
		my $m = $r->{motion};
		if (ref $m eq 'HASH') {
			my $v = ref $m->{motion_report} eq 'HASH' ? $m->{motion_report}{motion} : $m->{motion};
			push @f, [ motion => $v ? 1 : 0 ] if defined $v;
		}
	} elsif ($type eq 'temperature') {
		my $m = $r->{temperature};
		if (ref $m eq 'HASH') {
			my $v = ref $m->{temperature_report} eq 'HASH' ? $m->{temperature_report}{temperature} : $m->{temperature};
			push @f, [ temperature => _num('%.1f', $v) ] if defined $v;
		}
	} elsif ($type eq 'light_level') {
		my $m = $r->{light};
		if (ref $m eq 'HASH') {
			my $v = ref $m->{light_level_report} eq 'HASH' ? $m->{light_level_report}{light_level} : $m->{light_level};
			# the bridge reports 10000 * log10(lux) + 1
			push @f, [ lux => _num('%.1f', 10 ** (($v - 1) / 10000)) ] if defined $v;
		}
	} elsif ($type eq 'contact') {
		my $m = $r->{contact_report};
		push @f, [ contact => $m->{state} eq 'contact' ? 1 : 0 ] if ref $m eq 'HASH' && defined $m->{state};
	} elsif ($type eq 'tamper') {
		if (ref $r->{tamper_reports} eq 'ARRAY') {
			my $t = grep { ref $_ eq 'HASH' && ($_->{state} // '') eq 'tampered' } @{ $r->{tamper_reports} };
			push @f, [ tamper => $t ? 1 : 0 ];
		}
	} elsif ($type eq 'device_power') {
		my $m = $r->{power_state};
		if (ref $m eq 'HASH') {
			push @f, [ battery => int($m->{battery_level}) ] if defined $m->{battery_level};
			push @f, [ battery_state => $BATTERY_STATE{ $m->{battery_state} } // 0 ] if defined $m->{battery_state};
		}
	} elsif ($type eq 'zigbee_connectivity' || $type eq 'zgp_connectivity') {
		push @f, [ online => $r->{status} eq 'connected' ? 1 : 0 ] if defined $r->{status} && !ref $r->{status};
	}
	return @f;
}

sub _publish_state {
	my ($self, $r) = @_;
	my @f = fields($r) or return;
	for my $base ($self->_bases($r)) {
		for my $f (@f) {
			my $t = "$base/$f->[0]";
			next if defined $self->{last}{$t} && $self->{last}{$t} eq $f->[1] && !$self->{stale}{$t};
			$self->_send($t, $f->[1], 1);
		}
	}
	return;
}

# Button or rotary event from the partial resource of an update event
sub _publish_event {
	my ($self, $r, $p) = @_;
	my ($field, $value);
	if (($r->{type} // '') eq 'button') {
		my $b = ref $p->{button} eq 'HASH' ? $p->{button} : {};
		my $ev = ref $b->{button_report} eq 'HASH' ? $b->{button_report}{event} : $b->{last_event};
		return if !defined $ev || !$BUTTON_CODE{$ev};
		my $n = ref $r->{metadata} eq 'HASH' ? $r->{metadata}{control_id} : undef;
		($field, $value) = ('button' . ($n // ''), $BUTTON_CODE{$ev});
	} else {
		my $rr = ref $p->{relative_rotary} eq 'HASH' ? $p->{relative_rotary} : {};
		my $e = ref $rr->{rotary_report} eq 'HASH' ? $rr->{rotary_report} : $rr->{last_event};
		return if ref $e ne 'HASH' || ref $e->{rotation} ne 'HASH';
		my $steps = int($e->{rotation}{steps} // 0) or return;
		$steps = -$steps if ($e->{rotation}{direction} // '') eq 'counter_clock_wise';
		($field, $value) = ('rotary', $steps);
	}
	for my $base ($self->_bases($r)) {
		my $t = "$base/$field";
		$self->_send($t, $value, 0);
		$self->{resets}{$t} = $self->{now}->() + $self->{reset_ms};
	}
	return;
}

1;

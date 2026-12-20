package Lox2Hue::Scenes;

# Scene channels: one per room or zone. Loxone sends a number, e.g. the mood
# output (M) of a lighting controller block; the channel's table maps numbers
# to scenes of the bridge.
#   0         switches the room or zone off
#   1..99     recalls the scene mapped to that number
#   negative  ignored (Loxone: -1 user-defined mood, -3 several moods mixed)
#
# Configuration: { id, name, enabled, bridge, group, map => { number => scene id } }

use strict;
use warnings;

sub new {
	my ($class, %args) = @_;
	my $self = bless {
		controller => $args{controller},
		log        => $args{log} || sub {},
		scenes     => {},
	}, $class;
	for my $s (@{ $args{scenes} || [] }) {
		next if !defined $s->{id} || $s->{id} eq '';
		next if defined $s->{enabled} && !$s->{enabled};
		$self->{scenes}{ $s->{id} } = $s;
	}
	return $self;
}

sub _log { my $self = shift; $self->{log}->(@_); }

sub has { return $_[0]{scenes}{ $_[1] } ? 1 : 0; }

sub ids { return sort keys %{ $_[0]{scenes} }; }

# Input from Loxone; returns 1 when the channel is a scene channel
sub value {
	my ($self, $id, $value) = @_;
	my $s = $self->{scenes}{$id} or return 0;
	if (!defined $value || $value !~ /^\s*-?\d+(?:\.\d+)?\s*$/) {
		$self->_log(4, "Scene channel $id: value is not a number");
		return 1;
	}
	my $n = int($value + 0);
	if ($n < 0) {
		$self->_log(7, "Scene channel $id: $n ignored");
		return 1;
	}
	my $ctl = $self->{controller}->controller($s->{bridge});
	if (!$ctl) {
		$self->_log(4, "Scene channel $id: bridge '$s->{bridge}' is not configured");
		return 1;
	}
	if ($n == 0) {
		$ctl->group_off($s->{group});
		return 1;
	}
	my $scene = ($s->{map} || {})->{$n};
	if (!defined $scene || $scene eq '') {
		$self->_log(4, "Scene channel $id: no scene for number $n");
		return 1;
	}
	$ctl->scene($s->{group}, $scene);
	return 1;
}

1;

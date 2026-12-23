package Lox2Hue::MultiController;

# One Lox2Hue::Controller per Hue bridge behind the interface of a single
# controller, so the daemon and Lox2Hue::Wakeup need not know how many
# bridges there are. A channel id is unique across all bridges; values are
# passed to the controller of the channel's bridge.

use strict;
use warnings;

# controllers: [ [ bridge_id, controller ], ... ] in configuration order
sub new {
	my ($class, %args) = @_;
	my $self = bless {
		log         => $args{log} || sub {},
		list        => [],
		by_bridge   => {},
		by_channel  => {},
	}, $class;
	for my $pair (@{ $args{controllers} || [] }) {
		my ($bid, $ctl) = @$pair;
		push @{ $self->{list} }, $pair;
		$self->{by_bridge}{$bid} = $ctl;
		for my $ch ($ctl->channel_ids) {
			if ($self->{by_channel}{$ch}) {
				$self->{log}->(4, "Channel '$ch' is configured for more than one bridge, using the first");
				next;
			}
			$self->{by_channel}{$ch} = $ctl;
		}
	}
	return $self;
}

sub controllers { return map { $_->[1] } @{ $_[0]{list} }; }

sub bridge_ids { return map { $_->[0] } @{ $_[0]{list} }; }

sub controller { return $_[0]{by_bridge}{ $_[1] }; }

sub channel_ids {
	my ($self) = @_;
	my %seen;
	return grep { !$seen{$_}++ } map { $_->channel_ids } $self->controllers;
}

sub channel_type {
	my ($self, $id) = @_;
	my $ctl = $self->{by_channel}{$id} or return undef;
	return $ctl->channel_type($id);
}

sub value {
	my ($self, $id, $value) = @_;
	my $ctl = $self->{by_channel}{$id};
	if (!$ctl) {
		$self->{log}->(4, "Unknown or disabled channel '$id'");
		return;
	}
	return $ctl->value($id, $value);
}

# See Lox2Hue::Controller
sub channel_target {
	my ($self, $id) = @_;
	my $ctl = $self->{by_channel}{$id} or return undef;
	return $ctl->channel_target($id);
}

sub is_off {
	my ($self, $id, $value) = @_;
	my $ctl = $self->{by_channel}{$id} or return undef;
	return $ctl->is_off($id, $value);
}

# alloff switches every bridge off; one failing bridge must not stop the others
sub all_off {
	my ($self) = @_;
	for my $pair (@{ $self->{list} }) {
		eval { $pair->[1]->all_off; 1 } or $self->{log}->(3, "Bridge $pair->[0]: all off failed: $@");
	}
	return;
}

sub tick {
	my ($self) = @_;
	for my $pair (@{ $self->{list} }) {
		eval { $pair->[1]->tick; 1 } or $self->{log}->(3, "Bridge $pair->[0]: $@");
	}
	return;
}

1;

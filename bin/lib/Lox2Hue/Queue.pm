package Lox2Hue::Queue;

# Values from Loxone that still have to be sent to a bridge.
#
# While a lighting controller fades, Loxone sends values faster than a bridge
# takes commands. Sent one by one, the lamps would lag behind more and more. So
# a waiting value of a lamp or group channel gives way to a newer value of the
# same channel. What must not change is the final state:
#   - an "off" is never skipped: the off->on after it starts the power-on burst
#   - a newer value takes the place of the old one only if nothing that waits
#     behind it can affect the same lamp. Otherwise it goes to the end, and the
#     oldest value of the channel stays: without it, channels that fade at the
#     same time could push each other back forever.
#   - scene channels, light alarms and alloff are never skipped

use strict;
use warnings;

# target($channel): "light:<number>" or "group:<number>" of a lamp or group
#                   channel, undef for every other channel
# is_off($channel, $value): 1 or 0, undef if the value is not valid
sub new {
	my ($class, %args) = @_;
	return bless {
		target => $args{target},
		is_off => $args{is_off},
		log    => $args{log} || sub {},
		list   => [],
	}, $class;
}

sub waiting { return scalar @{ $_[0]{list} }; }

# Oldest entry as (channel, value), empty list if nothing is waiting
sub next {
	my ($self) = @_;
	my $e = shift @{ $self->{list} } or return;
	return @$e{qw(channel value)};
}

sub add {
	my ($self, $channel, $value) = @_;
	my $list = $self->{list};
	my $new  = { channel => $channel, value => $value, target => $self->{target}->($channel) };
	$new->{off} = $self->{is_off}->($channel, $value) if defined $new->{target};

	my @own = grep { $list->[$_]{channel} eq $channel } 0 .. $#$list;
	if (@own && _replaces($list->[ $own[-1] ], $new)) {
		my $i        = $own[-1];
		my $in_place = !grep { _same_lamp($_, $new) } @$list[ $i + 1 .. $#$list ];
		if ($in_place || @own > 1) {
			$self->{log}->(7, "Channel $channel: value $list->[$i]{value} skipped, $value is newer");
			splice @$list, $i, 1, $in_place ? $new : ();
			return if $in_place;
		}
	}
	push @$list, $new;
	return;
}

sub _replaces {
	my ($old, $new) = @_;
	return 0 if !defined $old->{off} || !defined $new->{off};
	return !$old->{off} || $new->{off};
}

# Could both affect the same lamp? Only two different lamps surely do not.
sub _same_lamp {
	my ($x, $y) = @_;
	for ($x, $y) {
		return 1 if ($_->{target} // '') !~ /^light:/;
	}
	return $x->{target} eq $y->{target};
}

1;

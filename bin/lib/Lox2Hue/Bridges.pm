package Lox2Hue::Bridges;

# Several Hue bridges in one configuration.
#
# Configuration (lox2hue.json):
#   "bridges": [ { "id": "1", "name": "OG", "driver": "huev2", "host": "...", "user": "...", "https": "1" }, ... ]
#   "channels": [ { ..., "bridge": "1" }, ... ]
# Older configurations only have a single "bridge" object; it becomes the
# bridge with the id "1". A channel without "bridge" belongs to the first
# bridge of the list.

use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(bridge_list bridge_key channel_bridge);

# List of bridges from a configuration, never empty
sub bridge_list {
	my ($cfg) = @_;
	my @list;
	if (ref $cfg->{bridges} eq 'ARRAY' && @{ $cfg->{bridges} }) {
		my %seen;
		for my $b (@{ $cfg->{bridges} }) {
			next if ref $b ne 'HASH';
			my $id = defined $b->{id} && $b->{id} ne '' ? "$b->{id}" : undef;
			next if !defined $id || $seen{$id}++;
			push @list, { %$b, id => $id };
		}
	}
	if (!@list) {
		my $b = ref $cfg->{bridge} eq 'HASH' ? $cfg->{bridge} : {};
		push @list, { name => '', %$b, id => '1' };
	}
	$_->{driver} ||= 'huev2' for @list;
	return @list;
}

# Identifies the connection settings; a changed key needs a new driver
sub bridge_key {
	my ($b) = @_;
	return join '|', map { $_ // '' } @$b{qw(driver host user https)};
}

# Bridge id of a channel
sub channel_bridge {
	my ($ch, $default) = @_;
	return defined $ch->{bridge} && $ch->{bridge} ne '' ? "$ch->{bridge}" : $default;
}

1;

package Lox2Hue::Text;

# Umlauts and other special characters in names (bridges, channels, rooms).
#
# LoxBerry::JSON reads and writes the configuration file byte by byte, while
# JSON from the browser and from the bridge arrives as text. Without converting,
# "Küche" is saved as Latin-1 and reaches the browser as "K?che".

use strict;
use warnings;
use Exporter 'import';
use JSON;

our @EXPORT_OK = qw(from_config to_config);

# Data read by LoxBerry::JSON -> text. Files saved by version 0.4.1 or older are
# Latin-1; they are not valid UTF-8 and already correct as they are.
sub from_config {
	my ($data) = @_;
	return eval { decode_json(JSON->new->encode($data)) } || $data;
}

# Text -> data to be written by LoxBerry::JSON as UTF-8
sub to_config {
	my ($data) = @_;
	return from_json(encode_json($data));
}

1;

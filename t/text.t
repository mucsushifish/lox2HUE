#!/usr/bin/perl
use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../bin/lib";
use Test::More;
use JSON;
use Lox2Hue::Text qw(from_config to_config);

# What LoxBerry::JSON does: encode/decode without UTF-8, file handle without a layer
sub file_of { my $s = JSON->new->canonical->encode($_[0]); utf8::downgrade($s); return $s; }
sub read_of { return from_json($_[0]); }

for my $name ('Kitchen', 'Küche', 'Küche ✨', 'Außen – Süd') {
	my $data = { channels => [ { id => '1', name => $name } ] };
	my $file = file_of(to_config($data));
	is_deeply(decode_json($file), $data, 'file is UTF-8') or diag($file);
	is_deeply(from_config(read_of($file)), $data, 'read again');
	is(file_of(to_config(from_config(read_of($file)))), $file, 'saving again changes nothing');
}

# Files written by 0.4.1 are Latin-1
my $old = { name => 'Küche' };
is_deeply(from_config(read_of(file_of($old))), $old, 'Latin-1 file');

is_deeply(from_config({}), {}, 'empty configuration');
like(file_of(to_config({ target_id => '12' })), qr/"12"/, 'numbers stay strings');

binmode Test::More->builder->$_, ':utf8' for qw(output failure_output);
done_testing();

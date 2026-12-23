#!/usr/bin/perl
# Outdated values are skipped while a bridge is busy, the final state stays

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../bin/lib";
use Test::More;
use Lox2Hue::Queue;

# lamps 1-3 (channel 1b is lamp 1 as well), groups g (lamps 1, 2) and h (2, 3)
my %target = (1 => 'light:1', '1b' => 'light:1', 2 => 'light:2', 3 => 'light:3', g => 'group:1', h => 'group:2');
sub queue {
	return Lox2Hue::Queue->new(
		target => sub { $target{ $_[0] } },
		is_off => sub { $_[1] !~ /^\d+$/ ? undef : $_[1] == 0 ? 1 : 0 },
	);
}
sub rest { my $q = shift; my @r; while ($q->waiting) { push @r, join '=', $q->next } return "@r" }
sub after { my $q = queue(); $q->add(split /=/) for split ' ', $_[0]; return rest($q) }

is(after('1=10 1=20 1=30'),           '1=30',             'only the newest value of a lamp');
is(after('1=10 2=10 3=10 1=20 2=20'), '1=20 2=20 3=10',   'each lamp keeps its turn');
is(after('1=30 1=20 1=0'),            '1=0',              'fading down to off');
is(after('1=0 1=10 1=20'),            '1=0 1=20',         'off is not skipped before on (power-on burst)');
is(after('1=0 1=0 1=0'),              '1=0',              'repeated off');
is(after('g=10 g=20 g=30'),           'g=30',             'group');
is(after('1=10 g=0 1=20 1=30'),       '1=10 g=0 1=30',    'value after a group command stays after it');
is(after('1=10 1b=0 1=20 1=30'),      '1=10 1b=0 1=30',   'two channels of the same lamp');
is(after('1=10 alloff=1 1=20 1=30'),  '1=10 alloff=1 1=30', 'alloff');
is(after('g=10 h=10 g=20 h=20 g=30 h=30'), 'g=10 h=10 g=30 h=30', 'two rooms fading: first and newest value');
is(after('s1=1 s1=2 alloff=1 alloff=1'), 's1=1 s1=2 alloff=1 alloff=1', 'scenes, light alarms and alloff are never skipped');
is(after('1=10 1=abc 1=20 1=30'),     '1=10 1=abc 1=30',  'invalid value is passed on');

my $q = queue();
is_deeply([ $q->next ], [], 'nothing waiting');
is($q->waiting, 0, 'empty');

# Several channels fading at the same time while the bridge takes one command
# per $busy values: every channel must get its share, not only some of them
$target{"l$_"} = "light:1$_" for 1 .. 8;
$target{"r$_"} = "group:1$_" for 1 .. 8;
for my $kind ([ l => 'lamps', 1 ], [ r => 'rooms', 2 ]) {
	my ($prefix, $label, $max) = @$kind;
	for my $busy (2 .. 8) {
		my $fq = queue();
		my ($n, %served) = (0);
		for my $step (1 .. 200) {
			for my $c (map { "$prefix$_" } 1 .. 8) {
				$fq->add($c, $step);
				next if ++$n % $busy;
				my ($s) = $fq->next;
				$served{$s}++;
			}
		}
		my ($least) = sort { $a <=> $b } map { $served{"$prefix$_"} // 0 } 1 .. 8;
		cmp_ok($least, '>=', int(0.8 * 200 / $busy), "8 $label, one command per $busy values: all served about equally");
		cmp_ok($fq->waiting, '<=', 8 * $max, '... and the queue does not grow');
	}
}

# Random input, processed at random times: same final state as without skipping
my %lamps = (1 => [1], '1b' => [1], 2 => [2], 3 => [3], g => [ 1, 2 ], h => [ 2, 3 ], alloff => [ 1 .. 3 ], s1 => [ 1, 2 ]);
my @channels = sort keys %lamps;
srand(20261223);
my ($bad, $in, $out) = (0, 0, 0);
for my $run (1 .. 3000) {
	my $rq = queue();
	my (%direct, %queued);
	my $apply = sub { my ($st, $c, $v) = @_; $st->{$_} = $c eq 'alloff' ? 0 : "$v" for @{ $lamps{$c} } };
	for (1 .. 5 + int rand 40) {
		my $c = $channels[ rand @channels ];
		my $v = rand() < 0.25 ? 0 : 1 + int rand 100;
		$apply->(\%direct, $c, $v);
		$rq->add($c, $v);
		$in++;
		while ($rq->waiting && rand() < 0.3) { $apply->(\%queued, $rq->next); $out++ }
	}
	while ($rq->waiting) { $apply->(\%queued, $rq->next); $out++ }
	$bad++ if join(',', map { $direct{$_} // '-' } 1 .. 3) ne join(',', map { $queued{$_} // '-' } 1 .. 3);
}
is($bad, 0, "3000 random sequences end in the same state ($out of $in values sent)");

done_testing;

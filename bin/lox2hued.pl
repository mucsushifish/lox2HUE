#!/usr/bin/perl

# lox2hue daemon
#
# Subscribes to <topic>/<channel> on the LoxBerry MQTT broker. Loxone sends the
# raw value of a virtual output there, e.g. via UDP to the MQTT Gateway:
#   lox2hue/1 37042011
# <topic>/alloff with a value other than 0 switches all lights off.
# Wake-up channels (light alarm) are handled by Lox2Hue::Wakeup, scene
# channels of rooms and zones by Lox2Hue::Scenes.
# What the bridges report (lamps, rooms, sensors, buttons) is published to
# <topic>/state/<bridge>/... by Lox2Hue::State (API v2 only).
# The daemon converts the value and sends it to the bridge (see Lox2Hue::*).
# Values wait in Lox2Hue::Queue, which skips outdated ones while a bridge is busy.
# Several bridges: one controller and driver per bridge, each channel names
# its bridge (see Lox2Hue::Bridges, Lox2Hue::MultiController).

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";
use Time::HiRes qw(sleep);
use LoxBerry::System;
use LoxBerry::IO;
use LoxBerry::Log;
use LoxBerry::JSON;
use Lox2Hue::Controller;
use Lox2Hue::MultiController;
use Lox2Hue::Bridges qw(bridge_list bridge_key channel_bridge);
use Lox2Hue::Queue;
use Lox2Hue::Wakeup;
use Lox2Hue::Scenes;
use Lox2Hue::State;
use JSON;
use Lox2Hue::Driver::HueV1;
use Lox2Hue::Driver::HueV2;

my $cfgfile = "$lbpconfigdir/lox2hue.json";
# Read by the MQTT Gateway of LoxBerry: topics it forwards to the Miniserver
my $subsfile = "$lbpconfigdir/mqtt_subscriptions.cfg";
# Overview of the published values for the web page (RAM disk)
my $statefile = '/dev/shm/lox2hue_state.json';
my $running = 1;

# One log session per day: each session is a new entry in LoxBerry's log
# database, so the log page lists the daemon again even if that database
# lost its entries, and a debug log does not grow without limit.
my $log;
my $log_day;
sub start_log {
	my ($title) = @_;
	if ($log) {
		LOGEND('Continued in a new log file');
		undef $log;
	}
	$log = LoxBerry::Log->new(
		name    => 'daemon',
		package => $lbpplugindir,
		addtime => 1,
		stderr  => 1,
	);
	$log->default;
	LOGSTART($title);
	$log_day = (localtime)[7];
}
start_log('lox2hue daemon started');

# Severity numbers as used by LoxBerry::Log
my %logfn = (3 => \&LOGERR, 4 => \&LOGWARN, 6 => \&LOGINF, 7 => \&LOGDEB);
sub logmsg {
	my ($sev, $msg) = @_;
	($logfn{$sev} || \&LOGINF)->($msg);
}

$SIG{TERM} = $SIG{INT} = sub { $running = 0; };

my ($cfg, $cfg_mtime) = load_config();
my $controller = build_controller($cfg);
my $wakeup = build_wakeup($cfg, $controller);
my $scenes = build_scenes($cfg, $controller);
my $topic = $cfg->{mqtt}{topic} || 'lox2hue';

my $mqtt = LoxBerry::IO::mqtt_connect();
if (!$mqtt) {
	LOGCRIT('Could not connect to the MQTT broker, exiting');
	LOGEND();
	exit 1;
}
$mqtt->subscribe("$topic/+", \&on_message);
LOGOK("Subscribed to $topic/+");
my %states = build_states($cfg, $controller);
my $last_state_file = 0;

my $last_cfg_check = 0;
my $last_log_check = time();
my $queue = Lox2Hue::Queue->new(
	# scene channels and light alarms come first, as in handle_value()
	target => sub { $scenes->has($_[0]) || $wakeup->has($_[0]) ? undef : $controller->channel_target($_[0]) },
	is_off => sub { $controller->is_off(@_) },
	log    => \&logmsg,
);
while ($running) {
	# One value per round: sending takes a while, and meanwhile newer values may
	# have arrived, which tick() then adds to the queue
	handle_value($queue->next) if $queue->waiting;
	my $connected = eval { $mqtt->tick($queue->waiting ? 0 : 0.05) };
	LOGERR("MQTT: $@") if $@;
	sleep(0.05) if !$connected;

	eval { $wakeup->tick; 1 }     or LOGERR("Wake-up: $@");
	eval { $controller->tick; 1 } or LOGERR("Controller: $@");
	for my $bid (sort keys %states) {
		my $ctl = $controller->controller($bid) or next;
		eval { $states{$bid}->sync($ctl->{driver}); 1 } or LOGERR("State of bridge $bid: $@");
	}
	write_state_file() if time() - $last_state_file >= 5;

	# Reload when the web UI saved a new configuration
	if (time() - $last_cfg_check >= 2) {
		$last_cfg_check = time();
		start_log('lox2hue daemon running, new day') if (localtime)[7] != $log_day;
		check_log_entry() if time() - $last_log_check >= 3600;
		my $mtime = (stat $cfgfile)[9] // 0;
		if ($mtime != $cfg_mtime) {
			LOGINF('Configuration changed, reloading');
			($cfg, $cfg_mtime) = load_config();
			$controller = build_controller($cfg, $controller);
			$wakeup = build_wakeup($cfg, $controller, $wakeup);
			$scenes = build_scenes($cfg, $controller);
			my $new_topic = $cfg->{mqtt}{topic} || 'lox2hue';
			if ($new_topic ne $topic) {
				$mqtt->unsubscribe("$topic/+");
				$topic = $new_topic;
				$mqtt->subscribe("$topic/+", \&on_message);
				LOGOK("Subscribed to $topic/+");
			}
			%states = build_states($cfg, $controller);
		}
	}
}

LOGINF('Stopping');
eval { $mqtt->disconnect };
LOGEND('lox2hue daemon stopped');
exit 0;

sub on_message {
	my ($t, $payload) = @_;
	my ($channel) = $t =~ m{/([^/]+)$};
	return if !defined $channel;
	$payload = '' if !defined $payload;
	$payload =~ s/^\s+|\s+$//g;
	LOGDEB("MQTT $t = $payload");
	$queue->add($channel, $payload);
	return;
}

sub handle_value {
	my ($channel, $payload) = @_;
	eval {
		if ($channel eq 'alloff') {
			if ($payload ne '' && $payload != 0) {
				$wakeup->stop_all;
				$controller->all_off;
			}
		} elsif ($scenes->value($channel, $payload)) {
			# scene channel, done
		} elsif (!$wakeup->value($channel, $payload)) {
			$wakeup->channel_used($channel);
			$controller->value($channel, $payload);
		}
		1;
	} or LOGERR("Channel $channel: $@");
}

# LoxBerry deletes and recreates its log database when it is corrupted, and
# removes entries whose file is gone. The log page then no longer lists the
# daemon, so it starts a new session when its entry has disappeared.
sub check_log_entry {
	$last_log_check = time();
	my @logs = eval { LoxBerry::Log::get_logs($lbpplugindir, 'daemon') };
	# an exception or a single undef means the database could not be read
	return if $@ || (@logs == 1 && !defined $logs[0]);
	start_log('lox2hue daemon running, log entry was missing') if !@logs;
	return;
}

sub load_config {
	my $mtime = (stat $cfgfile)[9] // 0;
	my $c = eval { LoxBerry::JSON->new->open(filename => $cfgfile, readonly => 1) };
	if (!$c) {
		LOGERR("Could not read $cfgfile");
		$c = {};
	}
	return ($c, $mtime);
}

sub build_driver {
	my ($b, $log) = @_;
	my $driver = $b->{driver} || 'huev2';
	$log->(4, 'No bridge address or API user configured') if !$b->{host} || !$b->{user};
	if ($driver eq 'huev1') {
		$log->(6, 'Driver: Hue API v1');
		return Lox2Hue::Driver::HueV1->new(
			host  => $b->{host} || '',
			user  => $b->{user} || '',
			https => is_enabled($b->{https}),
			log   => $log,
		);
	}
	$log->(3, "Unknown driver '$driver', using huev2") if $driver ne 'huev2';
	$log->(6, 'Driver: Hue API v2 with event stream');
	return Lox2Hue::Driver::HueV2->new(
		host => $b->{host} || '',
		user => $b->{user} || '',
		log  => $log,
	);
}

# One controller per bridge, combined in a Lox2Hue::MultiController. On a
# reload, drivers with unchanged connection settings and the lamp states of
# each bridge are kept.
sub build_controller {
	my ($c, $old) = @_;
	my $t = $c->{timing} || {};
	my %opts;
	for my $k (qw(transition_ms dimmer_min dimmer_max watch_step_ms watch_settle_ms watch_max_fixes off_repeat_ms)) {
		$opts{$k} = $t->{$k} + 0 if defined $t->{$k} && $t->{$k} =~ /^\d+$/;
	}
	for my $k (qw(enable_burst enable_watch watch_cut_lamps)) {
		$opts{$k} = is_enabled($t->{$k}) ? 1 : 0 if defined $t->{$k};
	}
	if (defined $t->{burst_ms}) {
		my @steps = grep { /^\d+$/ } split /\s*,\s*/, $t->{burst_ms};
		$opts{burst_ms} = \@steps if @steps;
	}

	my @bridges = bridge_list($c);
	my $multi = @bridges > 1;
	my %known = map { $_->{id} => 1 } @bridges;
	my %channels_of;
	for my $ch (@{ $c->{channels} || [] }) {
		my %copy = %$ch;
		$copy{enabled} = is_enabled($copy{enabled}) ? 1 : 0;
		my $bid = channel_bridge(\%copy, $bridges[0]{id});
		if (!$known{$bid}) {
			LOGWARN("Channel '" . ($copy{id} // '') . "': bridge '$bid' is not configured, channel ignored");
			next;
		}
		push @{ $channels_of{$bid} }, \%copy;
	}

	my @pairs;
	for my $b (@bridges) {
		my $bid  = $b->{id};
		my $name = $b->{name} ? "$bid ($b->{name})" : $bid;
		my $log  = $multi ? sub { logmsg($_[0], "[Bridge $name] $_[1]") } : \&logmsg;
		my $key  = bridge_key($b);
		my $prev = $old ? $old->controller($bid) : undef;
		my $driver = $prev && $prev->{bridge_key} eq $key ? $prev->{driver} : build_driver($b, $log);
		my $ctl = Lox2Hue::Controller->new(
			driver   => $driver,
			log      => $log,
			options  => \%opts,
			slots    => $prev ? $prev->{slots} : undef,
			channels => $channels_of{$bid} || [],
			# a scene or room off from Loxone takes over from a running light alarm
			on_group => sub { $wakeup->channel_used($_) for @_ },
		);
		$ctl->{bridge_key} = $key;
		$log->(6, scalar($ctl->channel_ids) . ' channel(s) active') if $multi;
		push @pairs, [ $bid, $ctl ];
	}
	my $all = Lox2Hue::MultiController->new(controllers => \@pairs, log => \&logmsg);
	LOGINF(scalar(@bridges) . ' bridge(s), ' . scalar($all->channel_ids) . ' channel(s) active');
	return $all;
}

sub build_wakeup {
	my ($c, $ctl, $old) = @_;
	my @list = @{ $c->{wakeups} || [] };
	$_->{enabled} = is_enabled($_->{enabled}) ? 1 : 0 for @list;
	my $w = Lox2Hue::Wakeup->new(
		controller => $ctl,
		log        => \&logmsg,
		wakeups    => \@list,
		running    => $old ? $old->running : undef,
	);
	LOGINF(scalar(grep { $_->{enabled} } @list) . ' wake-up channel(s) active') if @list;
	return $w;
}

sub build_scenes {
	my ($c, $ctl) = @_;
	my $first = (bridge_list($c))[0]{id};
	my @list;
	for my $s (@{ $c->{scenes} || [] }) {
		my %copy = %$s;
		$copy{enabled} = is_enabled($copy{enabled}) ? 1 : 0;
		$copy{bridge}  = channel_bridge(\%copy, $first);
		push @list, \%copy;
	}
	my $sc = Lox2Hue::Scenes->new(controller => $ctl, log => \&logmsg, scenes => \@list);
	LOGINF(scalar($sc->ids) . ' scene channel(s) active') if @list;
	return $sc;
}

# One Lox2Hue::State per bridge with API v2, when publishing is enabled
# (default). Also tells the MQTT Gateway to forward <topic>/state/#.
sub build_states {
	my ($c, $ctl) = @_;
	my $enabled = !defined $c->{mqtt}{publish_state} || is_enabled($c->{mqtt}{publish_state});
	write_subscriptions($enabled ? "$topic/state/#\n" : '');
	unlink $statefile if !$enabled;
	return () if !$enabled;
	my %st;
	for my $bid ($ctl->bridge_ids) {
		my $drv = $ctl->controller($bid)->{driver};
		next if !$drv->can('take_events');
		$st{$bid} = Lox2Hue::State->new(
			prefix  => "$topic/state/$bid",
			log     => sub { logmsg($_[0], "[Bridge $bid] $_[1]") },
			publish => sub {
				my ($t, $v, $retain) = @_;
				LOGDEB("MQTT out $t = $v");
				$retain ? $mqtt->retain($t, $v) : $mqtt->publish($t, $v);
			},
		);
	}
	LOGINF('Publishing bridge states to ' . "$topic/state/<bridge>/..." . ' for ' . scalar(keys %st) . ' bridge(s)') if %st;
	return %st;
}

sub write_subscriptions {
	my ($content) = @_;
	my $old = -e $subsfile ? LoxBerry::System::read_file($subsfile) // '' : undef;
	return if defined $old && $old eq $content;
	if (open(my $fh, '>', $subsfile)) {
		print $fh $content;
		close $fh;
		LOGINF("MQTT Gateway subscription file written: " . ($content eq '' ? 'empty' : $content =~ s/\n//r));
	} else {
		LOGWARN("Cannot write $subsfile: $!");
	}
	return;
}

sub write_state_file {
	$last_state_file = time();
	my $changed = 0;
	$changed ||= $_->take_changed for values %states;
	return if !$changed || !%states;
	my %all = map { $_ => $states{$_}->published } keys %states;
	my $tmp = "$statefile.tmp";
	if (open(my $fh, '>', $tmp)) {
		print $fh JSON->new->canonical->encode({ time => time(), bridges => \%all });
		close $fh;
		rename $tmp, $statefile;
	}
	return;
}

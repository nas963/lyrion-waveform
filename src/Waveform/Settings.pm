package Plugins::Waveform::Settings;

# Settings: background library scan (on/off), number of tracks at the same time, status,
# delete all waveforms, failed tracks.

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

my $prefs = preferences('plugin.waveform');

sub name { return Slim::Web::HTTP::CSRF->protectName('PLUGIN_WAVEFORM') }

sub page { return Slim::Web::HTTP::CSRF->protectURI('plugins/Waveform/settings/basic.html') }

use constant FAIL_LIST => 100;    # failed tracks shown on the settings page

# file:///a/b%20c.flac#10-20 -> /a/b c.flac (part 10-20 s)
sub _path {
	my ($u) = @_;
	my $part = $u =~ s/#([\d.]+)-([\d.]*)\z// ? sprintf(' (%s-%s s)', $1, $2) : '';
	(my $p = $u) =~ s{^file://}{};
	$p =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge;
	utf8::decode($p);
	return $p . $part;
}

# error text from sox or a decoder: UTF-8 bytes (file names), shown as text
sub _text {
	my ($t) = @_;
	return $t unless defined $t && !utf8::is_utf8($t);
	my $c = $t;
	return utf8::decode($c) ? $c : $t;
}

sub prefs { return ($prefs, 'scan', 'jobs') }

sub handler {
	my ($class, $client, $params, @rest) = @_;

	if ($params->{saveSettings}) {
		$params->{pref_scan} = $params->{pref_scan} ? 1 : 0;
		my $j = $params->{pref_jobs} // 0;
		$params->{pref_jobs} = $j =~ /^\d+\z/ && $j <= 16 ? $j + 0 : 0;
		Plugins::Waveform::Plugin::set_scan($params->{pref_scan});
		Plugins::Waveform::Plugin::clear_all() if $params->{clearAll};
		Plugins::Waveform::Plugin::retry_failed() if $params->{retryFailed} && !$params->{clearAll};
	}

	# after saving (SUPER::handler writes the prefs) the new number of jobs applies
	my $body = $class->SUPER::handler($client, $params, @rest);
	Plugins::Waveform::Plugin::set_jobs() if $params->{saveSettings};
	return $body;
}

sub beforeRender {
	my ($class, $params) = @_;
	my $st = Plugins::Waveform::Plugin::status();
	$st->{running_paths} = [ map { _path($_) } grep { m{^file://} } @{ $st->{running_all} || [] } ];
	if ($st->{failed}) {
		$st->{failures} = [ map { +{ path => _path($_->{url}), error => _text($_->{error}) } }
			@{ Plugins::Waveform::Plugin::failures(FAIL_LIST) } ];
	}
	$st->{percent} = $st->{total} ? sprintf('%.1f', 100 * ($st->{done} + $st->{failed}) / $st->{total}) : 0;
	$st->{dr_percent} = $st->{total} ? sprintf('%.1f', 100 * ($st->{dr_done} + $st->{failed}) / $st->{total}) : 0;
	my $cores = $st->{cores} || 1;
	$params->{jobOptions} = [ map { { value => $_, cores => $_ } } 1 .. ($cores > 16 ? 16 : $cores) ];
	$params->{autoJobs} = $cores > 1 ? int($cores / 2) : 1;
	$params->{waveStatus} = $st;

	return;
}

1;

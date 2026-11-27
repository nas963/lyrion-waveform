package Plugins::Waveform::Settings;

# Podesavanja: skeniranje biblioteke u pozadini (ukljuceno/iskljuceno), broj istovremenih poslova, stanje,
# brisanje svih talasa.

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

my $prefs = preferences('plugin.waveform');

sub name { return Slim::Web::HTTP::CSRF->protectName('PLUGIN_WAVEFORM') }

sub page { return Slim::Web::HTTP::CSRF->protectURI('plugins/Waveform/settings/basic.html') }

sub prefs { return ($prefs, 'scan', 'jobs') }

sub handler {
	my ($class, $client, $params, @rest) = @_;

	if ($params->{saveSettings}) {
		$params->{pref_scan} = $params->{pref_scan} ? 1 : 0;
		my $j = $params->{pref_jobs} // 0;
		$params->{pref_jobs} = $j =~ /^\d+\z/ && $j <= 16 ? $j + 0 : 0;
		Plugins::Waveform::Plugin::set_scan($params->{pref_scan});
		Plugins::Waveform::Plugin::clear_all() if $params->{clearAll};
	}

	# posle cuvanja (SUPER::handler upisuje prefs) vazi novi broj poslova
	my $body = $class->SUPER::handler($client, $params, @rest);
	Plugins::Waveform::Plugin::set_jobs() if $params->{saveSettings};
	return $body;
}

sub beforeRender {
	my ($class, $params) = @_;
	my $st = Plugins::Waveform::Plugin::status();
	my @paths;
	for my $u (@{ $st->{running_all} || [] }) {
		next unless $u =~ m{^file://};
		(my $p = $u) =~ s{^file://}{};
		$p =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge;
		utf8::decode($p);
		push @paths, $p;
	}
	$st->{running_paths} = \@paths;
	$st->{percent} = $st->{total} ? sprintf('%.1f', 100 * ($st->{done} + $st->{failed}) / $st->{total}) : 0;
	$st->{dr_percent} = $st->{total} ? sprintf('%.1f', 100 * ($st->{dr_done} + $st->{failed}) / $st->{total}) : 0;
	my $cores = $st->{cores} || 1;
	$params->{jobOptions} = [ map { { value => $_, cores => $_ } } 1 .. ($cores > 16 ? 16 : $cores) ];
	$params->{autoJobs} = $cores > 1 ? int($cores / 2) : 1;
	$params->{waveStatus} = $st;

	return;
}

1;

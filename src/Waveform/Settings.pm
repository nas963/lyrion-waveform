package Plugins::Waveform::Settings;

# Podesavanja: skeniranje biblioteke u pozadini (ukljuceno/iskljuceno), stanje, brisanje svih talasa.

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

my $prefs = preferences('plugin.waveform');

sub name { return Slim::Web::HTTP::CSRF->protectName('PLUGIN_WAVEFORM') }

sub page { return Slim::Web::HTTP::CSRF->protectURI('plugins/Waveform/settings/basic.html') }

sub prefs { return ($prefs, 'scan') }

sub handler {
	my ($class, $client, $params, @rest) = @_;

	if ($params->{saveSettings}) {
		$params->{pref_scan} = $params->{pref_scan} ? 1 : 0;
		Plugins::Waveform::Plugin::set_scan($params->{pref_scan});
		Plugins::Waveform::Plugin::clear_all() if $params->{clearAll};
	}

	my $st = Plugins::Waveform::Plugin::status();
	if (defined $st->{running} && $st->{running} =~ m{^file://}) {
		my $p = $st->{running};
		$p =~ s{^file://}{};
		$p =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge;
		utf8::decode($p);
		$st->{running_path} = $p;
	}
	$st->{percent} = $st->{total} ? sprintf('%.1f', 100 * ($st->{done} + $st->{failed}) / $st->{total}) : 0;
	$params->{waveStatus} = $st;

	return $class->SUPER::handler($client, $params, @rest);
}

1;

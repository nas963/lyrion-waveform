use strict;
use warnings;
use Test::More;
use File::Temp ();
use File::Spec ();

# pravi sox | Wave::main, ako ima sox-a (LMS-ov ili sistemski)
my ($sox) = grep { -x } ($ENV{SOX} // ()), '/usr/share/squeezeboxserver/Bin/x86_64-linux/sox', '/usr/bin/sox';
plan skip_all => 'nema sox' unless $sox;
use_ok('Plugins::Waveform::Command');

my $d = File::Temp::tempdir(CLEANUP => 1);
# 44.1k stereo 16-bit WAV, 3 s sinusa pa 3 s tisine
my $raw = pack('s<*', map { my $v = int(10000 * sin($_ / 20)); ($v, $v) } 1 .. 44100 * 3) . pack('s<*', (0) x (2 * 44100 * 3));
open my $fh, '>:raw', "$d/t.wav" or die;
print {$fh} 'RIFF', pack('V', 36 + length $raw), 'WAVE', 'fmt ', pack('VvvVVvv', 16, 1, 2, 44100, 44100 * 4, 4, 16),
	'data', pack('V', length $raw), $raw;
close $fh;

my $lib = $INC{'Plugins/Waveform/Command.pm'};
$lib =~ s{/Plugins/Waveform/Command\.pm\z}{};
for my $case ([ 'ceo fajl', "file://$d/t.wav", 0 ], [ 'cue deo 1-4 s', "file://$d/t.wav#1-4", 1 ]) {
	my ($name, $url, $cue) = @$case;
	my $it = Plugins::Waveform::Command::item(url => $url) or die;
	my $out = "$d/o.json";
	unlink $out;
	my $cmd = Plugins::Waveform::Command::build(item => $it, out => $out, sox => $sox, perl => $^X, root => File::Spec->rel2abs($lib));
	is system('/bin/bash', '-c', $cmd), 0, "$name: komanda";
	my $w = Plugins::Waveform::Wave::read_file($out);
	ok $w, "$name: talas" or next;
	my $loud  = grep { $_ > 250 } @{ $w->{peak} };
	my $quiet = grep { $_ < 5 } @{ $w->{peak} };
	# 6 s = ~65 blokova od 1024 uzoraka na 11025 Hz: kratka pesma ima tacku po bloku
	if (!$cue) {
		cmp_ok abs($w->{points} - 65), '<=', 1, "$name: tacka po bloku";
		cmp_ok abs($loud / $w->{points} - .5), '<', .03, "$name: prva polovina glasna";
		cmp_ok abs($quiet / $w->{points} - .5), '<', .03, "$name: druga tiha";
	}
	else {
		cmp_ok abs($loud / $w->{points} - 2 / 3), '<', .03, "$name: 2 s zvuka od 3";
	}
}

done_testing;

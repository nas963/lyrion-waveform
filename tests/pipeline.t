use strict;
use warnings;
use Test::More;
use File::Temp ();
use File::Spec ();

# real sox | Wave::main, when sox is there (the LMS one or the system one)
my ($sox) = grep { -x } ($ENV{SOX} // ()), '/usr/share/squeezeboxserver/Bin/x86_64-linux/sox', '/usr/bin/sox';
plan skip_all => 'no sox' unless $sox;
use_ok('Plugins::Waveform::Command');
use Plugins::Waveform::DR;
my ($py) = grep { -x $_ && system("$_ -c 'import numpy' 2>/dev/null") == 0 } '/usr/bin/python3';

my $d = File::Temp::tempdir(CLEANUP => 1);
# 44.1k stereo 16-bit WAV, 6 s of sine then 3 s of silence (DR: two sine blocks and a quiet one)
my $raw = pack('s<*', map { my $v = int(10000 * sin($_ / 20)); ($v, $v) } 1 .. 44100 * 6) . pack('s<*', (0) x (2 * 44100 * 3));
open my $fh, '>:raw', "$d/t.wav" or die;
print {$fh} 'RIFF', pack('V', 36 + length $raw), 'WAVE', 'fmt ', pack('VvvVVvv', 16, 1, 2, 44100, 44100 * 4, 4, 16),
	'data', pack('V', length $raw), $raw;
close $fh;

my $lib = $INC{'Plugins/Waveform/Command.pm'};
$lib =~ s{/Plugins/Waveform/Command\.pm\z}{};
for my $case ([ 'whole file', "file://$d/t.wav", 0 ], [ 'cue part 1-4 s', "file://$d/t.wav#1-4", 1 ]) {
	my ($name, $url, $cue) = @$case;
	my $it = Plugins::Waveform::Command::item(url => $url) or die;
	my $out = "$d/o.json";
	unlink $out;
	unlink "$out.dr";
	my $cmd = Plugins::Waveform::Command::build(item => $it, out => $out, sox => $sox, perl => $^X, root => File::Spec->rel2abs($lib));
	is system('/bin/sh', '-c', $cmd), 0, "$name: command";
	my $w = Plugins::Waveform::Wave::read_file($out);
	ok $w, "$name: waveform" or next;
	# sine 10000/32768 (-10.3 dBFS): DR ~0 (sine peak = RMS * sqrt 2)
	my $dr = Plugins::Waveform::DR::read_file("$out.dr");
	ok $dr && abs($dr->{dr}) < 0.3, "$name: sine DR ~0" . ($dr ? " ($dr->{dr})" : '');
	ok $dr && abs($dr->{peak} + 10.31) < 0.05, "$name: peak -10.3 dBFS" . ($dr ? " ($dr->{peak})" : '');
	if ($py && !$cue) {
		unlink "$out.dr";
		my $c2 = Plugins::Waveform::Command::build(item => $it, out => $out, sox => $sox, perl => $^X, root => File::Spec->rel2abs($lib), python => $py);
		is system('/bin/sh', '-c', $c2), 0, "$name: command with numpy";
		my $d2 = Plugins::Waveform::DR::read_file("$out.dr");
		ok $d2 && abs($d2->{dr} - $dr->{dr}) < 0.05, "$name: numpy = perl" . ($d2 ? " ($d2->{dr})" : '');
	}
	my $loud  = grep { $_ > 250 } @{ $w->{peak} };
	my $quiet = grep { $_ < 5 } @{ $w->{peak} };
	# 9 s = ~97 blocks of 1024 samples at 11025 Hz: a short track has a point per block
	if (!$cue) {
		cmp_ok abs($w->{points} - 97), '<=', 1, "$name: a point per block";
		cmp_ok abs($loud / $w->{points} - 2 / 3), '<', .03, "$name: the first two thirds loud";
		cmp_ok abs($quiet / $w->{points} - 1 / 3), '<', .03, "$name: the last third quiet";
	}
	else {
		cmp_ok abs($loud / $w->{points} - 1), '<', .03, "$name: 3 s of audio";
	}
}

done_testing;

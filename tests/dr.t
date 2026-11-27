use strict;
use warnings;
use Test::More;
use File::Temp ();
use File::Spec ();

use_ok('Plugins::Waveform::DR');
my $D = 'Plugins::Waveform::DR';
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $RATE = 8000;
my $B = $RATE * 3;

# WAV, stereo 16-bit; @frames = ([L, R], ...)
sub wav {
	my ($pcm, %o) = @_;
	my $fmt = pack 'vvVVvv', 1, 2, $o{rate} // $RATE, ($o{rate} // $RATE) * 4, 4, 16;
	# kao sox na cevi: duzine nisu tacne
	return 'RIFF' . pack('V', 0xFFFFFFFF) . 'WAVE' . 'LIST' . pack('V', 3) . "abc\0" . 'fmt ' . pack('V', 16) . $fmt
		. 'data' . pack('V', 0xFFFFFFFF) . $pcm;
}

# blok sinusa amplitude $a (L) i $a * $rk (R); $spike: jedan uzorak te vrednosti u bloku
sub block {
	my ($a, %o) = @_;
	my $rk = $o{rk} // 1;
	my @s;
	for my $i (0 .. $B - 1) {
		my $v = $a * sin(2 * 3.14159265358979 * 100 * $i / $RATE);
		my ($l, $r) = (int($v * 32767), int($v * $rk * 32767));
		($l, $r) = (int($o{spike} * 32767), int($o{spike} * 32767)) if $o{spike} && $i == 1000;
		push @s, $l, $r;
	}
	return pack 's<*', @s;
}

sub run_perl {
	my ($in) = @_;
	open my $i, '<', \$in or die;
	my $outbuf = '';
	open my $o, '>', \$outbuf or die;
	my $r = $D->can('filter')->($i, $o, "$tmp/p.dr");
	close $o;
	return ($r, $outbuf);
}

# 10 blokova sinusa 0.5, dva bloka sa vrhom 1.0: drugi vrh 1.0, RMS glasnih (sinus 0.5 = -6 dB) -> DR 6.02
my $pcm = join '', block(0.5, spike => 1), block(0.5, spike => 1), map { block(0.5) } 1 .. 8;
my $in = wav($pcm);
my ($r, $out) = run_perl($in);
cmp_ok abs($r->{dr} - 6.02), '<', 0.05, "DR = 20 log10(1 / 0.5) ($r->{dr})";
cmp_ok abs($r->{peak} - 0), '<', 0.01, 'vrh 0 dBFS';
is $out, $in, 'WAV prolazi nepromenjen';
is_deeply $D->can('read_file')->("$tmp/p.dr"), { dr => $r->{dr}, peak => $r->{peak} }, 'upisano';

# samo jedan blok sa vrhom: drugi najveci vrh je sinus (0.5), DR ~0 (vrh sinusa / RMS*sqrt2 = 1)
($r) = run_perl(wav(join '', block(0.5, spike => 1), map { block(0.5) } 1 .. 9));
cmp_ok abs($r->{dr}), '<', 0.1, "jedan izolovan vrh se ne racuna ($r->{dr})";

# glasnih 20%: 2 od 10 blokova na 0.8, ostali na 0.1 -> RMS glasnih = sinus 0.8, vrh 0.8 -> DR 0;
# tihi blokovi ne ulaze
($r) = run_perl(wav(join '', block(0.8), block(0.8), map { block(0.1) } 1 .. 8));
cmp_ok abs($r->{dr}), '<', 0.1, "tihi blokovi ne ulaze ($r->{dr})";

# kanali: R tisi (0.25) sa istim vrhom -> DR(R) = 12.04, prosek (6.02 + 12.04) / 2
($r) = run_perl(wav(join '', block(0.5, spike => 1, rk => 0.5), block(0.5, spike => 1, rk => 0.5), map { block(0.5, rk => 0.5) } 1 .. 8));
cmp_ok abs($r->{r} - 12.04), '<', 0.1, "desni kanal ($r->{r})";
cmp_ok abs($r->{dr} - 9.03), '<', 0.1, "prosek kanala ($r->{dr})";

# tisina: nema rezultata ni fajla
unlink "$tmp/p.dr";
($r) = run_perl(wav(pack('s<*', (0) x (2 * $B))));
is $r, undef, 'tisina: nema DR-a';
ok !-e "$tmp/p.dr", 'tisina: nema fajla';

# kratka pesma (krace od bloka)
($r) = run_perl(wav(substr(block(0.5), 0, 4 * 4000)));
ok defined $r && abs($r->{dr}) < 0.2, 'kratka pesma: jedan krnji blok';

ok !eval { run_perl('RIFFxxxxWAVE'); 1 }, 'losa WAV zaglavlja: greska';
ok !defined $D->can('read_file')->("$tmp/nema"), 'read_file: nema fajla';

# dr.py (numpy) daje isto, ako ima python3 + numpy
SKIP: {
	my $py = (grep { -x } '/usr/bin/python3')[0];
	skip 'nema python3', 3 unless $py && system("$py -c 'import numpy' 2>/dev/null") == 0;
	my $lib = $INC{'Plugins/Waveform/DR.pm'};
	$lib =~ s{/DR\.pm\z}{};
	my $src = wav(join '', block(0.5, spike => 1, rk => 0.5), block(0.5, spike => 1, rk => 0.5), map { block(0.3 + 0.05 * $_, rk => 0.5) } 1 .. 8);
	open my $fh, '>:raw', "$tmp/in.wav" or die;
	print {$fh} $src;
	close $fh;
	is system('/bin/bash', '-c', "$py -I $lib/dr.py $tmp/n.dr < $tmp/in.wav > $tmp/out.wav"), 0, 'dr.py radi';
	my $n = $D->can('read_file')->("$tmp/n.dr");
	my ($p) = run_perl($src);
	cmp_ok abs($n->{dr} - $p->{dr}), '<', 0.05, "numpy ($n->{dr}) = perl ($p->{dr})";
	is -s "$tmp/out.wav", length $src, 'dr.py: WAV prolazi nepromenjen';
}

done_testing;

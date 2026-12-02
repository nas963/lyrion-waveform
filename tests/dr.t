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
	# like sox in a pipe: the lengths are not exact
	return 'RIFF' . pack('V', 0xFFFFFFFF) . 'WAVE' . 'LIST' . pack('V', 3) . "abc\0" . 'fmt ' . pack('V', 16) . $fmt
		. 'data' . pack('V', 0xFFFFFFFF) . $pcm;
}

# a block of sine with amplitude $a (L) and $a * $rk (R); $spike: one sample of that value in the block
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

# 10 blocks of sine 0.5, two blocks with a peak of 1.0: second peak 1.0, RMS of the loud ones (sine 0.5 = -6 dB) -> DR 6.02
my $pcm = join '', block(0.5, spike => 1), block(0.5, spike => 1), map { block(0.5) } 1 .. 8;
my $in = wav($pcm);
my ($r, $out) = run_perl($in);
cmp_ok abs($r->{dr} - 6.02), '<', 0.05, "DR = 20 log10(1 / 0.5) ($r->{dr})";
cmp_ok abs($r->{peak} - 0), '<', 0.01, 'peak 0 dBFS';
is $out, $in, 'the WAV passes through unchanged';
is_deeply $D->can('read_file')->("$tmp/p.dr"), { dr => $r->{dr}, peak => $r->{peak} }, 'written';

# only one block with a peak: the second highest peak is the sine (0.5), DR ~0 (sine peak / RMS*sqrt2 = 1)
($r) = run_perl(wav(join '', block(0.5, spike => 1), map { block(0.5) } 1 .. 9));
cmp_ok abs($r->{dr}), '<', 0.1, "one isolated peak does not count ($r->{dr})";

# loudest 20%: 2 of 10 blocks at 0.8, the rest at 0.1 -> RMS of the loud ones = sine 0.8, peak 0.8 -> DR 0;
# quiet blocks do not count
($r) = run_perl(wav(join '', block(0.8), block(0.8), map { block(0.1) } 1 .. 8));
cmp_ok abs($r->{dr}), '<', 0.1, "quiet blocks do not count ($r->{dr})";

# channels: R quieter (0.25) with the same peak -> DR(R) = 12.04, average (6.02 + 12.04) / 2
($r) = run_perl(wav(join '', block(0.5, spike => 1, rk => 0.5), block(0.5, spike => 1, rk => 0.5), map { block(0.5, rk => 0.5) } 1 .. 8));
cmp_ok abs($r->{r} - 12.04), '<', 0.1, "right channel ($r->{r})";
cmp_ok abs($r->{dr} - 9.03), '<', 0.1, "channel average ($r->{dr})";

# silence: no result and no file
unlink "$tmp/p.dr";
($r) = run_perl(wav(pack('s<*', (0) x (2 * $B))));
is $r, undef, 'silence: no DR';
ok !-e "$tmp/p.dr", 'silence: no file';

# short track (shorter than a block)
($r) = run_perl(wav(substr(block(0.5), 0, 4 * 4000)));
ok defined $r && abs($r->{dr}) < 0.2, 'short track: one partial block';

ok !eval { run_perl('RIFFxxxxWAVE'); 1 }, 'bad WAV header: error';
ok !defined $D->can('read_file')->("$tmp/none"), 'read_file: no file';

# dr.py (numpy) gives the same, when python3 + numpy are there
SKIP: {
	my $py = (grep { -x } '/usr/bin/python3')[0];
	skip 'no python3 with numpy', 3 unless $py && system("$py -c 'import numpy' 2>/dev/null") == 0;
	my $lib = $INC{'Plugins/Waveform/DR.pm'};
	$lib =~ s{/DR\.pm\z}{};
	my $src = wav(join '', block(0.5, spike => 1, rk => 0.5), block(0.5, spike => 1, rk => 0.5), map { block(0.3 + 0.05 * $_, rk => 0.5) } 1 .. 8);
	open my $fh, '>:raw', "$tmp/in.wav" or die;
	print {$fh} $src;
	close $fh;
	is system('/bin/sh', '-c', "$py -I $lib/dr.py $tmp/n.dr < $tmp/in.wav > $tmp/out.wav"), 0, 'dr.py runs';
	my $n = $D->can('read_file')->("$tmp/n.dr");
	my ($p) = run_perl($src);
	cmp_ok abs($n->{dr} - $p->{dr}), '<', 0.05, "numpy ($n->{dr}) = perl ($p->{dr})";
	is -s "$tmp/out.wav", length $src, 'dr.py: the WAV passes through unchanged';
}

done_testing;

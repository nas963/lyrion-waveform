use strict;
use warnings;
use Test::More;
use File::Temp ();

use_ok('Plugins::Waveform::Wave');
my $W = 'Plugins::Waveform::Wave';
my $B = Plugins::Waveform::Wave::BLOCK();

# tisina, puna skala, pola skale: po 10 blokova, 3 tacke
{
	my $pcm = pack('s<*', (0) x (10 * $B)) . pack('s<*', map { $_ % 2 ? -32768 : 32767 } 1 .. 10 * $B)
		. pack('s<*', (16384) x (10 * $B));
	open my $fh, '<', \$pcm or die;
	my $w = $W->can('compute')->($fh, points => 3);
	is $w->{points}, 3, 'broj tacaka';
	is_deeply $w->{peak}, [ 0, 1000, 500 ], 'vrh';
	is $w->{rms}[0], 0, 'rms tisine';
	cmp_ok $w->{rms}[1], '>=', 999, 'rms pune skale';
	is $w->{rms}[2], 500, 'rms pola skale';
}

# kratak ulaz: manje blokova nego tacaka -> tacka po bloku; krnji poslednji blok i neparan bajt
{
	my $pcm = pack('s<*', (1000) x ($B + 10)) . "\x01";
	open my $fh, '<', \$pcm or die;
	my $w = $W->can('compute')->($fh);
	is $w->{points}, 2, 'dva bloka (pun + krnji)';
	is_deeply $w->{peak}, [ 31, 31 ], 'vrh oba';
}

# prazan ulaz
{
	my $pcm = '';
	open my $fh, '<', \$pcm or die;
	is $W->can('compute')->($fh), undef, 'nema zvuka';
}

# 400 tacaka iz duze pesme
{
	my $pcm = pack('s<*', map { int(10000 * sin($_ / 20)) } 1 .. 11025 * 60);
	open my $fh, '<', \$pcm or die;
	my $w = $W->can('compute')->($fh);
	is $w->{points}, 400, '400 tacaka';
	is scalar(grep { $_ >= 300 && $_ <= 310 } @{ $w->{peak} }), 400, 'vrh sinusa ~305 svuda';
	is scalar(grep { $_ >= 210 && $_ <= 220 } @{ $w->{rms} }), 400, 'rms sinusa ~216 svuda';
}

# upis i citanje
{
	my $d = File::Temp::tempdir(CLEANUP => 1);
	ok $W->can('write_file')->("$d/a.json", { points => 2, peak => [ 1, 2 ], rms => [ 3, 4 ] }), 'upis';
	ok !-e "$d/a.json.tmp", 'bez .tmp';
	is_deeply $W->can('read_file')->("$d/a.json"), { points => 2, peak => [ 1, 2 ], rms => [ 3, 4 ] }, 'citanje';
	open my $fh, '>', "$d/bad.json" or die; print {$fh} '{"peak":[1],"rms":[]}'; close $fh;
	is $W->can('read_file')->("$d/bad.json"), undef, 'neispravan';
	is $W->can('read_file')->("$d/nema.json"), undef, 'nema fajla';
}

done_testing;

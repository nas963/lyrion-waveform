use strict;
use warnings;
use Test::More;
use File::Temp ();

use_ok('Plugins::Waveform::Wave');
my $W = 'Plugins::Waveform::Wave';
my $B = Plugins::Waveform::Wave::BLOCK();

# silence, full scale, half scale: 10 blocks each, 3 points
{
	my $pcm = pack('s<*', (0) x (10 * $B)) . pack('s<*', map { $_ % 2 ? -32768 : 32767 } 1 .. 10 * $B)
		. pack('s<*', (16384) x (10 * $B));
	open my $fh, '<', \$pcm or die;
	my $w = $W->can('compute')->($fh, points => 3);
	is $w->{points}, 3, 'number of points';
	is_deeply $w->{peak}, [ 0, 1000, 500 ], 'peak';
	is $w->{rms}[0], 0, 'rms of silence';
	cmp_ok $w->{rms}[1], '>=', 999, 'rms of full scale';
	is $w->{rms}[2], 500, 'rms of half scale';
}

# short input: fewer blocks than points -> a point per block; a partial last block and an odd byte
{
	my $pcm = pack('s<*', (1000) x ($B + 10)) . "\x01";
	open my $fh, '<', \$pcm or die;
	my $w = $W->can('compute')->($fh);
	is $w->{points}, 2, 'two blocks (full + partial)';
	is_deeply $w->{peak}, [ 31, 31 ], 'peak of both';
}

# empty input
{
	my $pcm = '';
	open my $fh, '<', \$pcm or die;
	is $W->can('compute')->($fh), undef, 'no audio';
}

# 400 points from a longer track
{
	my $pcm = pack('s<*', map { int(10000 * sin($_ / 20)) } 1 .. 11025 * 60);
	open my $fh, '<', \$pcm or die;
	my $w = $W->can('compute')->($fh);
	is $w->{points}, 400, '400 points';
	is scalar(grep { $_ >= 300 && $_ <= 310 } @{ $w->{peak} }), 400, 'sine peak ~305 everywhere';
	is scalar(grep { $_ >= 210 && $_ <= 220 } @{ $w->{rms} }), 400, 'sine rms ~216 everywhere';
}

# write and read
{
	my $d = File::Temp::tempdir(CLEANUP => 1);
	ok $W->can('write_file')->("$d/a.json", { points => 2, peak => [ 1, 2 ], rms => [ 3, 4 ] }), 'write';
	ok !-e "$d/a.json.tmp", 'no .tmp left';
	is_deeply $W->can('read_file')->("$d/a.json"), { points => 2, peak => [ 1, 2 ], rms => [ 3, 4 ] }, 'read';
	open my $fh, '>', "$d/bad.json" or die; print {$fh} '{"peak":[1],"rms":[]}'; close $fh;
	is $W->can('read_file')->("$d/bad.json"), undef, 'invalid';
	is $W->can('read_file')->("$d/none.json"), undef, 'no file';
}

done_testing;

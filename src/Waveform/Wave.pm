package Plugins::Waveform::Wave;

# Waveform of a track (shown as in Roon): POINTS points across the whole track, each with a peak and an RMS
# (0..1000 of full scale). Computed in a separate low priority process from the mono PCM that sox gives
# (s16le, RATE Hz); the audio going to the player is not touched.
#
#   sox -V1 <file> -t raw -e signed -b 16 -c 1 - [trim S =E] lowpass 10000 rate -q 11025 \
#     | perl -I<plugins_root> -MPlugins::Waveform::Wave -e 'Plugins::Waveform::Wave::main()' -- <output.json>
#
# The track length need not be known in advance: PCM is summed in blocks of BLOCK samples, and at the end
# the blocks are divided into POINTS points. Plain Perl, no Slim dependencies.

use strict;
use warnings;

use JSON::PP ();
use List::Util ();

use constant POINTS => 400;
use constant RATE   => 11025;
use constant BLOCK  => 1024;     # samples per block (~93 ms)

# compute($fh[, points => N]) -> { points, peak => [...], rms => [...] }, or undef when there is no audio
sub compute {
	my ($fh, %o) = @_;
	my $points = $o{points} || POINTS;
	my $bb = BLOCK * 2;
	my (@bp, @bs, @bn);
	my $carry = '';
	binmode $fh;
	while (1) {
		my $n = read $fh, my $chunk, 64 * $bb;
		die "read: $!\n" unless defined $n;
		$carry .= $chunk if $n;
		# full blocks right away, and at the end the last, partial one (without an odd byte)
		my $take = $n ? int(length($carry) / $bb) * $bb : length($carry) - (length($carry) % 2);
		if ($take > 0) {
			my $data = substr($carry, 0, $take, '');
			for (my $off = 0; $off < $take; $off += $bb) {
				my @v = unpack 's<*', substr($data, $off, $bb);
				next unless @v;
				my $s = 0;
				$s += $_ * $_ for @v;
				push @bp, List::Util::max(List::Util::max(@v), -List::Util::min(@v));
				push @bs, $s;
				push @bn, scalar @v;
			}
		}
		last unless $n;
	}
	my $nb = @bp or return undef;
	$points = $nb if $nb < $points;
	my (@peak, @rms);
	for my $i (0 .. $points - 1) {
		my ($a, $b) = (int($i * $nb / $points), int(($i + 1) * $nb / $points));
		my ($p, $s, $c) = (0, 0, 0);
		for my $j ($a .. $b - 1) {
			$p = $bp[$j] if $bp[$j] > $p;
			$s += $bs[$j];
			$c += $bn[$j];
		}
		push @peak, _scale($p);
		push @rms,  _scale($c ? sqrt($s / $c) : 0);
	}
	return { points => $points, peak => \@peak, rms => \@rms };
}

sub _scale { my $v = int($_[0] * 1000 / 32768 + 0.5); return $v > 1000 ? 1000 : $v }

# write_file($path, $wave): atomic (tmp + rename)
sub write_file {
	my ($path, $w) = @_;
	my $tmp = "$path.tmp";
	open my $fh, '>:raw', $tmp or die "$tmp: $!\n";
	print {$fh} JSON::PP->new->canonical->encode({ v => 1, %$w }) or die "$tmp: $!\n";
	close $fh or die "$tmp: $!\n";
	rename $tmp, $path or die "rename $tmp: $!\n";
	return 1;
}

# read_file($path) -> { points, peak, rms } or undef
sub read_file {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $w = eval { JSON::PP->new->decode($raw) };
	return undef unless ref $w eq 'HASH' && ref $w->{peak} eq 'ARRAY' && ref $w->{rms} eq 'ARRAY'
		&& @{ $w->{peak} } && @{ $w->{peak} } == @{ $w->{rms} };
	return { points => scalar @{ $w->{peak} }, peak => $w->{peak}, rms => $w->{rms} };
}

# Helper process: argument <output.json>, PCM on stdin.
sub main {
	my ($out) = @ARGV;
	die "usage: Wave::main -- <output.json>\n" unless defined $out;
	my $w = compute(\*STDIN) or die "no audio decoded (is the file damaged?)\n";
	write_file($out, $w);
	exit 0;
}

1;

package Plugins::Waveform::DR;

# Dynamic range of a track (DR, as in Roon and the "DR Meter", algorithm of the Pleasurize Music Foundation):
#   - each channel is cut into 3 s blocks; per block: RMS = sqrt(2 * mean square) (a full scale sine
#     is 0 dB) and the peak (largest |sample|);
#   - RMS of the loudest 20% of blocks (root of the mean square) and the second highest block peak;
#   - channel DR = 20 log10(second peak / RMS of the loud blocks), track DR = average of the channels (shown
#     rounded, "DR12"); album DR = rounded average of the rounded track DRs.
#
# Computed in the same pass as the waveform: the first sox gives stereo 16-bit WAV at the native rate, this
# filter passes it on unchanged (the second sox makes mono for the waveform) and writes the result at the end:
#
#   sox ... -t wav -e signed -b 16 -c 2 - | perl -MPlugins::Waveform::DR -e 'Plugins::Waveform::DR::main()' -- <output.dr> | sox ...
#
# The fast variant of the same filter is dr.py (python3 + numpy); this one, in plain Perl, takes the RMS from
# every k-th sample (about RMS_RATE samples per second per channel: accurate enough for a 3 s block RMS),
# and the peaks from all samples. No Slim dependencies.

use strict;
use warnings;

use JSON::PP ();
use List::Util ();

use constant BLOCK_S  => 3;
use constant TOP      => 0.2;
use constant RMS_RATE => 11025;
use constant FULL     => 32768;

sub new {
	my ($class, %o) = @_;
	my $rate = $o{rate} || 44100;
	my $step = $o{step} // List::Util::max(1, int($rate / RMS_RATE));
	return bless { block => $rate * BLOCK_S, step => $step, n => 0, s => [0, 0], sn => 0, p => [0, 0],
		rms => [[], []], peak => [[], []] }, $class;
}

# add($bytes): s16le stereo, a whole number of frames (4 bytes)
sub add {
	my ($self, $data) = @_;
	my $frames = int(length($data) / 4);
	my $off = 0;
	while ($frames > 0) {
		my $take = List::Util::min($frames, $self->{block} - $self->{n});
		my $chunk = substr($data, $off * 4, $take * 4);
		for my $c (0, 1) {
			my @v = unpack($c ? '(x2s<)*' : '(s<x2)*', $chunk);
			my $p = List::Util::max(List::Util::max(@v), -List::Util::min(@v));
			$self->{p}[$c] = $p if $p > $self->{p}[$c];
		}
		my $st = $self->{step};
		my $k = int(($take - 1) / $st);
		my $skip = 4 * $st - 2;
		my @l = unpack("s<(x${skip}s<)$k", $chunk);
		my @r = unpack("x2s<(x${skip}s<)$k", $chunk);
		my ($sl, $sr) = (0, 0);
		$sl += $_ * $_ for @l;
		$sr += $_ * $_ for @r;
		$self->{s}[0] += $sl;
		$self->{s}[1] += $sr;
		$self->{sn} += @l;
		$self->{n} += $take;
		$off += $take;
		$frames -= $take;
		$self->_close if $self->{n} >= $self->{block};
	}
	return;
}

sub _close {
	my ($self) = @_;
	return unless $self->{n} && $self->{sn};
	for my $c (0, 1) {
		push @{ $self->{rms}[$c] }, sqrt(2 * $self->{s}[$c] / $self->{sn}) / FULL;
		push @{ $self->{peak}[$c] }, $self->{p}[$c] / FULL;
	}
	@$self{qw(n sn)} = (0, 0);
	$self->{s} = [0, 0];
	$self->{p} = [0, 0];
	return;
}

# result -> { dr, l, r, peak (dBFS) } or undef (silence, nothing arrived)
sub result {
	my ($self) = @_;
	$self->_close;    # the last, partial block
	return calc($self->{rms}, $self->{peak});
}

# calc([[rmsL...], [rmsR...]], [[peakL...], [peakR...]]) (0..1 of full scale, per block) -> result
sub calc {
	my ($rms, $peak) = @_;
	my (@dr, $max);
	for my $c (0, 1) {
		my @r = sort { $b <=> $a } @{ $rms->[$c] || [] } or next;
		my @p = sort { $b <=> $a } @{ $peak->[$c] || [] };
		my $k = List::Util::max(1, int(@r * TOP));    # as in dr14_t.meter: rounded down, at least 1
		my $top = sqrt(List::Util::sum0(map { $_ * $_ } @r[0 .. $k - 1]) / $k);
		my $p2 = @p > 1 ? $p[1] : $p[0];
		$max = $p[0] if !defined $max || $p[0] > $max;
		push @dr, 20 * log($p2 / $top) / log(10) if $top > 0 && $p2 > 0;
	}
	return undef unless @dr && $max;
	my $r2 = sub { 0 + sprintf '%.2f', $_[0] };
	return { dr => $r2->(List::Util::sum0(@dr) / @dr), l => $r2->($dr[0]), r => $r2->($dr[-1]),
		peak => $r2->(20 * log($max) / log(10)) };
}

# WAV header from the input (copied to the output) -> { rate, channels, bits }; the samples follow it
sub _header {
	my ($in, $out) = @_;
	my $get = sub {
		my ($n) = @_;
		my $b;
		my $got = read $in, $b, $n;
		die "WAV: short header\n" unless $got && $got == $n;
		print {$out} $b or die "output: $!\n";
		return $b;
	};
	my $riff = $get->(12);
	die "WAV: not RIFF/WAVE\n" unless substr($riff, 0, 4) eq 'RIFF' && substr($riff, 8, 4) eq 'WAVE';
	my %f;
	while (1) {
		my ($id, $size) = unpack 'a4 V', $get->(8);
		return \%f if $id eq 'data';
		my $body = $size ? $get->($size + ($size & 1)) : '';
		@f{qw(tag channels rate bits)} = unpack 'v v V x6 v', $body if $id eq 'fmt ';
	}
}

sub filter {
	my ($in, $out, $file) = @_;
	binmode $in;
	binmode $out;
	my $f = _header($in, $out);
	die "DR: expected stereo 16-bit (got $f->{channels} channels, $f->{bits} bits)\n"
		unless ($f->{channels} // 0) == 2 && ($f->{bits} // 0) == 16;
	my $m = __PACKAGE__->new(rate => $f->{rate});
	my $carry = '';
	while (1) {
		my $n = read $in, my $chunk, 65536;
		die "input: $!\n" unless defined $n;
		last unless $n;
		print {$out} $chunk or die "output: $!\n";
		$carry .= $chunk;
		my $take = length($carry) - length($carry) % 4;
		$m->add(substr($carry, 0, $take, '')) if $take;
	}
	my $r = $m->result;
	write_file($file, $r) if $r;
	return $r;
}

sub write_file {
	my ($path, $r) = @_;
	my $tmp = "$path.tmp";
	open my $fh, '>:raw', $tmp or die "$tmp: $!\n";
	print {$fh} JSON::PP->new->canonical->encode({ v => 1, %$r }) or die "$tmp: $!\n";
	close $fh or die "$tmp: $!\n";
	rename $tmp, $path or die "rename $tmp: $!\n";
	return 1;
}

# read_file($path) -> { dr, peak } or undef
sub read_file {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $r = eval { JSON::PP->new->decode($raw) };
	my $num = qr/\A-?\d+(?:\.\d+)?\z/;
	return undef unless ref $r eq 'HASH' && defined $r->{dr} && $r->{dr} =~ $num && $r->{dr} >= 0 && $r->{dr} < 100;
	return { dr => $r->{dr} + 0, (defined $r->{peak} && $r->{peak} =~ $num ? (peak => $r->{peak} + 0) : ()) };
}

# Helper process: argument <output.dr>, WAV on stdin, the same WAV on stdout. The result is written before
# the output is closed, so it is ready when the next program in the pipe sees the end.
sub main {
	my ($file) = @ARGV;
	die "usage: DR::main -- <output.dr>\n" unless defined $file;
	filter(\*STDIN, \*STDOUT, $file);
	close STDOUT or die "output: $!\n";
	exit 0;
}

1;

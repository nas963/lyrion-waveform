package Plugins::Waveform::Wave;

# Talasni oblik pesme (prikaz kao kod Roon-a): POINTS tacaka kroz celu pesmu, za svaku vrh i RMS
# (0..1000 od pune skale). Racuna se u posebnom procesu niskog prioriteta iz mono PCM-a koji daje
# sox (s16le, RATE Hz); zvuk koji ide plejeru se ne dira.
#
#   sox -V1 <fajl> -t raw -e signed -b 16 -c 1 - [trim S =E] lowpass 10000 rate -q 11025 \
#     | perl -I<plugins_root> -MPlugins::Waveform::Wave -e 'Plugins::Waveform::Wave::main()' -- <izlaz.json>
#
# Duzina pesme ne mora da se zna unapred: PCM se sabira po blokovima od BLOCK uzoraka, a blokovi se na
# kraju dele na POINTS tacaka. Cist Perl, bez Slim zavisnosti.

use strict;
use warnings;

use JSON::PP ();
use List::Util ();

use constant POINTS => 400;
use constant RATE   => 11025;
use constant BLOCK  => 1024;     # uzoraka po bloku (~93 ms)

# compute($fh[, points => N]) -> { points, peak => [...], rms => [...] }, ili undef ako nema zvuka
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
		# pune blokove odmah, a na kraju i poslednji, krnji (bez neparnog bajta)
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

# write_file($path, $wave): atomski (tmp + rename)
sub write_file {
	my ($path, $w) = @_;
	my $tmp = "$path.tmp";
	open my $fh, '>:raw', $tmp or die "$tmp: $!\n";
	print {$fh} JSON::PP->new->canonical->encode({ v => 1, %$w }) or die "$tmp: $!\n";
	close $fh or die "$tmp: $!\n";
	rename $tmp, $path or die "rename $tmp: $!\n";
	return 1;
}

# read_file($path) -> { points, peak, rms } ili undef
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

# Pomocni proces: argument <izlaz.json>, PCM na stdin-u.
sub main {
	my ($out) = @ARGV;
	die "upotreba: Wave::main -- <izlaz.json>\n" unless defined $out;
	my $w = compute(\*STDIN) or die "nema zvuka\n";
	write_file($out, $w);
	exit 0;
}

1;

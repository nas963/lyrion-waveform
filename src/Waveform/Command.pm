package Plugins::Waveform::Command;

# Iz LMS url-a pesme pravi $item za Worker, i POSIX sh komandu (bez bash-a, radi i na busybox-u) koja u jednom dekodovanju racuna talas i
# dinamicki opseg:
#   sox -D <fajl> -t wav -e signed -b 16 -c 2 - [trim S =E] [DSD: rate -m 88200 sinc -24k]
#     | DR filter (dr.py sa numpy-jem, ili perl DR::main) -- <izlaz>.dr       (WAV prolazi nepromenjen)
#     | sox --ignore-length -t wav - -t raw -e signed -b 16 -c 1 - lowpass 10000 rate -q 11025
#     | perl ... Wave::main -- <izlaz>
# svaki deo sa nice/ionice. Formate koje sox ne cita (ALAC/AAC, APE, WavPack) prvo dekoduje LMS-ov
# program u WAV (kao u convert.conf): faad|mac|wvunpack ... | sox --ignore-length -t wav - ...
# 32-bit FLAC: LMS's sox (libFLAC older than 1.4) loses sync on it, so it is decoded by the system flac
# (1.4 or newer, found by the plugin): flac -d -c -s ... | sox --ignore-length -t wav - ...
# Cist Perl, bez Slim zavisnosti.

use strict;
use warnings;

use Plugins::Waveform::Wave;

use constant LOWPASS => 10000;
use constant DSD_RATE => 88200;    # DSD -> PCM za dinamicki opseg (i dalje za talas)

# LMS content_type -> pass (0: PCM, 1: DSD).
our %TYPES = (flc => 0, mp3 => 0, wav => 0, aif => 0, ogg => 0, ops => 0, dsf => 1, dff => 1,
	alc => 0, mp4 => 0, aac => 0, ape => 0, wvp => 0);
# tipovi koje sox ne cita: program (iz LMS Bin) koji ih dekoduje u WAV na stdout
our %DECODER = (alc => 'faad', mp4 => 'faad', aac => 'faad', ape => 'mac', wvp => 'wvunpack');
my %EXT = (flac => 'flc', flc => 'flc', mp3 => 'mp3', wav => 'wav', aif => 'aif', aiff => 'aif',
	ogg => 'ogg', opus => 'ops', dsf => 'dsf', dff => 'dff', m4a => 'mp4', mp4 => 'mp4', aac => 'aac',
	ape => 'ape', wv => 'wvp');

# types(\%programi) -> tipovi koji mogu da se racunaju sa programima koji postoje ({ faad => putanja, ... })
sub types {
	my ($have) = @_;
	return grep { !$DECODER{$_} || $have->{ $DECODER{$_} } } sort keys %TYPES;
}

sub type_for_file {
	my ($file) = @_;
	my ($ext) = ($file // '') =~ /\.([A-Za-z0-9]{2,5})\z/ or return undef;
	return $EXT{ lc $ext };
}

sub _unescape { my $s = shift; $s =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge; return $s }

# parse_url('file:///a/b.flac#12.5-200') -> { file => '/a/b.flac', start => 12.5, end => 200 } ili undef
sub parse_url {
	my ($url) = @_;
	return undef unless defined $url && $url =~ m{\Afile://(?:localhost)?(/[^#]*)(?:#(.*))?\z}s;
	my ($path, $frag) = ($1, $2);
	my $it = { file => _unescape($path) };
	if (defined $frag && length $frag) {
		my ($s, $e) = $frag =~ /\A(\d+(?:\.\d+)?)-(\d+(?:\.\d+)?)?\z/ or return undef;
		$it->{start} = $s + 0;
		$it->{end} = $e + 0 if defined $e && $e > $s;
	}
	return $it;
}

# item(url => ..., mtime => ..., size => ...[, id => ..., type => ..., bits => sample size]) -> $item ili undef
sub item {
	my (%a) = @_;
	my $it = parse_url($a{url}) or return undef;
	my $type = $a{type} // type_for_file($it->{file});
	return undef unless defined $type && exists $TYPES{$type};
	return { %$it, url => $a{url}, mtime => $a{mtime} // 0, size => $a{size} // 0, type => $type,
		(defined $a{id} ? (id => $a{id}) : ()), ($a{bits} ? (bits => $a{bits} + 0) : ()) };
}

sub shell_quote {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

sub _num { my $v = sprintf '%.3f', shift; $v =~ s/\.?0+\z//; return $v }

# build(item => $item, out => $json, sox => $sox, perl => $perl, root => $plugins_root, nice => [...],
#       decoders => { faad => putanja, mac => ..., wvunpack => ..., flac => system flac 1.4+ }[, python => python3 sa numpy-jem])
sub build {
	my (%a) = @_;
	my $it = $a{item};
	my @nice = @{ $a{nice} || [] };
	my @dec;
	my $type = $it->{type} // type_for_file($it->{file}) // '';
	if ($type eq 'flc' && ($it->{bits} // 0) > 24) {
		my $bin = ($a{decoders} || {})->{flac} or die "32-bit FLAC needs the flac program 1.4 or newer, which was not found
";
		@dec = ($bin, '-d', '-c', '-s', '--', $it->{file});
	}
	elsif (my $prog = $DECODER{$type}) {
		my $bin = ($a{decoders} || {})->{$prog} or die "no $prog program for $type\n";
		@dec = $prog eq 'faad' ? ($bin, '-q', '-w', '-f', '1', $it->{file})
			: $prog eq 'mac' ? ($bin, $it->{file}, '-', '-d')
			: ($bin, $it->{file}, '-wq', '-o', '-');
	}
	# 1. dekodovanje: stereo 16-bit WAV u izvornoj frekvenciji (bez dithera), mono se udvostruci.
	#    DSD: u PCM 88.2 kHz, ultrazvucni sum DSD-a iznad 24 kHz se odseca (inace bi dizao vrhove).
	my @sox = ($a{sox}, '-V1', '-D', (@dec ? ('--ignore-length', '-t', 'wav', '-') : $it->{file}),
		'-t', 'wav', '-e', 'signed', '-b', '16', '-c', '2', '-');
	push @sox, 'trim', _num($it->{start}), (defined $it->{end} ? '=' . _num($it->{end}) : ()) if defined $it->{start};
	push @sox, 'rate', '-m', DSD_RATE, 'sinc', '-24k' if ($TYPES{$type} // 0) == 1;
	# 2. dinamicki opseg (filter propusta WAV dalje)
	my @dr = $a{python}
		? ($a{python}, '-I', "$a{root}/Plugins/Waveform/dr.py", "$a{out}.dr")
		: ($a{perl}, '-I', $a{root}, '-MPlugins::Waveform::DR', '-e', 'Plugins::Waveform::DR::main()', '--', "$a{out}.dr");
	# 3. mono za talas. lowpass pre brze konverzije: 'rate -q' nema anti-alias filter, pa bi ultrazvucni
	#    sum (PCM prepisan sa SACD-a) presao u talas kao skoro konstantan nivo blizu pune skale. 10 kHz je
	#    ispod Nyquist-a svakog ulaza, a za prikaz je dovoljno.
	my @mono = ($a{sox}, '-V1', '--ignore-length', '-t', 'wav', '-', '-t', 'raw', '-e', 'signed', '-b', '16', '-c', '1', '-',
		'lowpass', LOWPASS, 'rate', '-q', Plugins::Waveform::Wave::RATE());
	my @perl = ($a{perl}, '-I', $a{root}, '-MPlugins::Waveform::Wave', '-e', 'Plugins::Waveform::Wave::main()', '--', $a{out});
	# bez 'set -o pipefail' (nema ga u dash-u ni u starijem busybox-u): Worker o uspehu sudi po izlaznom fajlu
	return join(' | ', map { join ' ', map { shell_quote($_) } @nice, @$_ } grep { @$_ } \@dec, \@sox, \@dr, \@mono, \@perl);
}

1;

package Plugins::Waveform::Command;

# Iz LMS url-a pesme pravi $item za Worker, i bash komandu koja racuna talas:
#   nice ionice sox <fajl> -t raw -e signed -b 16 -c 1 - [trim S =E] rate -q 11025 | nice perl ... Wave::main
# Cist Perl, bez Slim zavisnosti.

use strict;
use warnings;

use Plugins::Waveform::Wave;

# LMS content_type -> pass (0: PCM, 1: DSD). Ono sto LMS-ov sox cita bez dodatnih programa.
our %TYPES = (flc => 0, mp3 => 0, wav => 0, aif => 0, ogg => 0, ops => 0, dsf => 1, dff => 1);
my %EXT = (flac => 'flc', flc => 'flc', mp3 => 'mp3', wav => 'wav', aif => 'aif', aiff => 'aif',
	ogg => 'ogg', opus => 'ops', dsf => 'dsf', dff => 'dff');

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

# item(url => ..., mtime => ..., size => ...[, id => ..., type => ...]) -> $item ili undef
sub item {
	my (%a) = @_;
	my $it = parse_url($a{url}) or return undef;
	my $type = $a{type} // type_for_file($it->{file});
	return undef unless defined $type && exists $TYPES{$type};
	return { %$it, url => $a{url}, mtime => $a{mtime} // 0, size => $a{size} // 0, type => $type,
		(defined $a{id} ? (id => $a{id}) : ()) };
}

sub shell_quote {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

sub _num { my $v = sprintf '%.3f', shift; $v =~ s/\.?0+\z//; return $v }

# build(item => $item, out => $json, sox => $sox, perl => $perl, root => $plugins_root, nice => [...])
sub build {
	my (%a) = @_;
	my $it = $a{item};
	my @nice = @{ $a{nice} || [] };
	my @sox = ($a{sox}, '-V1', $it->{file}, '-t', 'raw', '-e', 'signed', '-b', '16', '-c', '1', '-');
	push @sox, 'trim', _num($it->{start}), (defined $it->{end} ? '=' . _num($it->{end}) : ()) if defined $it->{start};
	push @sox, 'rate', '-q', Plugins::Waveform::Wave::RATE();
	my @perl = ($a{perl}, '-I', $a{root}, '-MPlugins::Waveform::Wave', '-e', 'Plugins::Waveform::Wave::main()', '--', $a{out});
	return 'set -o pipefail; ' . join(' ', map { shell_quote($_) } @nice, @sox)
		. ' | ' . join(' ', map { shell_quote($_) } @nice, @perl);
}

1;

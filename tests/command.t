use strict;
use warnings;
use Test::More;

use_ok('Plugins::Waveform::Command');
my $C = 'Plugins::Waveform::Command';

is_deeply $C->can('parse_url')->('file:///music/A%20B/01%20-%20x.flac'), { file => '/music/A B/01 - x.flac' }, 'plain file';
is_deeply $C->can('parse_url')->('file:///m/x.ape#1006.36-1019.68'), { file => '/m/x.ape', start => 1006.36, end => 1019.68 }, 'cue part';
is_deeply $C->can('parse_url')->('file:///m/x.flac#300-'), { file => '/m/x.flac', start => 300 }, 'cue part to the end';
is $C->can('parse_url')->('qobuz://123.flac'), undef, 'not a file';
is $C->can('parse_url')->('file:///m/x.flac#abc'), undef, 'bad fragment';

is $C->can('type_for_file')->('/a/B.FLAC'), 'flc', 'extension';
is $C->can('type_for_file')->('/a/b.m4a'), 'mp4', 'm4a goes through faad';
is $C->can('type_for_file')->('/a/b.wma'), undef, 'unsupported';

my $it = $C->can('item')->(url => 'file:///m/a.dsf', mtime => 5, size => 6, id => 7);
is_deeply $it, { file => '/m/a.dsf', url => 'file:///m/a.dsf', mtime => 5, size => 6, type => 'dsf', id => 7 }, 'item';
is $C->can('item')->(url => 'file:///m/a.flac#1-2', type => 'wvpx'), undef, 'DSD WavPack is not supported';
is $C->can('item')->(url => 'file:///m/a.wma'), undef, 'unsupported extension';
is $C->can('item')->(url => 'file:///m/a.m4a#1-2', type => 'alc')->{type}, 'alc', 'the library type wins';
ok scalar(grep { $_ eq 'alcx' } $C->can('types')->({ faad => '/x' })), 'alcx (ALAC that LMS calls so) is computed';

# the types depend on the programs found
my @all = $C->can('types')->({ faad => 1, mac => 1, wvunpack => 1 });
is scalar @all, 15, 'all types (alcx and mp4x included)';
my @some = $C->can('types')->({ mac => 1 });
ok !(grep { $_ eq 'alc' || $_ eq 'wvp' } @some), 'without faad and wvunpack';
ok((grep { $_ eq 'ape' } @some), 'ape with mac');

# decoder in front of sox
my %dec = (faad => '/b/faad', mac => '/b/mac', wvunpack => '/b/wvunpack');
my %b = (out => '/o.json', sox => '/b/sox', perl => 'perl', root => '/p', decoders => \%dec);
like $C->can('build')->(%b, item => { file => '/m/a.m4a', type => 'alc', start => 10, end => 20 }),
	qr{^'/b/faad' '-q' '-w' '-f' '1' '/m/a.m4a' \| '/b/sox' '-V1' '-D' '--ignore-length' '-t' 'wav' '-' '-t' 'wav' .* 'trim' '10' '=20' \| }, 'ALAC: faad | sox (cue part through trim)';
like $C->can('build')->(%b, item => { file => '/m/b.m4a', type => 'alcx' }), qr{^'/b/faad' '-q' '-w' '-f' '1' '/m/b.m4a' \| '/b/sox' }, 'alcx: faad | sox, as ALAC';

# a .wav with MP3 inside is read as MP3 (sox: "WAV file encoding `MP3' is not supported"); PCM stays WAV
{
	require File::Temp;
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	my $wav = sub {
		my ($name, $tag, $sub) = @_;
		my $fmt = pack('v', $tag) . pack('vVVvv', 2, 44100, 176400, 4, 16) . (defined $sub ? pack('vvVv', 22, 16, 3, $sub) . ("\0" x 14) : '');
		my $data = "LIST" . pack('V', 4) . "INFO" . 'fmt ' . pack('V', length $fmt) . $fmt . 'data' . pack('V', 0);
		open my $fh, '>:raw', "$dir/$name" or die $!;
		print $fh 'RIFF', pack('V', 4 + length $data), 'WAVE', $data;
		close $fh;
		return "$dir/$name";
	};
	my $mp3 = $wav->('mp3.wav', 0x55);
	my $ext = $wav->('ext.wav', 0xFFFE, 0x55);
	my $pcm = $wav->('pcm.wav', 1);
	ok $C->can('wav_is_mpeg')->($mp3), 'wav_is_mpeg: MP3 in WAV (after a LIST chunk)';
	ok $C->can('wav_is_mpeg')->($ext), 'wav_is_mpeg: MP3 in WAVE_FORMAT_EXTENSIBLE';
	ok !$C->can('wav_is_mpeg')->($pcm), 'wav_is_mpeg: PCM is not';
	ok !$C->can('wav_is_mpeg')->("$dir/none.wav"), 'wav_is_mpeg: a missing file is not';
	like $C->can('build')->(%b, item => { file => $mp3, type => 'wav' }), qr{^'/b/sox' '-V1' '-D' '-t' 'mp3' '\Q$mp3\E' }, 'MP3 in WAV: sox -t mp3';
	unlike $C->can('build')->(%b, item => { file => $pcm, type => 'wav' }), qr{'-t' 'mp3'}, 'PCM WAV: no -t mp3';
}

# no lowpass when the track is at 20 kHz or less (sox refuses a lowpass at half the rate or above)
unlike $C->can('build')->(%b, item => { file => '/m/low.mp3', type => 'mp3', rate => 16000 }), qr{'lowpass'}, '16 kHz: no lowpass';
like $C->can('build')->(%b, item => { file => '/m/cd.mp3', type => 'mp3', rate => 44100 }), qr{'lowpass' '10000'}, '44.1 kHz: lowpass 10000';
like $C->can('build')->(%b, item => { file => '/m/x.mp3', type => 'mp3' }), qr{'lowpass' '10000'}, 'rate unknown: lowpass 10000';
like $C->can('build')->(%b, item => { file => '/m/d.dsf', type => 'dsf', rate => 2822400 }), qr{'lowpass' '10000'}, 'DSD: lowpass';
is $C->can('item')->(url => 'file:///m/a.mp3', type => 'mp3', rate => 16000)->{rate}, 16000, 'item: the rate from the library';
like $C->can('build')->(%b, item => { file => '/m/a.ape', type => 'ape' }), qr{^'/b/mac' '/m/a.ape' '-' '-d' \| '/b/sox' '-V1' '-D' '--ignore-length'}, 'APE: mac';
like $C->can('build')->(%b, item => { file => '/m/a.wv', type => 'wvp' }), qr{^'/b/wvunpack' '/m/a.wv' '-wq' '-o' '-' \| }, 'WavPack: wvunpack';
like $C->can('build')->(%b, item => { file => '/m/a.dsf', type => 'dsf' }), qr{'-c' '2' '-' 'rate' '-m' '88200' 'sinc' '-24k' \| }, 'DSD: to PCM 88.2 kHz up to 24 kHz';
unlike $C->can('build')->(%b, item => { file => '/m/a.flac', type => 'flc' }), qr{'rate' '-m'}, 'PCM at the native rate';
like $C->can('build')->(%b, item => { file => '/m/a.flac', type => 'flc' }, python => '/usr/bin/python3'),
	qr{ \| '/usr/bin/python3' '-I' '/p/Plugins/Waveform/dr.py' '/o.json.dr' \| }, 'DR: python with numpy';
ok !eval { $C->can('build')->(%b, decoders => {}, item => { file => '/m/a.ape', type => 'ape' }); 1 }, 'no program: error';
like $C->can('build')->(%b, item => { file => '/m/a.mp3', type => 'mp3' }), qr{^'/b/sox' '-V1' '-D' '-t' 'mp3' '/m/a.mp3' }, 'MP3: type named (MP3 in a WAV wrapper)';
like $C->can('build')->(%b, item => { file => '/m/06-THE~1.FLA', type => 'flc' }), qr{^'/b/sox' '-V1' '-D' '-t' 'flac' '/m/06-THE~1.FLA' }, 'FLAC: type named (8.3 name .FLA)';
unlike $C->can('build')->(%b, item => { file => '/m/a.wav', type => 'wav' }), qr{'-D' '-t'}, 'WAV: no type named';

# 32-bit FLAC: the system flac (1.4+) decodes, LMS's sox would lose sync
like $C->can('build')->(%b, decoders => { %dec, flac => '/usr/bin/flac' }, item => { file => '/m/32.flac', type => 'flc', bits => 32, start => 5 }),
	qr{^'/usr/bin/flac' '-d' '-c' '-s' '--' '/m/32.flac' \| '/b/sox' '-V1' '-D' '--ignore-length' '-t' 'wav' '-' .* 'trim' '5' \| }, '32-bit FLAC: flac | sox';
unlike $C->can('build')->(%b, decoders => { %dec, flac => '/usr/bin/flac' }, item => { file => '/m/24.flac', type => 'flc', bits => 24 }),
	qr{/usr/bin/flac}, '24-bit FLAC: sox reads it';
ok !eval { $C->can('build')->(%b, item => { file => '/m/32.flac', type => 'flc', bits => 32 }); 1 }, '32-bit FLAC without flac: error';
like $@, qr/32-bit FLAC needs the flac program 1\.4 or newer/, '32-bit FLAC without flac: reason';
is $C->can('item')->(url => 'file:///m/a.flac', type => 'flc', bits => 32)->{bits}, 32, 'item: bits';
ok !exists $C->can('item')->(url => 'file:///m/a.flac', type => 'flc')->{bits}, 'item: no bits';

# bits from the FLAC header when the library does not give them (STREAMINFO: 96 kHz, 2 channels)
{
	require File::Temp;
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	for my $bits (16, 24, 32) {
		my $si = pack('nn', 4096, 4096) . chr(0) x 6;
		my $v = (96000 << 12) | (1 << 9) | (($bits - 1) << 4);    # 20 bits rate, 3 channels-1, 5 bits bps-1, top 4 of samples
		$si .= pack('N', $v);
		open my $fh, '>:raw', "$dir/$bits.flac" or die;
		print {$fh} 'fLaC', pack('C4', 0, 0, 0, 34), $si, chr(0) x 30;
		close $fh;
		is $C->can('flac_bits')->("$dir/$bits.flac"), $bits, "flac_bits: $bits";
	}
	is $C->can('item')->(url => "file://$dir/32.flac", type => 'flc')->{bits}, 32, 'item: bits from the file';
	open my $fh, '>:raw', "$dir/id3.flac" or die;
	print {$fh} 'ID3', chr(0) x 40;
	close $fh;
	is $C->can('flac_bits')->("$dir/id3.flac"), undef, 'flac_bits: not a FLAC header';
	is $C->can('flac_bits')->("$dir/none.flac"), undef, 'flac_bits: no file';
}

my $cmd = $C->can('build')->(item => { file => "/m/it's.flac", start => 12.5, end => 200 }, out => '/t/o.json',
	sox => '/b/sox', perl => '/usr/bin/perl', root => '/p', nice => [ 'nice', '-n', '15' ]);
is $cmd, q{'nice' '-n' '15' '/b/sox' '-V1' '-D' '-t' 'flac' '/m/it'\''s.flac' '-t' 'wav' '-e' 'signed' '-b' '16' '-c' '2' '-' 'trim' '12.5' '=200'}
	. q{ | 'nice' '-n' '15' '/usr/bin/perl' '-I' '/p' '-MPlugins::Waveform::DR' '-e' 'Plugins::Waveform::DR::main()' '--' '/t/o.json.dr'}
	. q{ | 'nice' '-n' '15' '/b/sox' '-V1' '--ignore-length' '-t' 'wav' '-' '-t' 'raw' '-e' 'signed' '-b' '16' '-c' '1' '-' 'lowpass' '10000' 'rate' '-q' '11025'}
	. q{ | 'nice' '-n' '15' '/usr/bin/perl' '-I' '/p' '-MPlugins::Waveform::Wave' '-e' 'Plugins::Waveform::Wave::main()' '--' '/t/o.json'}, 'command';
unlike $C->can('build')->(item => { file => '/m/a.flac' }, out => 'o', sox => 's', perl => 'p', root => 'r'), qr/trim/, 'no trim';

# gone: a deleted file, but not an unmounted disk or a file outside the music folders
{
	my $gone = $C->can('gone');
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	mkdir "$dir/$_" for 'music', 'empty';
	my $name = "$dir/music/\xc5\xbd.flac";    # UTF-8 bytes
	for my $f ("$dir/music/a.flac", $name) { open my $fh, '>', $f or die; close $fh }
	my @dirs = ("$dir/empty", "$dir/music/", "$dir/off");
	is $gone->("$dir/music/a.flac", @dirs), 0, 'gone: the file is there';
	is $gone->("$dir/music/x/b.flac", @dirs), 1, 'gone: deleted with its folder';
	is $gone->("$dir/empty/b.flac", @dirs), 0, 'gone: empty music folder (not mounted)';
	is $gone->("$dir/off/b.flac", @dirs), 0, 'gone: no music folder';
	is $gone->("$dir/other/b.flac", @dirs), 0, 'gone: outside the music folders';
	is $gone->("$dir/music/a.flac/b.flac", @dirs), 0, 'gone: another error';
	is $gone->(undef, @dirs), 0, 'gone: no file';
	utf8::upgrade(my $flagged = $name);
	is $gone->($flagged, @dirs), 0, 'gone: accented name with the utf8 flag is there';
}

done_testing;

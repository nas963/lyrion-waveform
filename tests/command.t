use strict;
use warnings;
use Test::More;

use_ok('Plugins::Waveform::Command');
my $C = 'Plugins::Waveform::Command';

is_deeply $C->can('parse_url')->('file:///music/A%20B/01%20-%20x.flac'), { file => '/music/A B/01 - x.flac' }, 'obican fajl';
is_deeply $C->can('parse_url')->('file:///m/x.ape#1006.36-1019.68'), { file => '/m/x.ape', start => 1006.36, end => 1019.68 }, 'cue deo';
is_deeply $C->can('parse_url')->('file:///m/x.flac#300-'), { file => '/m/x.flac', start => 300 }, 'cue do kraja';
is $C->can('parse_url')->('qobuz://123.flac'), undef, 'nije fajl';
is $C->can('parse_url')->('file:///m/x.flac#abc'), undef, 'los fragment';

is $C->can('type_for_file')->('/a/B.FLAC'), 'flc', 'ekstenzija';
is $C->can('type_for_file')->('/a/b.m4a'), 'mp4', 'm4a ide preko faad';
is $C->can('type_for_file')->('/a/b.wma'), undef, 'nepodrzano';

my $it = $C->can('item')->(url => 'file:///m/a.dsf', mtime => 5, size => 6, id => 7);
is_deeply $it, { file => '/m/a.dsf', url => 'file:///m/a.dsf', mtime => 5, size => 6, type => 'dsf', id => 7 }, 'item';
is $C->can('item')->(url => 'file:///m/a.flac#1-2', type => 'wvpx'), undef, 'DSD WavPack nije podrzan';
is $C->can('item')->(url => 'file:///m/a.wma'), undef, 'nepodrzana ekstenzija';
is $C->can('item')->(url => 'file:///m/a.m4a#1-2', type => 'alc')->{type}, 'alc', 'tip iz biblioteke ima prednost';

# tipovi zavise od programa koji postoje
my @all = $C->can('types')->({ faad => 1, mac => 1, wvunpack => 1 });
is scalar @all, 13, 'svi tipovi';
my @some = $C->can('types')->({ mac => 1 });
ok !(grep { $_ eq 'alc' || $_ eq 'wvp' } @some), 'bez faad i wvunpack';
ok((grep { $_ eq 'ape' } @some), 'ape sa mac');

# dekoder ispred sox-a
my %dec = (faad => '/b/faad', mac => '/b/mac', wvunpack => '/b/wvunpack');
my %b = (out => '/o.json', sox => '/b/sox', perl => 'perl', root => '/p', decoders => \%dec);
like $C->can('build')->(%b, item => { file => '/m/a.m4a', type => 'alc', start => 10, end => 20 }),
	qr{^'/b/faad' '-q' '-w' '-f' '1' '/m/a.m4a' \| '/b/sox' '-V1' '-D' '--ignore-length' '-t' 'wav' '-' '-t' 'wav' .* 'trim' '10' '=20' \| }, 'ALAC: faad | sox (cue preko trim)';
like $C->can('build')->(%b, item => { file => '/m/a.ape', type => 'ape' }), qr{^'/b/mac' '/m/a.ape' '-' '-d' \| '/b/sox' '-V1' '-D' '--ignore-length'}, 'APE: mac';
like $C->can('build')->(%b, item => { file => '/m/a.wv', type => 'wvp' }), qr{^'/b/wvunpack' '/m/a.wv' '-wq' '-o' '-' \| }, 'WavPack: wvunpack';
like $C->can('build')->(%b, item => { file => '/m/a.dsf', type => 'dsf' }), qr{'-c' '2' '-' 'rate' '-m' '88200' 'sinc' '-24k' \| }, 'DSD: u PCM 88.2 kHz do 24 kHz';
unlike $C->can('build')->(%b, item => { file => '/m/a.flac', type => 'flc' }), qr{'rate' '-m'}, 'PCM u izvornoj frekvenciji';
like $C->can('build')->(%b, item => { file => '/m/a.flac', type => 'flc' }, python => '/usr/bin/python3'),
	qr{ \| '/usr/bin/python3' '-I' '/p/Plugins/Waveform/dr.py' '/o.json.dr' \| }, 'DR: python sa numpy-jem';
ok !eval { $C->can('build')->(%b, decoders => {}, item => { file => '/m/a.ape', type => 'ape' }); 1 }, 'bez programa: greska';

# 32-bit FLAC: the system flac (1.4+) decodes, LMS's sox would lose sync
like $C->can('build')->(%b, decoders => { %dec, flac => '/usr/bin/flac' }, item => { file => '/m/32.flac', type => 'flc', bits => 32, start => 5 }),
	qr{^'/usr/bin/flac' '-d' '-c' '-s' '--' '/m/32.flac' \| '/b/sox' '-V1' '-D' '--ignore-length' '-t' 'wav' '-' .* 'trim' '5' \| }, '32-bit FLAC: flac | sox';
unlike $C->can('build')->(%b, decoders => { %dec, flac => '/usr/bin/flac' }, item => { file => '/m/24.flac', type => 'flc', bits => 24 }),
	qr{/usr/bin/flac}, '24-bit FLAC: sox reads it';
ok !eval { $C->can('build')->(%b, item => { file => '/m/32.flac', type => 'flc', bits => 32 }); 1 }, '32-bit FLAC without flac: error';
like $@, qr/32-bit FLAC needs the flac program 1\.4 or newer/, '32-bit FLAC without flac: reason';
is $C->can('item')->(url => 'file:///m/a.flac', type => 'flc', bits => 32)->{bits}, 32, 'item: bits';
ok !exists $C->can('item')->(url => 'file:///m/a.flac', type => 'flc')->{bits}, 'item: no bits';

my $cmd = $C->can('build')->(item => { file => "/m/it's.flac", start => 12.5, end => 200 }, out => '/t/o.json',
	sox => '/b/sox', perl => '/usr/bin/perl', root => '/p', nice => [ 'nice', '-n', '15' ]);
is $cmd, q{'nice' '-n' '15' '/b/sox' '-V1' '-D' '/m/it'\''s.flac' '-t' 'wav' '-e' 'signed' '-b' '16' '-c' '2' '-' 'trim' '12.5' '=200'}
	. q{ | 'nice' '-n' '15' '/usr/bin/perl' '-I' '/p' '-MPlugins::Waveform::DR' '-e' 'Plugins::Waveform::DR::main()' '--' '/t/o.json.dr'}
	. q{ | 'nice' '-n' '15' '/b/sox' '-V1' '--ignore-length' '-t' 'wav' '-' '-t' 'raw' '-e' 'signed' '-b' '16' '-c' '1' '-' 'lowpass' '10000' 'rate' '-q' '11025'}
	. q{ | 'nice' '-n' '15' '/usr/bin/perl' '-I' '/p' '-MPlugins::Waveform::Wave' '-e' 'Plugins::Waveform::Wave::main()' '--' '/t/o.json'}, 'komanda';
unlike $C->can('build')->(item => { file => '/m/a.flac' }, out => 'o', sox => 's', perl => 'p', root => 'r'), qr/trim/, 'bez trim';

done_testing;

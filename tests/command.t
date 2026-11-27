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
is $C->can('type_for_file')->('/a/b.m4a'), undef, 'nepodrzano';

my $it = $C->can('item')->(url => 'file:///m/a.dsf', mtime => 5, size => 6, id => 7);
is_deeply $it, { file => '/m/a.dsf', url => 'file:///m/a.dsf', mtime => 5, size => 6, type => 'dsf', id => 7 }, 'item';
is $C->can('item')->(url => 'file:///m/a.flac#1-2', type => 'alc'), undef, 'tip iz biblioteke koji sox ne cita';
is $C->can('item')->(url => 'file:///m/a.m4a'), undef, 'nepodrzana ekstenzija';

my $cmd = $C->can('build')->(item => { file => "/m/it's.flac", start => 12.5, end => 200 }, out => '/t/o.json',
	sox => '/b/sox', perl => '/usr/bin/perl', root => '/p', nice => [ 'nice', '-n', '15' ]);
is $cmd, q{set -o pipefail; 'nice' '-n' '15' '/b/sox' '-V1' '/m/it'\''s.flac' '-t' 'raw' '-e' 'signed' '-b' '16' '-c' '1' '-' 'trim' '12.5' '=200' 'rate' '-q' '11025'}
	. q{ | 'nice' '-n' '15' '/usr/bin/perl' '-I' '/p' '-MPlugins::Waveform::Wave' '-e' 'Plugins::Waveform::Wave::main()' '--' '/t/o.json'}, 'komanda';
unlike $C->can('build')->(item => { file => '/m/a.flac' }, out => 'o', sox => 's', perl => 'p', root => 'r'), qr/trim/, 'bez trim';

done_testing;

use strict;
use warnings;
use Test::More;
use File::Temp ();

BEGIN { eval { require DBD::SQLite; 1 } or plan skip_all => 'nema DBD::SQLite' }
use_ok('Plugins::Waveform::Store');

my $d = File::Temp::tempdir(CLEANUP => 1);
my $s = Plugins::Waveform::Store->new("$d/w.db");
my $u = 'file:///m/a%20b.flac#1-2';
is $s->get($u), undef, 'prazno';
ok !$s->fresh($u, 1, 2), 'nije obradjeno';
$s->put($u, 1, 2, { peak => [ 0, 500, 1000, 1200 ], rms => [ 1, 2, 3, -4 ] });
is_deeply $s->get($u), { points => 4, peak => [ 0, 500, 1000, 1000 ], rms => [ 1, 2, 3, 0 ] }, 'talas (0..1000)';
ok $s->fresh($u, 1, 2), 'sveze';
ok !$s->fresh($u, 9, 2), 'promenjen mtime';
ok !$s->fresh($u, 1, 3), 'promenjena velicina';

$s->fail('file:///m/x.dsf', 1, 2, 1000);
is $s->get('file:///m/x.dsf'), undef, 'neuspeh nema talas';
ok $s->fresh('file:///m/x.dsf', 1, 2, 1000 + 3600), 'neuspeh se ne ponavlja odmah';
ok !$s->fresh('file:///m/x.dsf', 1, 2, 1000 + 8 * 86400), 'posle 7 dana ponovo';
is_deeply $s->counts, { ok => 1, failed => 1 }, 'brojevi';

$s->close;
$s = Plugins::Waveform::Store->new("$d/w.db");
ok $s->get($u), 'posle ponovnog otvaranja';

# baza iz starije verzije (user_version 0): talasi se brisu jednom
$s->close;
{ my $dbh = DBI->connect("dbi:SQLite:dbname=$d/w.db", '', '', { RaiseError => 1 }); $dbh->do('PRAGMA user_version = 1'); $dbh->disconnect }
$s = Plugins::Waveform::Store->new("$d/w.db");
is $s->get($u), undef, 'stara verzija racunanja: obrisano';
$s->put($u, 1, 2, { peak => [1], rms => [1] });
$s->close;
$s = Plugins::Waveform::Store->new("$d/w.db");
ok $s->get($u), 'nova verzija ostaje';
$s->clear;
is_deeply $s->counts, { ok => 0, failed => 0 }, 'clear';

# talas strima (waveform put): provera ulaza
my $pw = Plugins::Waveform::Store::parse_wave(join(',', (500) x 400), join(',', (250) x 400));
is $pw->{points}, 400, 'parse_wave: 400 tacaka';
is $pw->{peak}[0], 500, 'parse_wave: vrednost';
is Plugins::Waveform::Store::parse_wave('1,2', '1,2'), undef, 'parse_wave: premalo tacaka';
is Plugins::Waveform::Store::parse_wave(join(',', (1) x 60), join(',', (1) x 61)), undef, 'parse_wave: razlicita duzina';
is Plugins::Waveform::Store::parse_wave(join(',', (1001) x 60), join(',', (1) x 60)), undef, 'parse_wave: preko 1000';
is Plugins::Waveform::Store::parse_wave('a,b', 'c'), undef, 'parse_wave: nisu brojevi';
$s->put('qobuz://1.flac', 0, 0, $pw);
is $s->get('qobuz://1.flac')->{rms}[399], 250, 'talas strima upisan';

done_testing;

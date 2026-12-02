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
is_deeply $s->counts, { ok => 1, failed => 1, dr => 0, drv => 1 }, 'brojevi';

# failure reasons for the settings page
$s->fail('file:///m/y.wv', 1, 2, 2000, "wvunpack: not compatible\n" . ('x' x 600));
my $f = $s->failures;
is scalar @$f, 2, 'failures: both';
is $f->[0]{url}, 'file:///m/y.wv', 'failures: newest first';
like $f->[0]{error}, qr/\Awvunpack: not compatible/, 'failures: reason';
is length $f->[0]{error}, 500, 'failures: reason cut at 500 characters';
is $f->[1]{error}, undef, 'failures: older entry without a reason';
is scalar @{ $s->failures(1) }, 1, 'failures: limit';
is $s->retry_failed, 2, 'retry_failed: count';
is_deeply $s->failures, [], 'retry_failed: none left';
ok !$s->fresh('file:///m/x.dsf', 1, 2, 2000), 'retry_failed: track is tried again';
$s->fail('file:///m/x.dsf', 1, 2, 1000);

# dinamicki opseg uz talas
my $d1 = 'file:///m/dr.flac';
$s->put($d1, 1, 2, { peak => [1], rms => [1], dr => { dr => 11.46, peak => -0.3 } });
is $s->get($d1)->{dr}, 11.46, 'DR upisan';
is $s->get($d1)->{dr_peak}, -0.3, 'vrh u dBFS';
ok $s->fresh($d1, 1, 2), 'talas sa DR-om je svez';
is_deeply $s->drs($d1, $u, 'file:///nema'), { $d1 => 11.46 }, 'drs: samo izmereni';
is Plugins::Waveform::Store::album_dr(11.46, 12.5, 9.4), 11, 'album: prosek zaokruzenih (11 + 13 + 9) / 3';
is Plugins::Waveform::Store::album_dr(), undef, 'album bez pesama';
is_deeply $s->counts, { ok => 2, failed => 1, dr => 1, drv => 2 }, 'brojevi sa DR-om';
$s->put('qobuz://2.flac', 0, 0, { peak => [1], rms => [1] }, undef, drv => 0);
is $s->counts->{drv}, 2, 'strim nije prosao merenje DR-a';

$s->close;
$s = Plugins::Waveform::Store->new("$d/w.db");
ok $s->get($u), 'posle ponovnog otvaranja';

# baza iz starije verzije (user_version 0): talasi se brisu jednom
$s->close;
{ my $dbh = DBI->connect("dbi:SQLite:dbname=$d/w.db", '', '', { RaiseError => 1 }); $dbh->do('PRAGMA user_version = 1'); $dbh->disconnect }
$s = Plugins::Waveform::Store->new("$d/w.db");
is $s->get($u), undef, 'stara verzija racunanja: obrisano';
$s->close;
# baza iz 0.5 (bez kolona za DR): talasi ostaju, ali se racunaju ponovo (sa DR-om)
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$d/old.db", '', '', { RaiseError => 1 });
	$dbh->do('CREATE TABLE waves (url TEXT PRIMARY KEY, mtime INTEGER, size INTEGER, ok INTEGER NOT NULL, points INTEGER, peak BLOB, rms BLOB, updated INTEGER NOT NULL)');
	$dbh->do("INSERT INTO waves VALUES ('file:///o.flac', 1, 2, 1, 1, ?, ?, 5)", undef, pack('n', 7), pack('n', 6));
	$dbh->do('PRAGMA user_version = 2');
	$dbh->disconnect;
}
$s = Plugins::Waveform::Store->new("$d/old.db");
is $s->get('file:///o.flac')->{rms}[0], 6, '0.5 baza: talas ostaje';
ok !$s->fresh('file:///o.flac', 1, 2), '0.5 baza: DR jos nije meren, racuna se ponovo';
$s->close;
$s = Plugins::Waveform::Store->new("$d/w.db");
$s->put($u, 1, 2, { peak => [1], rms => [1] });
$s->close;
$s = Plugins::Waveform::Store->new("$d/w.db");
ok $s->get($u), 'nova verzija ostaje';
$s->clear;
is_deeply $s->counts, { ok => 0, failed => 0, dr => 0, drv => 0 }, 'clear';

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

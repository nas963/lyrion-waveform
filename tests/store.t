use strict;
use warnings;
use Test::More;
use File::Temp ();

BEGIN { eval { require DBD::SQLite; 1 } or plan skip_all => 'no DBD::SQLite' }
use_ok('Plugins::Waveform::Store');

my $d = File::Temp::tempdir(CLEANUP => 1);
my $s = Plugins::Waveform::Store->new("$d/w.db");
my $u = 'file:///m/a%20b.flac#1-2';
is $s->get($u), undef, 'empty';
ok !$s->fresh($u, 1, 2), 'not done yet';
$s->put($u, 1, 2, { peak => [ 0, 500, 1000, 1200 ], rms => [ 1, 2, 3, -4 ] });
is_deeply $s->get($u), { points => 4, peak => [ 0, 500, 1000, 1000 ], rms => [ 1, 2, 3, 0 ] }, 'waveform (0..1000)';
ok $s->fresh($u, 1, 2), 'fresh';
ok !$s->fresh($u, 9, 2), 'mtime changed';
ok !$s->fresh($u, 1, 3), 'size changed';

$s->fail('file:///m/x.dsf', 1, 2, 1000);
is $s->get('file:///m/x.dsf'), undef, 'a failure has no waveform';
ok $s->fresh('file:///m/x.dsf', 1, 2, 1000 + 3600), 'a failure is not retried at once';
ok !$s->fresh('file:///m/x.dsf', 1, 2, 1000 + 8 * 86400), 'again after 7 days';
is_deeply $s->counts, { ok => 1, failed => 1, dr => 0, drv => 1 }, 'counts';

# the settings page queries use indexes, not the table with the blobs
{
	my $plan = sub { join ' ', map { $_->[-1] } @{ $s->{dbh}->selectall_arrayref("EXPLAIN QUERY PLAN $_[0]", undef, @_[1 .. $#_]) } };
	like $plan->("SELECT COALESCE(SUM(ok = 1), 0), COALESCE(SUM(ok = 0), 0), COALESCE(SUM(ok = 1 AND dr IS NOT NULL), 0),"
		. " COALESCE(SUM(ok = 1 AND drv >= ?), 0) FROM waves WHERE url LIKE 'file:%'", 1),
		qr/COVERING INDEX waves_stat/, 'counts: covering index';
	like $plan->('SELECT url, error, updated FROM waves WHERE ok = 0 ORDER BY updated DESC, url LIMIT ?', 100),
		qr/INDEX waves_fail/, 'failures: index';
	ok Plugins::Waveform::Store->new("$d/w.db"), 'opening again (indexes exist)';
}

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

# dynamic range with the waveform
my $d1 = 'file:///m/dr.flac';
$s->put($d1, 1, 2, { peak => [1], rms => [1], dr => { dr => 11.46, peak => -0.3 } });
is $s->get($d1)->{dr}, 11.46, 'DR stored';
is $s->get($d1)->{dr_peak}, -0.3, 'peak in dBFS';
ok $s->fresh($d1, 1, 2), 'a waveform with DR is fresh';
is_deeply $s->drs($d1, $u, 'file:///none'), { $d1 => 11.46 }, 'drs: only the measured ones';
is Plugins::Waveform::Store::album_dr(11.46, 12.5, 9.4), 11, 'album: average of the rounded values (11 + 13 + 9) / 3';
is Plugins::Waveform::Store::album_dr(), undef, 'album without tracks';
is_deeply $s->counts, { ok => 2, failed => 1, dr => 1, drv => 2 }, 'counts with DR';
$s->put('qobuz://2.flac', 0, 0, { peak => [1], rms => [1] }, undef, drv => 0);
is $s->counts->{ok}, 2, 'a stream waveform is not counted (only local files)';

$s->close;
$s = Plugins::Waveform::Store->new("$d/w.db");
ok $s->get($u), 'after reopening';

# database from an older version (old user_version): the waveforms are deleted once
$s->close;
{ my $dbh = DBI->connect("dbi:SQLite:dbname=$d/w.db", '', '', { RaiseError => 1 }); $dbh->do('PRAGMA user_version = 1'); $dbh->disconnect }
$s = Plugins::Waveform::Store->new("$d/w.db");
is $s->get($u), undef, 'old computation version: deleted';
$s->close;
# database from 0.5 (no DR columns): the waveforms stay, but are computed again (with DR)
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$d/old.db", '', '', { RaiseError => 1 });
	$dbh->do('CREATE TABLE waves (url TEXT PRIMARY KEY, mtime INTEGER, size INTEGER, ok INTEGER NOT NULL, points INTEGER, peak BLOB, rms BLOB, updated INTEGER NOT NULL)');
	$dbh->do("INSERT INTO waves VALUES ('file:///o.flac', 1, 2, 1, 1, ?, ?, 5)", undef, pack('n', 7), pack('n', 6));
	$dbh->do('PRAGMA user_version = 2');
	$dbh->disconnect;
}
$s = Plugins::Waveform::Store->new("$d/old.db");
is $s->get('file:///o.flac')->{rms}[0], 6, '0.5 database: the waveform stays';
ok !$s->fresh('file:///o.flac', 1, 2), '0.5 database: DR not measured yet, computed again';
$s->close;
$s = Plugins::Waveform::Store->new("$d/w.db");
$s->put($u, 1, 2, { peak => [1], rms => [1] });
$s->close;
$s = Plugins::Waveform::Store->new("$d/w.db");
ok $s->get($u), 'the new version stays';
$s->clear;
is_deeply $s->counts, { ok => 0, failed => 0, dr => 0, drv => 0 }, 'clear';

# prune: local files that left the library go, streams stay; refused when too many would go
{
	my $p = Plugins::Waveform::Store->new("$d/p.db");
	$p->put("file:///p/$_.flac", 1, 2, { peak => [1], rms => [1] }) for 1 .. 20;
	$p->fail('file:///p/bad.flac', 1, 2, 1000);
	$p->put('qobuz://9.flac', 0, 0, { peak => [1], rms => [1] });
	my %lib = map { ("file:///p/$_.flac" => undef) } 1 .. 19;
	is $p->prune(\%lib), 2, 'prune: a removed file and a failure of a removed file';
	ok !$p->get('file:///p/20.flac'), 'prune: waveform gone';
	ok $p->get('file:///p/1.flac'), 'prune: library track kept';
	ok $p->get('qobuz://9.flac'), 'prune: stream kept';
	is $p->counts->{ok}, 19, 'counts after prune';
	is $p->prune(\%lib), 0, 'prune: nothing more';
	is $p->prune({}), -1, 'prune: an empty library deletes nothing';
	$p->put("file:///q/$_.flac", 1, 2, { peak => [1], rms => [1] }) for 1 .. 30;
	is $p->prune(\%lib), -1, 'prune: refused when more than 20% would go';
	is $p->counts->{ok}, 49, '...and everything stays';
	$p->close;
}

# forget_failure: only a failure goes, a waveform stays
{
	my $p = Plugins::Waveform::Store->new("$d/g.db");
	$p->fail('file:///g/bad.flac', 1, 2, 1000);
	$p->put('file:///g/ok.flac', 1, 2, { peak => [1], rms => [1] });
	is $p->forget_failure('file:///g/bad.flac'), 1, 'forget_failure: failure removed';
	is $p->forget_failure('file:///g/ok.flac'), 0, 'forget_failure: a waveform stays';
	is_deeply [ @{ $p->counts }{qw(ok failed)} ], [ 1, 0 ], 'counts after forget_failure';
	$p->close;
}

# stream waveform (waveform put): input checks
my $pw = Plugins::Waveform::Store::parse_wave(join(',', (500) x 400), join(',', (250) x 400));
is $pw->{points}, 400, 'parse_wave: 400 points';
is $pw->{peak}[0], 500, 'parse_wave: value';
is Plugins::Waveform::Store::parse_wave('1,2', '1,2'), undef, 'parse_wave: too few points';
is Plugins::Waveform::Store::parse_wave(join(',', (1) x 60), join(',', (1) x 61)), undef, 'parse_wave: different lengths';
is Plugins::Waveform::Store::parse_wave(join(',', (1001) x 60), join(',', (1) x 60)), undef, 'parse_wave: over 1000';
is Plugins::Waveform::Store::parse_wave('a,b', 'c'), undef, 'parse_wave: not numbers';
$s->put('qobuz://1.flac', 0, 0, $pw);
is $s->get('qobuz://1.flac')->{rms}[399], 250, 'stream waveform stored';

done_testing;

package Plugins::Waveform::Store;

# Waveform database (SQLite, a separate file in the LMS cache folder, not library.db). The key is the LMS
# track url (file:///...#start-end for tracks from a cue sheet); the file's mtime and size from the library
# are stored with the waveform, so it is computed again when the file changes. A failed attempt is kept (ok = 0)
# so the scan does not keep retrying a file sox cannot read; it is retried after RETRY_FAILED.
#
# Values 0..1000 are stored as 16-bit numbers (pack 'n*'): 400 points = 800 B per array.
# A local file's waveform comes with the dynamic range (dr, dB; dr_peak, dBFS) and the version of its
# computation (drv): a track whose DR is not measured yet (waveform from before 0.6.0) is not "fresh", so
# the scan does it again; the waveform stays in the database until the new one is stored.

use strict;
use warnings;

use DBI ();

use constant RETRY_FAILED => 7 * 86400;
# computation version: when it changes (0.4.0: lowpass before the conversion, DSD was wrong before), all
# waveforms are deleted and computed again
use constant VERSION => 2;
use constant DR_VERSION => 1;

sub new {
	my ($class, $file) = @_;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$file", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 }) or die "$file: $DBI::errstr\n";
	$dbh->do('PRAGMA journal_mode = WAL');
	$dbh->do('PRAGMA synchronous = NORMAL');
	$dbh->do('CREATE TABLE IF NOT EXISTS waves (url TEXT PRIMARY KEY, mtime INTEGER, size INTEGER,
		ok INTEGER NOT NULL, points INTEGER, peak BLOB, rms BLOB, updated INTEGER NOT NULL)');
	my %col = map { $_->[1] => 1 } @{ $dbh->selectall_arrayref('PRAGMA table_info(waves)') };
	$dbh->do('ALTER TABLE waves ADD COLUMN dr REAL') unless $col{dr};
	$dbh->do('ALTER TABLE waves ADD COLUMN dr_peak REAL') unless $col{dr_peak};
	$dbh->do('ALTER TABLE waves ADD COLUMN drv INTEGER NOT NULL DEFAULT 0') unless $col{drv};
	$dbh->do('ALTER TABLE waves ADD COLUMN error TEXT') unless $col{error};    # 0.6.5: why a track failed
	# 0.6.10: the settings page counts and lists failures on every load. Without these indexes both queries
	# read the whole table with the waveform blobs (hundreds of MB on a large library), from disk when the
	# page cache is busy. waves_stat covers counts(), waves_fail covers failures().
	$dbh->do('CREATE INDEX IF NOT EXISTS waves_stat ON waves (ok, drv, dr, url)');
	$dbh->do('CREATE INDEX IF NOT EXISTS waves_fail ON waves (ok, updated)');
	my ($v) = $dbh->selectrow_array('PRAGMA user_version');
	if (($v // 0) < VERSION) {
		$dbh->do('DELETE FROM waves');
		$dbh->do('PRAGMA user_version = ' . VERSION);
	}
	return bless { dbh => $dbh, file => $file }, $class;
}

sub close { my $s = shift; $s->{dbh}->disconnect if $s->{dbh}; delete $s->{dbh}; return }

sub _n { defined $_[0] && $_[0] =~ /^-?\d+(?:\.\d+)?\z/ ? int $_[0] : 0 }

# get($url) -> { points, peak, rms[, dr, dr_peak] } or undef (none, or a failed attempt)
sub get {
	my ($s, $url) = @_;
	my $r = $s->{dbh}->selectrow_hashref('SELECT ok, points, peak, rms, dr, dr_peak FROM waves WHERE url = ?', undef, $url);
	return undef unless $r && $r->{ok} && defined $r->{peak} && defined $r->{rms};
	my @peak = unpack 'n*', $r->{peak};
	my @rms  = unpack 'n*', $r->{rms};
	return undef unless @peak && @peak == @rms;
	return { points => scalar @peak, peak => \@peak, rms => \@rms,
		(defined $r->{dr} ? (dr => $r->{dr} + 0) : ()), (defined $r->{dr_peak} ? (dr_peak => $r->{dr_peak} + 0) : ()) };
}

# drs(@urls) -> { url => dr } for the tracks whose DR is measured
sub drs {
	my ($s, @urls) = @_;
	my %dr;
	my $sth = $s->{dbh}->prepare('SELECT dr FROM waves WHERE url = ? AND ok = 1 AND dr IS NOT NULL');
	for my $u (@urls) {
		my ($v) = $s->{dbh}->selectrow_array($sth, undef, $u);
		$dr{$u} = $v + 0 if defined $v;
	}
	return \%dr;
}

# album_dr(@track_drs) -> rounded average of the rounded values (as in the "DR Meter"), or undef
sub album_dr {
	my @v = grep { defined } @_ or return undef;
	my $sum = 0;
	$sum += int($_ + 0.5) for @v;
	return int($sum / @v + 0.5);
}

# fresh($url, $mtime, $size) -> 1 if the track is already done for this file (waveform, or a recent failure)
sub fresh {
	my ($s, $url, $mtime, $size, $now) = @_;
	my $r = $s->{dbh}->selectrow_arrayref('SELECT mtime, size, ok, updated, drv FROM waves WHERE url = ?', undef, $url)
		or return 0;
	return 0 unless _n($r->[0]) == _n($mtime) && _n($r->[1]) == _n($size);
	return $r->[4] >= DR_VERSION ? 1 : 0 if $r->[2];
	return (($now // time) - ($r->[3] // 0)) < RETRY_FAILED ? 1 : 0;
}

# put($url, $mtime, $size, { peak, rms[, dr => { dr, peak }] }[, $now][, drv => 0]): a local file's waveform
# (from the Worker) has been through the DR measurement (drv = DR_VERSION, also when DR could not be measured,
# e.g. silence); a stream's waveform (waveform put) has no DR (drv => 0)
sub put {
	my ($s, $url, $mtime, $size, $w, $now, %o) = @_;
	my $clip = sub { map { my $v = int($_ // 0); $v < 0 ? 0 : $v > 1000 ? 1000 : $v } @{ $_[0] } };
	my $dr = ref $w->{dr} eq 'HASH' ? $w->{dr} : {};
	$s->{dbh}->do('INSERT OR REPLACE INTO waves (url, mtime, size, ok, points, peak, rms, updated, dr, dr_peak, drv)'
		. ' VALUES (?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?)',
		undef, $url, _n($mtime), _n($size), scalar @{ $w->{rms} },
		pack('n*', $clip->($w->{peak})), pack('n*', $clip->($w->{rms})), $now // time,
		$dr->{dr}, $dr->{peak}, $o{drv} // DR_VERSION);
	return 1;
}

# fail($url, $mtime, $size[, $now][, $error]): a failed attempt, with the error text (sox or decoder stderr)
sub fail {
	my ($s, $url, $mtime, $size, $now, $error) = @_;
	$error = substr($error, 0, 500) if defined $error;
	$s->{dbh}->do('INSERT OR REPLACE INTO waves (url, mtime, size, ok, updated, error) VALUES (?, ?, ?, 0, ?, ?)',
		undef, $url, _n($mtime), _n($size), $now // time, $error);
	return 1;
}

# failures([$limit]) -> [ { url, error, updated } ], newest first (settings page)
sub failures {
	my ($s, $limit) = @_;
	return $s->{dbh}->selectall_arrayref('SELECT url, error, updated FROM waves WHERE ok = 0 ORDER BY updated DESC, url LIMIT ?',
		{ Slice => {} }, $limit // 100);
}

# forget_failure($url) -> 1 if there was a failure of this track (its file is deleted); a waveform stays
sub forget_failure { return $_[0]{dbh}->do('DELETE FROM waves WHERE url = ? AND ok = 0', undef, $_[1]) + 0 }

# retry_failed() -> number of failures forgotten, so the scan tries those tracks again
sub retry_failed { return $_[0]{dbh}->do('DELETE FROM waves WHERE ok = 0') + 0 }

# parse_wave("1,2,3", "1,2,3") -> { points, peak, rms } or undef: the same number of points (50..2000),
# whole numbers 0..1000
sub parse_wave {
	my ($peak, $rms) = @_;
	my @w;
	for my $t ($peak, $rms) {
		return undef unless defined $t && $t =~ /\A\d{1,4}(?:,\d{1,4})*\z/;
		my @v = split /,/, $t;
		return undef if grep { $_ > 1000 } @v;
		push @w, \@v;
	}
	my $n = @{ $w[0] };
	return undef unless $n >= 50 && $n <= 2000 && $n == @{ $w[1] };
	return { points => $n, peak => $w[0], rms => $w[1] };
}

# counts -> { ok, failed, dr (waveforms with a measured DR), drv (waveforms that went through the DR measurement) }
# Only local files are counted (file: urls), so the numbers compare with the library total; waveforms of streams
# (recorded by VU Meter) are kept but not counted.
sub counts {
	my ($s) = @_;
	my ($ok, $bad, $dr, $drv) = $s->{dbh}->selectrow_array('SELECT COALESCE(SUM(ok = 1), 0), COALESCE(SUM(ok = 0), 0),'
		. ' COALESCE(SUM(ok = 1 AND dr IS NOT NULL), 0), COALESCE(SUM(ok = 1 AND drv >= ?), 0) FROM waves'
		. " WHERE url LIKE 'file:%'", undef, DR_VERSION);
	return { ok => $ok + 0, failed => $bad + 0, dr => $dr + 0, drv => $drv + 0 };
}

# prune(\%library_urls) -> number of rows deleted: waveforms and failures of local files that are no longer in
# the library (a file that was removed, renamed or moved). Streams are left alone. Nothing is deleted when the
# library looks empty or when more than PRUNE_MAX of the local rows would go (an unmounted disk, a library in the
# middle of a rebuild): then it returns -1 and the rows stay until a later scan.
use constant PRUNE_MAX => 0.2;

sub prune {
	my ($s, $lib) = @_;
	return -1 unless $lib && %$lib;
	my $urls = $s->{dbh}->selectcol_arrayref("SELECT url FROM waves WHERE url LIKE 'file:%'");
	my @gone = grep { !exists $lib->{$_} } @$urls;
	return 0 unless @gone;
	return -1 if @gone > 10 && @gone > PRUNE_MAX * @$urls;
	my $sth = $s->{dbh}->prepare('DELETE FROM waves WHERE url = ?');
	$s->{dbh}->begin_work;
	$sth->execute($_) for @gone;
	$s->{dbh}->commit;
	return scalar @gone;
}

# clear(): deletes all waveforms (settings: "compute again")
sub clear { $_[0]{dbh}->do('DELETE FROM waves'); return 1 }

1;

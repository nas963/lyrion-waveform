package Plugins::Waveform::Store;

# Baza talasa (SQLite, poseban fajl u LMS kes folderu, ne library.db). Kljuc je LMS url pesme
# (file:///...#start-end za pesme iz cue fajla); uz talas se cuvaju mtime i velicina fajla iz
# biblioteke, pa se talas racuna ponovo kad se fajl promeni. Neuspeo pokusaj se pamti (ok = 0)
# da skeniranje ne bi stalno ponavljalo fajl koji sox ne cita; ponavlja se posle RETRY_FAILED.
#
# Vrednosti 0..1000 se cuvaju kao 16-bitni brojevi (pack 'n*'): 400 tacaka = 800 B po nizu.
# Uz talas lokalnog fajla ide i dinamicki opseg (dr, dB; dr_peak, dBFS) i verzija njegovog racunanja
# (drv): pesma kojoj DR jos nije meren (talas iz verzije pre 0.6.0) nije "sveza", pa je skeniranje
# obradi ponovo; talas ostaje u bazi dok se ne upise novi.

use strict;
use warnings;

use DBI ();

use constant RETRY_FAILED => 7 * 86400;
# verzija racunanja: kad se promeni (0.4.0: lowpass pre konverzije, DSD je ranije bio pogresan), svi
# talasi se brisu i racunaju ponovo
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
	my ($v) = $dbh->selectrow_array('PRAGMA user_version');
	if (($v // 0) < VERSION) {
		$dbh->do('DELETE FROM waves');
		$dbh->do('PRAGMA user_version = ' . VERSION);
	}
	return bless { dbh => $dbh, file => $file }, $class;
}

sub close { my $s = shift; $s->{dbh}->disconnect if $s->{dbh}; delete $s->{dbh}; return }

sub _n { defined $_[0] && $_[0] =~ /^-?\d+(?:\.\d+)?\z/ ? int $_[0] : 0 }

# get($url) -> { points, peak, rms[, dr, dr_peak] } ili undef (nema, ili neuspeo pokusaj)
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

# drs(@urls) -> { url => dr } za pesme kojima je DR izmeren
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

# album_dr(@dr_pesama) -> zaokruzen prosek zaokruzenih vrednosti (kao "DR Meter"), ili undef
sub album_dr {
	my @v = grep { defined } @_ or return undef;
	my $sum = 0;
	$sum += int($_ + 0.5) for @v;
	return int($sum / @v + 0.5);
}

# fresh($url, $mtime, $size) -> 1 ako je pesma vec obradjena za taj fajl (talas, ili skoriji neuspeh)
sub fresh {
	my ($s, $url, $mtime, $size, $now) = @_;
	my $r = $s->{dbh}->selectrow_arrayref('SELECT mtime, size, ok, updated, drv FROM waves WHERE url = ?', undef, $url)
		or return 0;
	return 0 unless _n($r->[0]) == _n($mtime) && _n($r->[1]) == _n($size);
	return $r->[4] >= DR_VERSION ? 1 : 0 if $r->[2];
	return (($now // time) - ($r->[3] // 0)) < RETRY_FAILED ? 1 : 0;
}

# put($url, $mtime, $size, { peak, rms[, dr => { dr, peak }] }[, $now][, drv => 0]): talas lokalnog fajla
# (iz Worker-a) je prosao i merenje DR-a (drv = DR_VERSION, i kad DR nije mogao da se izmeri, npr.
# tisina); talas strima (waveform put) nema DR (drv => 0)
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

# retry_failed() -> number of failures forgotten, so the scan tries those tracks again
sub retry_failed { return $_[0]{dbh}->do('DELETE FROM waves WHERE ok = 0') + 0 }

# parse_wave("1,2,3", "1,2,3") -> { points, peak, rms } ili undef: isti broj tacaka (50..2000),
# celi brojevi 0..1000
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

# counts -> { ok, failed, dr (talas sa izmerenim DR-om), drv (talas koji je prosao merenje DR-a) }
sub counts {
	my ($s) = @_;
	my ($ok, $bad, $dr, $drv) = $s->{dbh}->selectrow_array('SELECT COALESCE(SUM(ok = 1), 0), COALESCE(SUM(ok = 0), 0),'
		. ' COALESCE(SUM(ok = 1 AND dr IS NOT NULL), 0), COALESCE(SUM(ok = 1 AND drv >= ?), 0) FROM waves', undef, DR_VERSION);
	return { ok => $ok + 0, failed => $bad + 0, dr => $dr + 0, drv => $drv + 0 };
}

# clear(): brise sve talase (podesavanja: "racunaj ponovo")
sub clear { $_[0]{dbh}->do('DELETE FROM waves'); return 1 }

1;

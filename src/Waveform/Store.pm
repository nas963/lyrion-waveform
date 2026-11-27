package Plugins::Waveform::Store;

# Baza talasa (SQLite, poseban fajl u LMS kes folderu, ne library.db). Kljuc je LMS url pesme
# (file:///...#start-end za pesme iz cue fajla); uz talas se cuvaju mtime i velicina fajla iz
# biblioteke, pa se talas racuna ponovo kad se fajl promeni. Neuspeo pokusaj se pamti (ok = 0)
# da skeniranje ne bi stalno ponavljalo fajl koji sox ne cita; ponavlja se posle RETRY_FAILED.
#
# Vrednosti 0..1000 se cuvaju kao 16-bitni brojevi (pack 'n*'): 400 tacaka = 800 B po nizu.

use strict;
use warnings;

use DBI ();

use constant RETRY_FAILED => 7 * 86400;
# verzija racunanja: kad se promeni (0.4.0: lowpass pre konverzije, DSD je ranije bio pogresan), svi
# talasi se brisu i racunaju ponovo
use constant VERSION => 2;

sub new {
	my ($class, $file) = @_;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$file", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 }) or die "$file: $DBI::errstr\n";
	$dbh->do('PRAGMA journal_mode = WAL');
	$dbh->do('PRAGMA synchronous = NORMAL');
	$dbh->do('CREATE TABLE IF NOT EXISTS waves (url TEXT PRIMARY KEY, mtime INTEGER, size INTEGER,
		ok INTEGER NOT NULL, points INTEGER, peak BLOB, rms BLOB, updated INTEGER NOT NULL)');
	my ($v) = $dbh->selectrow_array('PRAGMA user_version');
	if (($v // 0) < VERSION) {
		$dbh->do('DELETE FROM waves');
		$dbh->do('PRAGMA user_version = ' . VERSION);
	}
	return bless { dbh => $dbh, file => $file }, $class;
}

sub close { my $s = shift; $s->{dbh}->disconnect if $s->{dbh}; delete $s->{dbh}; return }

sub _n { defined $_[0] && $_[0] =~ /^-?\d+(?:\.\d+)?\z/ ? int $_[0] : 0 }

# get($url) -> { points, peak, rms } ili undef (nema, ili neuspeo pokusaj)
sub get {
	my ($s, $url) = @_;
	my $r = $s->{dbh}->selectrow_hashref('SELECT ok, points, peak, rms FROM waves WHERE url = ?', undef, $url);
	return undef unless $r && $r->{ok} && defined $r->{peak} && defined $r->{rms};
	my @peak = unpack 'n*', $r->{peak};
	my @rms  = unpack 'n*', $r->{rms};
	return undef unless @peak && @peak == @rms;
	return { points => scalar @peak, peak => \@peak, rms => \@rms };
}

# fresh($url, $mtime, $size) -> 1 ako je pesma vec obradjena za taj fajl (talas, ili skoriji neuspeh)
sub fresh {
	my ($s, $url, $mtime, $size, $now) = @_;
	my $r = $s->{dbh}->selectrow_arrayref('SELECT mtime, size, ok, updated FROM waves WHERE url = ?', undef, $url)
		or return 0;
	return 0 unless _n($r->[0]) == _n($mtime) && _n($r->[1]) == _n($size);
	return 1 if $r->[2];
	return (($now // time) - ($r->[3] // 0)) < RETRY_FAILED ? 1 : 0;
}

sub put {
	my ($s, $url, $mtime, $size, $w, $now) = @_;
	my $clip = sub { map { my $v = int($_ // 0); $v < 0 ? 0 : $v > 1000 ? 1000 : $v } @{ $_[0] } };
	$s->{dbh}->do('INSERT OR REPLACE INTO waves (url, mtime, size, ok, points, peak, rms, updated) VALUES (?, ?, ?, 1, ?, ?, ?, ?)',
		undef, $url, _n($mtime), _n($size), scalar @{ $w->{rms} },
		pack('n*', $clip->($w->{peak})), pack('n*', $clip->($w->{rms})), $now // time);
	return 1;
}

sub fail {
	my ($s, $url, $mtime, $size, $now) = @_;
	$s->{dbh}->do('INSERT OR REPLACE INTO waves (url, mtime, size, ok, updated) VALUES (?, ?, ?, 0, ?)',
		undef, $url, _n($mtime), _n($size), $now // time);
	return 1;
}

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

# counts -> { ok, failed }
sub counts {
	my ($s) = @_;
	my ($ok, $bad) = $s->{dbh}->selectrow_array('SELECT COALESCE(SUM(ok = 1), 0), COALESCE(SUM(ok = 0), 0) FROM waves');
	return { ok => $ok + 0, failed => $bad + 0 };
}

# clear(): brise sve talase (podesavanja: "racunaj ponovo")
sub clear { $_[0]{dbh}->do('DELETE FROM waves'); return 1 }

1;

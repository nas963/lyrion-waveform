package Plugins::Waveform::Plugin;

# Talasni oblik pesama iz lokalne biblioteke (prikaz kao kod Roon-a). Talasi se racunaju unapred, u
# pozadini, za celu biblioteku, i cuvaju u <cachedir>/waveform.db, pa su za lokalne fajlove tu cim pesma
# krene. Pesma koja upravo krece i sledeca u plejlisti imaju prednost ispred skeniranja.
# Racuna se u posebnom procesu niskog prioriteta (nice, ionice) sa LMS-ovim sox-om; zvuk se ne dira.
#
# CLI (JSON-RPC):
#   waveform get url:<url> | track_id:<id>  -> points, peak[], rms[] (0..1000), ili error:not_ready
#   waveform status                         -> done, failed, total, scan, running
#   waveform put url:<url> peak:<a,b,..> rms:<a,b,..>
#                                           upisuje talas pesme koja nije lokalni fajl (strim: Qobuz,
#                                           TIDAL...); salje ga servis VU metra (plugin VUMeter), koji ga
#                                           snimi dok pesma svira od pocetka do kraja
#   waveform ready <url>                    (obavestenje kad je talas upisan; Cast ga prati)
#
# Material Skin: HTML/EN/plugins/Waveform/material/waveform-material.js crta talas umesto trake napretka.
#
# prefs plugin.waveform: scan  1 = skeniraj biblioteku u pozadini

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use File::Path ();
use File::Spec ();
use Scalar::Util ();
use Time::HiRes ();

use Slim::Control::Request;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::Waveform::Command;
use Plugins::Waveform::MaterialBridge;
use Plugins::Waveform::Runner;
use Plugins::Waveform::Store;
use Plugins::Waveform::Worker;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.waveform',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_WAVEFORM',
});

my $prefs = preferences('plugin.waveform');

# Koren za -I pomocnog procesa: folder koji sadrzi Plugins/Waveform.
my $PLUGIN_ROOT = do {
	my $f = File::Spec->rel2abs($INC{'Plugins/Waveform/Plugin.pm'} // __FILE__);
	$f =~ s{/Plugins/Waveform/Plugin\.pm\z}{};
	$f;
};

my ($STORE, $WORKER, $SOX, $TMP, %DEC);
my %TIMERS;

sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);

	$prefs->init({ scan => 1 });

	if (main::WEBUI) {
		require Plugins::Waveform::Settings;
		Plugins::Waveform::Settings->new;
	}

	my $cache = preferences('server')->get('cachedir');
	$TMP = File::Spec->catdir($cache, 'waveform-tmp');
	File::Path::mkpath($TMP) unless -d $TMP;
	unlink glob("$TMP/job-*");
	$STORE = eval { Plugins::Waveform::Store->new(File::Spec->catfile($cache, 'waveform.db')) };
	if (!$STORE) {
		$log->error("baza talasa: $@");
		return;
	}
	$SOX = Slim::Utils::Misc::findbin('sox');
	$log->error('sox nije nadjen: talasi se ne racunaju') unless $SOX;
	for my $p (qw(faad mac wvunpack)) {
		my $bin = Slim::Utils::Misc::findbin($p);
		if ($bin) { $DEC{$p} = $bin } else { $log->warn("$p nije nadjen: ti formati se preskacu") }
	}

	my @nice = ('nice', '-n', '15');
	push @nice, 'ionice', '-c3' if Slim::Utils::Misc::findbin('ionice') || -x '/usr/bin/ionice';
	my $perl = defined $^X && -x $^X ? $^X : '/usr/bin/perl';
	my $err = File::Spec->catfile($TMP, 'last-error.log');

	$WORKER = Plugins::Waveform::Worker->new(
		store   => $STORE,
		tmpdir  => $TMP,
		scan    => $prefs->get('scan') && $SOX ? 1 : 0,
		spawn   => sub {
			my (%a) = @_;
			return undef unless $SOX;
			my $cb = $a{on_exit};
			$log->info("talas: $a{cmd}");
			return Plugins::Waveform::Runner->spawn(cmd => $a{cmd}, timer => \&_timer, errfile => $err, on_exit => sub {
				if (-s $err && open my $fh, '<', $err) {
					local $/;
					my $e = <$fh>;
					$log->info('sox/perl: ' . substr($e, 0, 500));
				}
				$cb->(@_);
			});
		},
		command => sub {
			my ($it, $out) = @_;
			Plugins::Waveform::Command::build(item => $it, out => $out, sox => $SOX, perl => $perl, root => $PLUGIN_ROOT,
				nice => \@nice, decoders => \%DEC);
		},
		library      => \&_library,
		timer        => \&_timer,
		cancel_timer => \&_cancel_timer,
		on_ready     => \&_ready,
		paused       => sub { Slim::Music::Import->stillScanning ? 1 : 0 },
	);

	Slim::Control::Request::addDispatch([ 'waveform', 'get' ],    [ 0, 1, 1, \&_cli_get ]);
	Slim::Control::Request::addDispatch([ 'waveform', 'status' ], [ 0, 1, 0, \&_cli_status ]);
	Slim::Control::Request::addDispatch([ 'waveform', 'put' ],    [ 0, 0, 1, \&_cli_put ]);
	Slim::Control::Request::addDispatch([ 'waveform', 'ready', '_url' ], [ 0, 0, 0, undef ]);

	Slim::Control::Request::subscribe(\&_on_newsong, [ ['playlist'], ['newsong'] ]);
	Slim::Control::Request::subscribe(\&_on_rescan,  [ ['rescan'], ['done'] ]);

	# Material Skin: talas umesto trake napretka (blok u <prefs>/material-skin/custom.js ucitava nasu skriptu)
	my $mdir = File::Spec->catdir(Slim::Utils::Prefs::dir(), 'material-skin');
	eval { Plugins::Waveform::MaterialBridge::install($mdir); 1 } or $log->error("Material Skin dodatak nije postavljen: $@");

	# prvi korak tek kad se LMS smiri posle starta
	_timer(30, sub { $WORKER->rescan if $WORKER });
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_on_newsong);
	Slim::Control::Request::unsubscribe(\&_on_rescan);
	$WORKER->stop if $WORKER;
	Slim::Utils::Timers::killSpecific($_) for values %TIMERS;
	%TIMERS = ();
	$STORE->close if $STORE;
	undef $WORKER;
	undef $STORE;
}

sub getDisplayName { 'PLUGIN_WAVEFORM' }

# ---------------------------------------------------------------- tajmeri

sub _timer {
	my ($secs, $cb) = @_;
	my $h;
	$h = Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + $secs, sub {
		delete $TIMERS{$h};
		$cb->();
	});
	$TIMERS{$h} = $h;
	return $h;
}

sub _cancel_timer {
	my ($h) = @_;
	return unless $h && delete $TIMERS{$h};
	Slim::Utils::Timers::killSpecific($h);
	return;
}

# ---------------------------------------------------------------- biblioteka

sub _types {
	my ($pass) = @_;
	return grep { !defined $pass || $Plugins::Waveform::Command::TYPES{$_} == $pass } Plugins::Waveform::Command::types(\%DEC);
}

sub _library {
	my ($pass, $after, $limit) = @_;
	my @types = _types($pass);
	my $rows = eval {
		Slim::Schema->dbh->selectall_arrayref(
			'SELECT id, url, timestamp, filesize, content_type FROM tracks WHERE remote = 0 AND audio = 1 AND id > ? AND content_type IN ('
			. join(',', ('?') x @types) . ') ORDER BY id LIMIT ?', { Slice => {} }, $after, @types, $limit);
	};
	if (!$rows) { $log->warn("biblioteka: $@") if $@; return [] }
	return [ map {
		Plugins::Waveform::Command::item(url => $_->{url}, mtime => $_->{timestamp}, size => $_->{filesize},
			id => $_->{id}, type => $_->{content_type}) || { id => $_->{id}, skip => 1 }
	} @$rows ];
}

sub library_total {
	my @types = _types();
	my ($n) = eval {
		Slim::Schema->dbh->selectrow_array('SELECT COUNT(*) FROM tracks WHERE remote = 0 AND audio = 1 AND content_type IN ('
			. join(',', ('?') x @types) . ')', undef, @types);
	};
	return $n // 0;
}

# _item_for_url($url) -> $item za Worker (iz biblioteke, ili iz samog fajla ako ga biblioteka nema)
sub _item_for_url {
	my ($url) = @_;
	return undef unless defined $url && $url =~ m{^file://};
	my $r = eval {
		Slim::Schema->dbh->selectrow_hashref('SELECT id, url, timestamp, filesize, content_type, remote FROM tracks WHERE url = ?', undef, $url);
	};
	my $it;
	if ($r && !$r->{remote}) {
		$it = Plugins::Waveform::Command::item(url => $url, mtime => $r->{timestamp}, size => $r->{filesize}, type => $r->{content_type});
	}
	elsif (my $p = Plugins::Waveform::Command::parse_url($url)) {
		my @st = stat $p->{file} or return undef;
		$it = Plugins::Waveform::Command::item(url => $url, mtime => $st[9], size => $st[7]);
	}
	return undef unless $it;
	my $dec = $Plugins::Waveform::Command::DECODER{ $it->{type} };
	return $dec && !$DEC{$dec} ? undef : $it;
}

sub _track_url {
	my ($request) = @_;
	my $url = $request->getParam('url');
	return $url if defined $url && length $url;
	my $id = $request->getParam('track_id');
	return undef unless defined $id && $id =~ /^\d+\z/;
	my ($u) = eval { Slim::Schema->dbh->selectrow_array('SELECT url FROM tracks WHERE id = ?', undef, $id) };
	return $u;
}

# ---------------------------------------------------------------- CLI

sub _cli_get {
	my ($request) = @_;
	my $url = _track_url($request);
	my $item = $WORKER ? _item_for_url($url) : undef;
	my $w = $STORE && defined $url ? $STORE->get($url) : undef;
	$WORKER->want($item) if $item;    # nema talasa, ili je fajl u medjuvremenu promenjen
	if ($w) {
		$request->addResult(ok => 1);
		$request->addResult(points => $w->{points});
		$request->addResult(peak => $w->{peak});
		$request->addResult(rms => $w->{rms});
	}
	else {
		$request->addResult(error => $item ? 'not_ready' : 'unsupported');
	}
	$request->setStatusDone;
}

# talas strima: lokalni fajlovi se uvek racunaju iz samog fajla, pa se za njih ne prima
sub _cli_put {
	my ($request) = @_;
	my $url = $request->getParam('url');
	my $w = Plugins::Waveform::Store::parse_wave($request->getParam('peak'), $request->getParam('rms'));
	if (!$STORE || !defined $url || !length $url || $url =~ m{^file://}i || !$w) {
		$request->addResult(error => 'invalid');
		$request->setStatusDone;
		return;
	}
	$STORE->put($url, 0, 0, $w);
	$request->addResult(ok => 1);
	$request->setStatusDone;
	_ready($url);
}

sub _cli_status {
	my ($request) = @_;
	my $c = $STORE ? $STORE->counts : { ok => 0, failed => 0 };
	my $s = $WORKER ? $WORKER->status : {};
	$request->addResult(done => $c->{ok});
	$request->addResult(failed => $c->{failed});
	$request->addResult(total => library_total());
	$request->addResult(scan => $s->{scan} ? 1 : 0);
	$request->addResult(scan_done => $s->{scan_done} ? 1 : 0);
	$request->addResult(running => $s->{running}) if defined $s->{running};
	$request->setStatusDone;
}

sub status {
	my $c = $STORE ? $STORE->counts : { ok => 0, failed => 0 };
	return { %{ $WORKER ? $WORKER->status : {} }, done => $c->{ok}, failed => $c->{failed}, total => library_total(), sox => $SOX ? 1 : 0 };
}

sub set_scan { $WORKER->set_scan($_[0] && $SOX) if $WORKER }

sub clear_all {
	return unless $STORE && $WORKER;
	$STORE->clear;
	$WORKER->rescan;
}

sub _ready {
	my ($url) = @_;
	Slim::Control::Request::notifyFromArray(undef, [ 'waveform', 'ready', $url ]);
}

# ---------------------------------------------------------------- dogadjaji

# pesma krece: njen talas i talas sledece pesme ispred skeniranja
sub _on_newsong {
	my ($request) = @_;
	my $client = $request->client or return;
	return unless $WORKER;
	my @urls = eval {
		my $idx = Slim::Player::Source::playingSongIndex($client) // 0;
		my $count = Slim::Player::Playlist::count($client) // 0;
		map {
			my $t = Slim::Player::Playlist::song($client, $_);
			Scalar::Util::blessed($t) && $t->can('url') ? $t->url : ();
		} grep { $_ < $count } $idx + 1, $idx;
	};
	for my $url (@urls) {
		my $it = _item_for_url($url) or next;
		$WORKER->want($it);
	}
}

sub _on_rescan { $WORKER->rescan if $WORKER }

1;

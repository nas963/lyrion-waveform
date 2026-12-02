use strict;
use warnings;
use Test::More;
use File::Temp ();

use_ok('Plugins::Waveform::Worker');
use Plugins::Waveform::Wave;

# lazna baza
{
	package FakeStore;
	sub new { bless { w => {}, f => {} }, shift }
	sub fresh { my ($s, $u, $m, $z) = @_; my $r = $s->{w}{$u} || $s->{f}{$u} or return 0; $r->[0] == $m && $r->[1] == $z }
	sub put { my ($s, $u, $m, $z, $w) = @_; delete $s->{f}{$u}; $s->{w}{$u} = [ $m, $z, $w ]; 1 }
	sub fail { my ($s, $u, $m, $z, $t, $e) = @_; $s->{f}{$u} = [ $m, $z ]; $s->{err}{$u} = $e; 1 }
}
{ package FakeProc; sub kill { $_[0]{killed}++ } }

my $tmp = File::Temp::tempdir(CLEANUP => 1);
my (@T, @SP, @READY);
my $timer = sub { my $t = { s => $_[0], cb => $_[1] }; push @T, $t; $t };
my $cancel = sub { my $t = shift; @T = grep { $_ != $t } @T };
sub run_timers { my $n = 0; while (my $t = shift @T) { next if $t->{s} >= 900; $t->{cb}->(); last if ++$n > 1000 } }
sub run_timers_once { my @t = @T; @T = (); $_->{cb}->() for @t }
my $spawn = sub { my (%a) = @_; my $p = bless { %a }, 'FakeProc'; ($p->{out}) = $a{cmd} =~ /OUT=(\S+)/; push @SP, $p; $p };
sub finish { my ($p, $ok) = @_; Plugins::Waveform::Wave::write_file($p->{out}, { points => 1, peak => [9], rms => [8] }) if $ok; $p->{on_exit}->(0) }
sub it { my ($n, %o) = @_; return { url => "file:///m/$n.flac", file => "/m/$n.flac", mtime => 1, size => 2, id => $n, %o } }

# biblioteka: pass 0 = 1..5 (3 bez url-a), pass 1 = 6
my %LIB = (0 => [ map { $_ == 3 ? { id => 3, skip => 1 } : it($_) } 1 .. 5 ], 1 => [ it(6) ]);
my $library = sub { my ($pass, $after, $n) = @_; return [ grep { $_->{id} > $after } @{ $LIB{$pass} || [] } ] };

my $store = FakeStore->new;
my $paused = 0;
my $w = Plugins::Waveform::Worker->new(store => $store, tmpdir => $tmp, spawn => $spawn, timer => $timer, cancel_timer => $cancel,
	command => sub { "CMD $_[0]{file} OUT=$_[1]" }, library => $library, on_ready => sub { push @READY, @_ },
	paused => sub { $paused }, scan => 1);

$store->put('file:///m/2.flac', 1, 2, {});    # vec gotova
$w->rescan;
run_timers();
is scalar @SP, 1, 'jedan posao';
like $SP[0]{cmd}, qr{/m/1\.flac}, 'prva pesma iz biblioteke';
is $w->status->{running}, 'file:///m/1.flac', 'status';

# prednost: pesma koja krece prekida pozadinski posao
is $w->want(it(99)), 2, 'want u red';
ok $SP[0]{killed}, 'pozadinski posao prekinut';
$SP[0]{on_exit}->(143);
ok !$store->{f}{'file:///m/1.flac'}, 'prekinut posao nije neuspeh';
run_timers();
like $SP[1]{cmd}, qr{/m/99\.flac}, 'prvo pesma koja svira';
is $w->want(it(99)), 1, 'vec se racuna';
finish($SP[1], 1);
is_deeply \@READY, ['file:///m/99.flac'], 'on_ready';
is $w->want(it(99)), 1, 'vec gotovo';
run_timers();
like $SP[2]{cmd}, qr{/m/1\.flac}, 'prekinuta pesma ponovo';
finish($SP[2], 1);
run_timers();
like $SP[3]{cmd}, qr{/m/4\.flac}, 'preskocene gotova (2) i bez url-a (3)';
finish($SP[3], 0);
ok $store->{f}{'file:///m/4.flac'}, 'neuspeh zapamcen';
run_timers();
like $SP[4]{cmd}, qr{/m/5\.flac}, 'dalje';
finish($SP[4], 1);
run_timers();
like $SP[5]{cmd}, qr{/m/6\.flac}, 'DSD prolaz posle PCM-a';
finish($SP[5], 1);
run_timers();
is scalar @SP, 6, 'nista vise';
ok $w->status->{scan_done}, 'skeniranje gotovo';

# nova pesma u biblioteci posle LMS skeniranja
push @{ $LIB{0} }, it(7);
$w->rescan;
run_timers();
like $SP[6]{cmd}, qr{/m/7\.flac}, 'posle rescan: nova pesma';
finish($SP[6], 1);
run_timers();
is scalar @SP, 7, 'ostale su gotove';

# promenjen fajl (mtime): racuna se ponovo
$LIB{0}[-1]{mtime} = 5;    # i biblioteka vidi novi mtime
is $w->want(it(7, mtime => 5)), 2, 'promenjen fajl';
run_timers();
like $SP[7]{cmd}, qr{/m/7\.flac}, 'ponovo';
finish($SP[7], 1);

# dok LMS skenira: samo pesme koje sviraju
$paused = 1;
push @{ $LIB{0} }, it(8);
$w->rescan;
run_timers_once();
is scalar @SP, 8, 'pauza za skeniranje';
is $T[0]{s}, 30, 'ponovna provera za 30 s';
$w->want(it(50));
@T = grep { $_->{s} != 30 } @T;
run_timers_once();
like $SP[8]{cmd}, qr{/m/50\.flac}, 'prednost radi i tokom pauze';
finish($SP[8], 1);
$paused = 0;
run_timers();
like $SP[9]{cmd}, qr{/m/8\.flac}, 'posle pauze dalje';

# iskljuceno skeniranje i stop
$w->set_scan(0);
finish($SP[9], 1);
push @{ $LIB{0} }, it(10);
$w->rescan;
run_timers();
is scalar @SP, 10, 'bez skeniranja nista u pozadini';
$w->want(it(60));
run_timers();
is scalar @SP, 11, 'want radi i bez skeniranja';
$w->stop;
ok $SP[10]{killed}, 'stop ubija posao';
$SP[10]{on_exit}->(143);
ok !$store->{f}{'file:///m/60.flac'}, 'stop nije neuspeh';

# zaglavljen posao: posle TIMEOUT se prekida i pamti kao neuspeh
@T = ();
$w->want(it(70));
run_timers_once();
my ($to) = grep { $_->{s} == Plugins::Waveform::Worker::TIMEOUT() } @T;
ok $to, 'tajmer za zaglavljen posao';
$to->{cb}->();
ok $SP[11]{killed}, 'prekinut';
$SP[11]{on_exit}->(143);
ok $store->{f}{'file:///m/70.flac'}, 'zaglavljen = neuspeh';

is $w->want({ url => 'x' }), 0, 'neispravan zahtev';

# vise poslova istovremeno
{
	my (@sp2);
	my $st2 = FakeStore->new;
	my %L2 = (0 => [ map { it($_) } 101 .. 106 ]);
	my $w2 = Plugins::Waveform::Worker->new(store => $st2, tmpdir => $tmp, timer => $timer, cancel_timer => $cancel,
		spawn => sub { my $p = $spawn->(@_); push @sp2, $p; $p }, command => sub { "CMD $_[0]{file} OUT=$_[1]" },
		library => sub { my ($pass, $after) = @_; [ grep { $_->{id} > $after } @{ $L2{$pass} || [] } ] }, scan => 1, jobs => 3);
	@T = ();
	$w2->rescan;
	run_timers();
	is scalar @sp2, 3, 'tri posla istovremeno';
	is_deeply [ map { /(\d+)\.flac/ } map { $_->{cmd} } @sp2 ], [ 101, 102, 103 ], 'redom iz biblioteke';
	is scalar @{ $w2->status->{running_all} }, 3, 'status: sva tri';
	# pesma koja krene: prekida se najnoviji pozadinski posao
	is $w2->want(it(150)), 2, 'want dok su sva mesta zauzeta';
	ok $sp2[2]{killed} && !$sp2[1]{killed} && !$sp2[0]{killed}, 'prekinut samo jedan (najnoviji)';
	is $w2->want(it(150)), 2, 'isti zahtev ne prekida jos jedan';
	ok !$sp2[1]{killed}, 'drugi i dalje radi';
	$sp2[2]{on_exit}->(143);
	run_timers();
	like $sp2[3]{cmd}, qr{/m/150\.flac}, 'odmah pesma koja svira';
	finish($sp2[0], 1);
	run_timers();
	like $sp2[4]{cmd}, qr{/m/103\.flac}, 'prekinuta pesma ponovo';
	# manje poslova: novi se ne pokrecu dok ih ne bude manje od 1
	$w2->set_jobs(1);
	finish($sp2[1], 1);
	finish($sp2[3], 1);
	run_timers();
	is scalar @sp2, 5, 'set_jobs(1): ceka da ostane jedan';
	finish($sp2[4], 1);
	run_timers();
	is scalar @sp2, 6, 'pa jedan po jedan';
	$w2->set_jobs(4);
	run_timers();
	is scalar @sp2, 8, 'set_jobs(4): popunjava (ostale su jos dve pesme)';
	is $w2->status->{jobs}, 4, 'status: jobs';
	is(Plugins::Waveform::Worker->new(jobs => 99, store => $st2)->status->{jobs}, Plugins::Waveform::Worker::MAX_JOBS(), 'najvise MAX_JOBS');
	$w2->stop;
}

# neuspesi: tekst greske ide u on_fail; posle FAIL_STOP zaredom pozadina staje, uspeh je nastavlja
{
	my $stop = Plugins::Waveform::Worker::FAIL_STOP();
	my %lib3 = (0 => [ map { it($_) } 201 .. 200 + 2 * $stop + 10 ]);
	my (@sp3, @fails, @halts);
	my $st3 = FakeStore->new;
	my $w3 = Plugins::Waveform::Worker->new(store => $st3, tmpdir => $tmp, timer => $timer, cancel_timer => $cancel,
		spawn => sub { my $p = $spawn->(@_); push @sp3, $p; $p }, command => sub { "CMD $_[0]{file} OUT=$_[1]" },
		library => sub { my ($pass, $after) = @_; [ grep { $_->{id} > $after } @{ $lib3{$pass} || [] } ] },
		on_fail => sub { push @fails, [ $_[0]{url}, $_[1], $_[2] ] }, on_halt => sub { push @halts, [@_] }, scan => 1, jobs => 1);
	@T = ();
	$w3->rescan;
	for my $i (1 .. $stop) {
		run_timers();
		$sp3[-1]{on_exit}->(1, "sox FAIL formats: can't open input file\n");
	}
	run_timers();
	is scalar @fails, $stop, "on_fail za svaki neuspeh ($stop)";
	is $fails[0][1], "sox FAIL formats: can't open input file", 'on_fail dobija tekst greske (bez novog reda)';
	is $fails[-1][2], $stop, 'on_fail: broj zaredom';
	is scalar @halts, 1, 'on_halt jednom';
	is $halts[0][0], $stop, 'on_halt: broj zaredom';
	ok $w3->status->{halted}, 'status: halted';
	is scalar @sp3, $stop, 'posle zaustavljanja nema novih pozadinskih poslova';
	ok $st3->{f}{'file:///m/201.flac'}, 'neuspeh upisan u bazu';
	is $st3->{err}{'file:///m/201.flac'}, "sox FAIL formats: can't open input file", 'failure reason stored';
	# pesma koja svira se i dalje racuna; kad uspe, pozadina ide dalje
	is $w3->want(it(299)), 2, 'want dok je zaustavljeno';
	run_timers_once();
	like $sp3[-1]{cmd}, qr{/m/299\.flac}, 'pesma koja svira se racuna';
	finish($sp3[-1], 1);
	ok !$w3->status->{halted}, 'uspeh: nije vise zaustavljeno';
	is $w3->status->{fails_row}, 0, 'uspeh: brojac nula';
	run_timers();
	is $sp3[-1]{cmd} =~ m{/m/(\d+)\.flac} && $1, 200 + $stop + 1, 'pozadina ide dalje od sledece pesme u redu';
	# bez teksta greske: izlazni kod
	$sp3[-1]{on_exit}->(2);
	is $fails[-1][1], 'exit status 2', 'bez stderr: exit status';
	# ponovo zaustavljeno, pa iskljuci/ukljuci skeniranje
	for (2 .. $stop) { run_timers(); $sp3[-1]{on_exit}->(1, 'x') }
	ok $w3->status->{halted}, 'ponovo zaustavljeno';
	is scalar @halts, 2, 'on_halt drugi put';
	my $n = @sp3;
	$w3->set_scan(0);
	$w3->set_scan(1);
	ok !$w3->status->{halted}, 'set_scan(1): nije vise zaustavljeno';
	run_timers();
	ok @sp3 > $n, 'set_scan(1): pozadina krece ponovo';
	$w3->stop;
}

done_testing;

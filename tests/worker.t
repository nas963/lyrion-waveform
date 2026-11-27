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
	sub fail { my ($s, $u, $m, $z) = @_; $s->{f}{$u} = [ $m, $z ]; 1 }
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

done_testing;

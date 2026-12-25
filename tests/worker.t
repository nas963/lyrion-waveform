use strict;
use warnings;
use Test::More;
use File::Temp ();

use_ok('Plugins::Waveform::Worker');
use Plugins::Waveform::Wave;

# fake store
{
	package FakeStore;
	sub new { bless { w => {}, f => {} }, shift }
	sub fresh { my ($s, $u, $m, $z) = @_; my $r = $s->{w}{$u} || $s->{f}{$u} or return 0; $r->[0] == $m && $r->[1] == $z }
	sub put { my ($s, $u, $m, $z, $w) = @_; delete $s->{f}{$u}; $s->{w}{$u} = [ $m, $z, $w ]; 1 }
	sub forget_failure { my ($s, $u) = @_; delete $s->{f}{$u} ? 1 : 0 }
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

# library: pass 0 = 1..5 (3 without a url), pass 1 = 6
my %LIB = (0 => [ map { $_ == 3 ? { id => 3, skip => 1 } : it($_) } 1 .. 5 ], 1 => [ it(6) ]);
my $library = sub { my ($pass, $after, $n) = @_; return [ grep { $_->{id} > $after } @{ $LIB{$pass} || [] } ] };

my $store = FakeStore->new;
my $paused = 0;
my $SCAN_DONE = 0;
my $w = Plugins::Waveform::Worker->new(store => $store, tmpdir => $tmp, spawn => $spawn, timer => $timer, cancel_timer => $cancel,
	command => sub { "CMD $_[0]{file} OUT=$_[1]" }, library => $library, on_ready => sub { push @READY, @_ },
	paused => sub { $paused }, scan => 1, on_scan_done => sub { $SCAN_DONE++ });

$store->put('file:///m/2.flac', 1, 2, {});    # already done
$w->rescan;
run_timers();
is scalar @SP, 1, 'one job';
like $SP[0]{cmd}, qr{/m/1\.flac}, 'first track from the library';
is $w->status->{running}, 'file:///m/1.flac', 'status';

# priority: a starting track stops a background job
is $w->want(it(99)), 2, 'want queued';
ok $SP[0]{killed}, 'background job stopped';
$SP[0]{on_exit}->(143);
ok !$store->{f}{'file:///m/1.flac'}, 'a stopped job is not a failure';
run_timers();
like $SP[1]{cmd}, qr{/m/99\.flac}, 'the playing track first';
is $w->want(it(99)), 1, 'already being computed';
finish($SP[1], 1);
is_deeply \@READY, ['file:///m/99.flac'], 'on_ready';
is $w->want(it(99)), 1, 'already done';
run_timers();
like $SP[2]{cmd}, qr{/m/1\.flac}, 'the stopped track again';
finish($SP[2], 1);
run_timers();
like $SP[3]{cmd}, qr{/m/4\.flac}, 'skipped: done (2) and without a url (3)';
finish($SP[3], 0);
ok $store->{f}{'file:///m/4.flac'}, 'failure kept';
run_timers();
like $SP[4]{cmd}, qr{/m/5\.flac}, 'next';
finish($SP[4], 1);
run_timers();
like $SP[5]{cmd}, qr{/m/6\.flac}, 'DSD pass after PCM';
finish($SP[5], 1);
run_timers();
is scalar @SP, 6, 'nothing more';
ok $w->status->{scan_done}, 'scan done';
is $SCAN_DONE, 1, 'on_scan_done called once at the end of the scan';

# a new track in the library after an LMS scan
push @{ $LIB{0} }, it(7);
$w->rescan;
run_timers();
like $SP[6]{cmd}, qr{/m/7\.flac}, 'after rescan: the new track';
finish($SP[6], 1);
run_timers();
is scalar @SP, 7, 'the others are done';

# changed file (mtime): computed again
$LIB{0}[-1]{mtime} = 5;    # the library sees the new mtime too
is $w->want(it(7, mtime => 5)), 2, 'changed file';
run_timers();
like $SP[7]{cmd}, qr{/m/7\.flac}, 'again';
finish($SP[7], 1);

# while LMS scans: only playing tracks
$paused = 1;
push @{ $LIB{0} }, it(8);
$w->rescan;
run_timers_once();
is scalar @SP, 8, 'pause for the scan';
is $T[0]{s}, 30, 'check again in 30 s';
$w->want(it(50));
@T = grep { $_->{s} != 30 } @T;
run_timers_once();
like $SP[8]{cmd}, qr{/m/50\.flac}, 'priority works during the pause too';
finish($SP[8], 1);
$paused = 0;
run_timers();
like $SP[9]{cmd}, qr{/m/8\.flac}, 'after the pause it goes on';

# scan off, and stop
$w->set_scan(0);
finish($SP[9], 1);
push @{ $LIB{0} }, it(10);
$w->rescan;
run_timers();
is scalar @SP, 10, 'without the scan nothing in the background';
$w->want(it(60));
run_timers();
is scalar @SP, 11, 'want works without the scan';
$w->stop;
ok $SP[10]{killed}, 'stop kills the job';
$SP[10]{on_exit}->(143);
ok !$store->{f}{'file:///m/60.flac'}, 'stop is not a failure';

# stuck job: killed after TIMEOUT and kept as a failure
@T = ();
$w->want(it(70));
run_timers_once();
my ($to) = grep { $_->{s} == Plugins::Waveform::Worker::TIMEOUT() } @T;
ok $to, 'timer for a stuck job';
$to->{cb}->();
ok $SP[11]{killed}, 'killed';
$SP[11]{on_exit}->(143);
ok $store->{f}{'file:///m/70.flac'}, 'stuck = failure';

is $w->want({ url => 'x' }), 0, 'bad request';

# several jobs at the same time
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
	is scalar @sp2, 3, 'three jobs at the same time';
	is_deeply [ map { /(\d+)\.flac/ } map { $_->{cmd} } @sp2 ], [ 101, 102, 103 ], 'in library order';
	is scalar @{ $w2->status->{running_all} }, 3, 'status: all three';
	# a starting track: the newest background job is stopped
	is $w2->want(it(150)), 2, 'want while all slots are busy';
	ok $sp2[2]{killed} && !$sp2[1]{killed} && !$sp2[0]{killed}, 'only one stopped (the newest)';
	is $w2->want(it(150)), 2, 'the same request does not stop another one';
	ok !$sp2[1]{killed}, 'the second one still runs';
	$sp2[2]{on_exit}->(143);
	run_timers();
	like $sp2[3]{cmd}, qr{/m/150\.flac}, 'the playing track at once';
	finish($sp2[0], 1);
	run_timers();
	like $sp2[4]{cmd}, qr{/m/103\.flac}, 'the stopped track again';
	# fewer jobs: no new ones start until fewer than 1 are running
	$w2->set_jobs(1);
	finish($sp2[1], 1);
	finish($sp2[3], 1);
	run_timers();
	is scalar @sp2, 5, 'set_jobs(1): waits until one is left';
	finish($sp2[4], 1);
	run_timers();
	is scalar @sp2, 6, 'then one at a time';
	$w2->set_jobs(4);
	run_timers();
	is scalar @sp2, 8, 'set_jobs(4): fills the slots (two tracks were left)';
	is $w2->status->{jobs}, 4, 'status: jobs';
	is(Plugins::Waveform::Worker->new(jobs => 99, store => $st2)->status->{jobs}, Plugins::Waveform::Worker::MAX_JOBS(), 'najvise MAX_JOBS');
	$w2->stop;
}

# failures: the error text goes to on_fail; after FAIL_STOP in a row the background stops, a success resumes it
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
	is scalar @fails, $stop, "on_fail for each failure ($stop)";
	is $fails[0][1], "sox FAIL formats: can't open input file", 'on_fail gets the error text (without the newline)';
	is $fails[-1][2], $stop, 'on_fail: count in a row';
	is scalar @halts, 1, 'on_halt once';
	is $halts[0][0], $stop, 'on_halt: count in a row';
	ok $w3->status->{halted}, 'status: halted';
	is scalar @sp3, $stop, 'after the halt no new background jobs';
	ok $st3->{f}{'file:///m/201.flac'}, 'failure stored';
	is $st3->{err}{'file:///m/201.flac'}, "sox FAIL formats: can't open input file", 'failure reason stored';
	# the playing track is still computed; when it succeeds, the background goes on
	is $w3->want(it(299)), 2, 'want while halted';
	run_timers_once();
	like $sp3[-1]{cmd}, qr{/m/299\.flac}, 'the playing track is computed';
	finish($sp3[-1], 1);
	ok !$w3->status->{halted}, 'success: no longer halted';
	is $w3->status->{fails_row}, 0, 'success: counter is zero';
	run_timers();
	is $sp3[-1]{cmd} =~ m{/m/(\d+)\.flac} && $1, 200 + $stop + 1, 'the background goes on from the next track in the queue';
	# no error text: the exit status
	$sp3[-1]{on_exit}->(2);
	is $fails[-1][1], 'exit status 2', 'no stderr: exit status';
	# halted again, then the scan off and on
	for (2 .. $stop) { run_timers(); $sp3[-1]{on_exit}->(1, 'x') }
	ok $w3->status->{halted}, 'halted again';
	is scalar @halts, 2, 'on_halt a second time';
	my $n = @sp3;
	$w3->set_scan(0);
	$w3->set_scan(1);
	ok !$w3->status->{halted}, 'set_scan(1): no longer halted';
	run_timers();
	ok @sp3 > $n, 'set_scan(1): the background starts again';
	$w3->stop;
}

# DSD gets more time, by the size of the file (30 min and longer SACD tracks did not finish in 15 min)
{
	my $t = \&Plugins::Waveform::Worker::_timeout;
	is $t->(it(1, type => 'flc', size => 2_000_000_000)), 900, 'PCM: fixed limit';
	is $t->(it(1, type => 'dsf', size => 1_357_758_745)), 900 + 5431, 'DSD: longer for a large file';
	is $t->(it(1, type => 'dff', size => 0)), 900, 'DSD of unknown size';
	@T = @SP = ();
	my $dw = Plugins::Waveform::Worker->new(store => $store, tmpdir => $tmp, spawn => $spawn, timer => $timer, cancel_timer => $cancel,
		command => sub { "CMD $_[0]{file} OUT=$_[1]" }, library => sub { [] }, scan => 0);
	$dw->want(it(500, type => 'dsf', size => 500_000_000));
	run_timers_once();
	my ($to) = grep { $_->{s} == 2900 } @T;
	ok $to, 'the job runs with the longer limit';
	$to->{cb}->();
	ok $SP[0]{killed}, 'and is stopped after it';
	finish($SP[0], 0);
	is $store->{err}{'file:///m/500.flac'}, 'timed out after 2900 s', 'the error names the real limit';
}

# deleted files: not failures, no halt however many there are; a timeout does not ask about the file
{
	my $stop = Plugins::Waveform::Worker::FAIL_STOP();
	my ($asked, @fails) = (0);
	my @lib = map { it($_) } 601 .. 605 + $stop;
	@T = @SP = ();
	my $st = FakeStore->new;
	my $g = Plugins::Waveform::Worker->new(store => $st, tmpdir => $tmp, spawn => $spawn, timer => $timer, cancel_timer => $cancel,
		command => sub { "CMD $_[0]{file} OUT=$_[1]" }, scan => 1, on_fail => sub { push @fails, $_[0]{url} },
		library => sub { my ($pass, $after) = @_; $pass ? [] : [ grep { $_->{id} > $after } @lib ] },
		gone => sub { ++$asked; $_[0]{id} != 605 + $stop });
	$g->rescan;
	for (1 .. @lib) { run_timers(); finish($SP[-1], 0) }
	run_timers();
	is scalar @SP, scalar @lib, 'every track tried once';
	is_deeply \@fails, [ $lib[-1]{url} ], 'only the file that exists is a failure';
	is_deeply [ keys %{ $st->{f} } ], [ $lib[-1]{url} ], 'and only it is stored';
	ok $g->status->{scan_done} && !$g->status->{halted}, 'the scan ends, not halted';
	$asked = 0;
	$g->want(it(700));
	run_timers_once();
	$_->{cb}->() for grep { $_->{s} == 900 } @T;
	finish($SP[-1], 0);
	is $asked, 0, 'timeout: the file is not looked at';
	ok $st->{f}{'file:///m/700.flac'}, 'timeout: a failure';
}

done_testing;

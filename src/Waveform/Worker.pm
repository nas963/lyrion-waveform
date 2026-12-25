package Plugins::Waveform::Worker;

# Queue for computing waveforms (and the dynamic range): up to `jobs` processes at the same time (setting,
# one per core), at low priority.
#   - first: the track that is starting and the next one in the playlist (want), so the waveform is there at once;
#   - in the background: the whole library (library), by id, PCM formats first, then DSD (slower to decode).
# Plain Perl; the LMS parts (processes, timers, library queries) are passed in, so it is tested without LMS.
#
# Worker->new(
#   store   => Plugins::Waveform::Store,
#   spawn   => sub(cmd => $sh_command, out => $output, on_exit => sub($status[, $stderr])) -> object with ->kill,
#   command => sub($item, $output_json) -> sh command,
#   tmpdir  => folder for temporary output,
#   library => sub($pass, $after_id, $count) -> [ $item | { id, skip => 1 }, ... ] by id, empty when the pass has no more,
#   timer   => sub($seconds, $cb) -> $h,  cancel_timer => sub($h),
#   on_ready => sub($url) (waveform stored), paused => sub -> 1 while LMS scans the library, scan => 0|1,
#   on_fail => sub($item, $error, $in_row) (a track failed), on_halt => sub($in_row, $error)
#              (FAIL_STOP failures in a row: the background scan pauses until a track succeeds, the next
#              library rescan, or the scan is switched off and on),
#   gone => sub($item) -> 1 when the file is deleted (LMS lists it until its next library scan): not a failure,
#   jobs => number of jobs at the same time (1..MAX_JOBS))
# A job is done when $output (the waveform) is written; the dynamic range is in "$output.dr" (DR::read_file),
# when it was measured; it goes into the database with the waveform ($w->{dr}).
# $item = { url, file, mtime, size[, start, end, id] }

use strict;
use warnings;

use Plugins::Waveform::DR;
use Plugins::Waveform::Wave;

use constant PASSES  => 2;      # 0: PCM, 1: DSD
use constant BATCH   => 500;    # tracks per library query
use constant BATCHES => 20;     # at most this many queries in one step (then a timer, so LMS does not stall)
use constant GAP     => 0.5;    # s between two background jobs
use constant PAUSE   => 30;     # s, check again while LMS scans
use constant TIMEOUT => 900;    # s, a stuck job (network disk) is killed
use constant DSD_RATE => 250_000;    # bytes/s, added to TIMEOUT for DSD: a 30 min DSD64 track (1.3 GB) takes more
                                     # than 15 min on an i5 with two jobs, and a Raspberry Pi is several times slower
use constant MAX_JOBS => 16;
use constant FAIL_STOP => 20;   # failures in a row after which the background scan pauses

sub new {
	my ($class, %a) = @_;
	my $self = bless { %a, prio => [], bg => [], pass => 0, cursor => 0, scan_done => 0, seq => 0, run => [],
		fails_row => 0, halted => 0 }, $class;
	$self->{scan} = $a{scan} ? 1 : 0;
	$self->{jobs} = _jobs($a{jobs});
	return $self;
}

sub _now { $_[0]{now} ? $_[0]{now}->() : time }

sub _jobs { my $n = int($_[0] // 1); return $n < 1 ? 1 : $n > MAX_JOBS ? MAX_JOBS : $n }

sub _running { my ($self, $url) = @_; return scalar grep { $_->{item}{url} eq $url } @{ $self->{run} } }

# _timeout($item) -> s: PCM takes seconds to a few minutes; the time DSD needs grows with the size of the file
sub _timeout {
	my ($it) = @_;
	return TIMEOUT + (($it->{type} // '') =~ /\Ad[sf]f\z/ ? int(($it->{size} || 0) / DSD_RATE) : 0);
}

sub _free { my ($self) = @_; return $self->{jobs} - @{ $self->{run} } }

# want($item): this track's waveform as soon as possible (ahead of the background scan). Returns 1 if the
# waveform is already there or being computed, 0 for a bad request, 2 if it was queued.
sub want {
	my ($self, $item) = @_;
	return 0 unless ref $item eq 'HASH' && defined $item->{url} && defined $item->{file};
	return 1 if $self->_running($item->{url});
	return 1 if $self->{store}->fresh($item->{url}, $item->{mtime}, $item->{size}, $self->_now);
	@{ $self->{prio} } = ($item, grep { $_->{url} ne $item->{url} } @{ $self->{prio} });
	splice @{ $self->{prio} }, 20 if @{ $self->{prio} } > 20;
	# no free slot: a background job (DSD can take half a minute) gives way and goes back to the front of the
	# queue; as many background jobs are stopped as there are tracks waiting
	if ($self->_free <= 0) {
		my $need = @{ $self->{prio} } - scalar grep { $_->{preempted} } @{ $self->{run} };
		for my $j (reverse @{ $self->{run} }) {
			last if $need <= 0;
			next unless $j->{bg} && !$j->{preempted};
			$j->{preempted} = 1;
			$j->{proc}->kill if $j->{proc};
			--$need;
		}
		return 2;
	}
	$self->_cancel('pump_timer');    # does not wait for GAP or the pause during an LMS scan
	$self->_kick;
	return 2;
}

sub set_scan {
	my ($self, $on) = @_;
	$self->{scan} = $on ? 1 : 0;
	$self->{bg} = [] unless $on;
	# switched on again: start the pass from the beginning (finished tracks are passed over), because the
	# queue was dropped when it was switched off and the cursor is already past it; also retries after a halt
	$self->rescan if $on;
	return;
}

# set_jobs($n): number of jobs at the same time; new slots are filled at once, and when there are fewer,
# the jobs already running finish
sub set_jobs {
	my ($self, $n) = @_;
	$self->{jobs} = _jobs($n);
	$self->_kick;
	return;
}

# rescan(): the library changed (LMS finished a scan): the background pass starts from the beginning
sub rescan {
	my ($self) = @_;
	@$self{qw(pass cursor scan_done fails_row halted)} = (0, 0, 0, 0, 0);
	$self->{bg} = [];
	$self->_kick;
	return;
}

sub stop {
	my ($self) = @_;
	$self->_cancel('pump_timer');
	for my $j (splice @{ $self->{run} }) {
		$j->{stopped} = 1;
		$self->{cancel_timer}->($j->{timeout}) if $j->{timeout} && $self->{cancel_timer};
		$j->{proc}->kill if $j->{proc};
		_cleanup($j->{out});
	}
	$self->{prio} = [];
	$self->{bg} = [];
	return;
}

sub _cleanup { my ($out) = @_; unlink $out, "$out.tmp", "$out.dr", "$out.dr.tmp", "$out.err"; return }

sub status {
	my ($self) = @_;
	my @urls = map { $_->{item}{url} } @{ $self->{run} };
	return {
		running     => $urls[0],
		running_all => \@urls,
		jobs        => $self->{jobs},
		waiting     => scalar @{ $self->{prio} },
		scan        => $self->{scan},
		pass        => $self->{pass},
		scan_done   => $self->{scan_done},
		halted      => $self->{halted},
		fails_row   => $self->{fails_row},
	};
}

sub _cancel {
	my ($self, $k) = @_;
	my $t = delete $self->{$k};
	$self->{cancel_timer}->($t) if $t && $self->{cancel_timer};
	return;
}

sub _kick {
	my ($self, $secs) = @_;
	return if $self->_free <= 0 || $self->{pump_timer};
	$self->{pump_timer} = $self->{timer}->($secs // 0, sub { delete $self->{pump_timer}; $self->_pump });
	return;
}

sub _next_bg {
	my ($self) = @_;
	for (1 .. BATCHES) {
		while (my $it = shift @{ $self->{bg} }) {
			next if $self->_running($it->{url});
			return $it unless $self->{store}->fresh($it->{url}, $it->{mtime}, $it->{size}, $self->_now);
		}
		return undef if $self->{scan_done};
		my $rows = $self->{library}->($self->{pass}, $self->{cursor}, BATCH) || [];
		if (!@$rows) {
			$self->{cursor} = 0;
			if (++$self->{pass} >= PASSES) {
				$self->{scan_done} = 1;
				$self->{on_scan_done}->() if $self->{on_scan_done};    # Plugin: prune rows of files that left the library
			}
			next;
		}
		$self->{cursor} = $rows->[-1]{id};
		push @{ $self->{bg} }, grep { !$_->{skip} } @$rows;    # skip: a row without a usable url, only moves the cursor
	}
	return undef;
}

# fills the free slots: first the tracks that are playing (all at once), then the background scan (one new
# background job per step, with GAP between, so LMS does not get everything at once)
sub _pump {
	my ($self) = @_;
	while ($self->_free > 0) {
		my $item;
		while (my $it = shift @{ $self->{prio} }) {
			next if $self->_running($it->{url});
			next if $self->{store}->fresh($it->{url}, $it->{mtime}, $it->{size}, $self->_now);
			$item = $it;
			last;
		}
		if ($item) {
			$self->_start($item, 0);
			next;
		}
		return unless $self->{scan} && !$self->{scan_done} && !$self->{halted};
		if ($self->{paused} && $self->{paused}->()) {
			$self->_kick(PAUSE);
			return;
		}
		$item = $self->_next_bg;
		if (!$item) {
			$self->_kick(0.01) unless $self->{scan_done};    # everything in these queries already done: go on
			return;
		}
		$self->_start($item, 1);
		$self->_kick(GAP);
		return;
	}
	return;
}

sub _start {
	my ($self, $item, $bg) = @_;
	my $out = sprintf '%s/job-%d-%d.json', $self->{tmpdir}, $$, ++$self->{seq};
	_cleanup($out);
	my $job = { item => $item, out => $out, bg => $bg };
	push @{ $self->{run} }, $job;
	my $proc = eval {
		$self->{spawn}->(cmd => $self->{command}->($item, $out), out => $out, on_exit => sub { $self->_on_exit($job, @_) });
	};
	if (!$proc) {
		$self->_drop($job);
		$self->_failed($item, $@ ? "could not start: $@" : 'could not start');
		return;
	}
	$job->{proc} = $proc;
	$job->{timeout} = $self->{timer}->(_timeout($item), sub {
		delete $job->{timeout};
		return unless grep { $_ == $job } @{ $self->{run} };
		$job->{timed_out} = 1;
		$proc->kill;
	});
	return;
}

# a track failed: stored as a failure and reported; after FAIL_STOP in a row the background scan pauses
sub _failed {
	my ($self, $it, $err) = @_;
	$err =~ s/\s+\z// if defined $err;
	$self->{store}->fail($it->{url}, $it->{mtime}, $it->{size}, $self->_now, $err);
	my $n = ++$self->{fails_row};
	if ($self->{on_fail}) { eval { $self->{on_fail}->($it, $err, $n); 1 } or warn "Waveform on_fail: $@" }
	if ($n >= FAIL_STOP && !$self->{halted}) {
		$self->{halted} = 1;    # the queue (bg) stays: it continues from the same track
		if ($self->{on_halt}) { eval { $self->{on_halt}->($n, $err); 1 } or warn "Waveform on_halt: $@" }
	}
	return;
}

sub _drop {
	my ($self, $job) = @_;
	@{ $self->{run} } = grep { $_ != $job } @{ $self->{run} };
	return;
}

sub _on_exit {
	my ($self, $job, $status, $err) = @_;
	return if $job->{stopped};
	$self->_drop($job);
	if (my $t = delete $job->{timeout}) {
		$self->{cancel_timer}->($t) if $self->{cancel_timer};
	}
	my $it = $job->{item};
	my $w = Plugins::Waveform::Wave::read_file($job->{out});
	if ($w) {
		my $dr = Plugins::Waveform::DR::read_file("$job->{out}.dr");
		$w->{dr} = $dr if $dr;
	}
	_cleanup($job->{out});
	if ($job->{preempted} && !$w) {
		unshift @{ $self->{bg} }, $it;
	}
	elsif ($w) {
		$self->{store}->put($it->{url}, $it->{mtime}, $it->{size}, $w, $self->_now);
		$self->{on_ready}->($it->{url}) if $self->{on_ready};
		$self->{fails_row} = 0;
		$self->{halted} = 0;    # a track succeeded: the cause is gone, the scan continues
	}
	else {
		$err = 'timed out after ' . _timeout($it) . ' s' if $job->{timed_out};
		$err = "exit status $status" unless defined $err && $err =~ /\S/;
		# a deleted file is not kept as a failure. Not asked after a timeout: a network disk that hangs would stop LMS
		if (!$job->{timed_out} && $self->{gone} && $self->{gone}->($it)) { $self->{store}->forget_failure($it->{url}) }
		else { $self->_failed($it, $err) }
	}
	$self->_kick(@{ $self->{prio} } ? 0 : GAP);
	return;
}

1;

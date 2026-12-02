package Plugins::Waveform::Worker;

# Red za racunanje talasa (i dinamickog opsega): do `jobs` procesa u isto vreme (podesavanje, po jedan na
# jezgro), niskog prioriteta.
#   - prednost: pesma koja upravo krece i sledeca u plejlisti (want), da talas bude tu odmah;
#   - u pozadini: cela biblioteka (library), po id-u, prvo PCM formati pa DSD (sporiji za dekodovanje).
# Cist Perl; LMS stvari (procesi, tajmeri, upiti nad bibliotekom) se ubacuju spolja, pa se testira bez LMS-a.
#
# Worker->new(
#   store   => Plugins::Waveform::Store,
#   spawn   => sub(cmd => $sh_komanda, out => $izlaz, on_exit => sub($status[, $stderr])) -> objekat sa ->kill,
#   command => sub($item, $izlaz_json) -> sh komanda,
#   tmpdir  => folder za privremene izlaze,
#   library => sub($pass, $posle_id, $koliko) -> [ $item | { id, skip => 1 }, ... ] po id-u, prazno kad pass nema vise,
#   timer   => sub($sekundi, $cb) -> $h,  cancel_timer => sub($h),
#   on_ready => sub($url) (talas upisan), paused => sub -> 1 dok LMS skenira biblioteku, scan => 0|1,
#   on_fail => sub($item, $error, $in_row) (a track failed), on_halt => sub($in_row, $error)
#              (FAIL_STOP failures in a row: the background scan pauses until a track succeeds, the next
#              library rescan, or the scan is switched off and on),
#   jobs => broj istovremenih poslova (1..MAX_JOBS))
# Posao je gotov kad je napisan $izlaz (talas); dinamicki opseg je u "$izlaz.dr" (DR::read_file), ako
# je izmeren; ide u bazu uz talas ($w->{dr}).
# $item = { url, file, mtime, size[, start, end, id] }

use strict;
use warnings;

use Plugins::Waveform::DR;
use Plugins::Waveform::Wave;

use constant PASSES  => 2;      # 0: PCM, 1: DSD
use constant BATCH   => 500;    # pesama po upitu nad bibliotekom
use constant BATCHES => 20;     # najvise upita u jednom koraku (posle toga tajmer, da LMS ne stoji)
use constant GAP     => 0.5;    # s izmedju dva pozadinska posla
use constant PAUSE   => 30;     # s, ponovna provera dok LMS skenira
use constant TIMEOUT => 900;    # s, zaglavljen posao (mrezni disk) se prekida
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

sub _free { my ($self) = @_; return $self->{jobs} - @{ $self->{run} } }

# want($item): talas ove pesme sto pre (ispred pozadinskog skeniranja). Vraca 1 ako je talas vec tu
# ili se upravo racuna, 0 za neispravan zahtev, 2 ako je stavljen u red.
sub want {
	my ($self, $item) = @_;
	return 0 unless ref $item eq 'HASH' && defined $item->{url} && defined $item->{file};
	return 1 if $self->_running($item->{url});
	return 1 if $self->{store}->fresh($item->{url}, $item->{mtime}, $item->{size}, $self->_now);
	@{ $self->{prio} } = ($item, grep { $_->{url} ne $item->{url} } @{ $self->{prio} });
	splice @{ $self->{prio} }, 20 if @{ $self->{prio} } > 20;
	# nema slobodnog mesta: pozadinski posao (DSD ume da traje i pola minuta) ustupa mesto i vraca se na
	# pocetak reda; prekida se onoliko pozadinskih poslova koliko pesama ceka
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
	$self->_cancel('pump_timer');    # ne ceka GAP ni pauzu za LMS skeniranje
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

# set_jobs($n): broj istovremenih poslova; nova mesta se popunjavaju odmah, a kad ih je manje, poslovi
# koji vec rade se zavrsavaju
sub set_jobs {
	my ($self, $n) = @_;
	$self->{jobs} = _jobs($n);
	$self->_kick;
	return;
}

# rescan(): biblioteka se promenila (LMS je zavrsio skeniranje): pozadinski prolaz ispocetka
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
			$self->{scan_done} = 1 if ++$self->{pass} >= PASSES;
			next;
		}
		$self->{cursor} = $rows->[-1]{id};
		push @{ $self->{bg} }, grep { !$_->{skip} } @$rows;    # skip: red bez upotrebljivog url-a, samo pomera kursor
	}
	return undef;
}

# popunjava slobodna mesta: prvo pesme koje sviraju (sve odmah), pa pozadinsko skeniranje (jedan novi
# pozadinski posao po koraku, sa GAP izmedju, da LMS ne dobije sve odjednom)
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
			$self->_kick(0.01) unless $self->{scan_done};    # sve u ovim upitima vec obradjeno: dalje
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
	$job->{timeout} = $self->{timer}->(TIMEOUT, sub {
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
		$err = 'timed out after ' . TIMEOUT . ' s' if $job->{timed_out};
		$err = "exit status $status" unless defined $err && $err =~ /\S/;
		$self->_failed($it, $err);
	}
	$self->_kick(@{ $self->{prio} } ? 0 : GAP);
	return;
}

1;

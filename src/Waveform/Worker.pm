package Plugins::Waveform::Worker;

# Red za racunanje talasa: jedan proces u isto vreme, niskog prioriteta.
#   - prednost: pesma koja upravo krece i sledeca u plejlisti (want), da talas bude tu odmah;
#   - u pozadini: cela biblioteka (library), po id-u, prvo PCM formati pa DSD (sporiji za dekodovanje).
# Cist Perl; LMS stvari (procesi, tajmeri, upiti nad bibliotekom) se ubacuju spolja, pa se testira bez LMS-a.
#
# Worker->new(
#   store   => Plugins::Waveform::Store,
#   spawn   => sub(cmd => $bash_komanda, on_exit => sub($status)) -> objekat sa ->kill,
#   command => sub($item, $izlaz_json) -> bash komanda,
#   tmpdir  => folder za privremene izlaze,
#   library => sub($pass, $posle_id, $koliko) -> [ $item | { id, skip => 1 }, ... ] po id-u, prazno kad pass nema vise,
#   timer   => sub($sekundi, $cb) -> $h,  cancel_timer => sub($h),
#   on_ready => sub($url) (talas upisan), paused => sub -> 1 dok LMS skenira biblioteku, scan => 0|1)
# $item = { url, file, mtime, size[, start, end, id] }

use strict;
use warnings;

use Plugins::Waveform::Wave;

use constant PASSES  => 2;      # 0: PCM, 1: DSD
use constant BATCH   => 500;    # pesama po upitu nad bibliotekom
use constant BATCHES => 20;     # najvise upita u jednom koraku (posle toga tajmer, da LMS ne stoji)
use constant GAP     => 0.5;    # s izmedju dva pozadinska posla
use constant PAUSE   => 30;     # s, ponovna provera dok LMS skenira
use constant TIMEOUT => 900;    # s, zaglavljen posao (mrezni disk) se prekida

sub new {
	my ($class, %a) = @_;
	my $self = bless { %a, prio => [], bg => [], pass => 0, cursor => 0, scan_done => 0, seq => 0 }, $class;
	$self->{scan} = $a{scan} ? 1 : 0;
	return $self;
}

sub _now { $_[0]{now} ? $_[0]{now}->() : time }

# want($item): talas ove pesme sto pre (ispred pozadinskog skeniranja). Vraca 1 ako je talas vec tu
# ili se upravo racuna, 0 za neispravan zahtev, 2 ako je stavljen u red.
sub want {
	my ($self, $item) = @_;
	return 0 unless ref $item eq 'HASH' && defined $item->{url} && defined $item->{file};
	return 1 if $self->{job} && $self->{job}{item}{url} eq $item->{url};
	return 1 if $self->{store}->fresh($item->{url}, $item->{mtime}, $item->{size}, $self->_now);
	@{ $self->{prio} } = ($item, grep { $_->{url} ne $item->{url} } @{ $self->{prio} });
	splice @{ $self->{prio} }, 20 if @{ $self->{prio} } > 20;
	# pozadinski posao (DSD ume da traje i pola minuta) ustupa mesto; vraca se na pocetak reda
	if (my $j = $self->{job}) {
		if ($j->{bg} && !$j->{preempted}) {
			$j->{preempted} = 1;
			$j->{proc}->kill if $j->{proc};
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
	$self->_kick if $on;
	return;
}

# rescan(): biblioteka se promenila (LMS je zavrsio skeniranje): pozadinski prolaz ispocetka
sub rescan {
	my ($self) = @_;
	@$self{qw(pass cursor scan_done)} = (0, 0, 0);
	$self->{bg} = [];
	$self->_kick;
	return;
}

sub stop {
	my ($self) = @_;
	$self->_cancel($_) for qw(pump_timer timeout_timer);
	if (my $j = delete $self->{job}) {
		$j->{stopped} = 1;
		$j->{proc}->kill if $j->{proc};
		unlink $j->{out}, "$j->{out}.tmp";
	}
	$self->{prio} = [];
	$self->{bg} = [];
	return;
}

sub status {
	my ($self) = @_;
	return {
		running   => $self->{job} ? $self->{job}{item}{url} : undef,
		waiting   => scalar @{ $self->{prio} },
		scan      => $self->{scan},
		pass      => $self->{pass},
		scan_done => $self->{scan_done},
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
	return if $self->{job} || $self->{pump_timer};
	$self->{pump_timer} = $self->{timer}->($secs // 0, sub { delete $self->{pump_timer}; $self->_pump });
	return;
}

sub _next_bg {
	my ($self) = @_;
	for (1 .. BATCHES) {
		while (my $it = shift @{ $self->{bg} }) {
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

sub _pump {
	my ($self) = @_;
	return if $self->{job};
	my ($item, $bg);
	while (my $it = shift @{ $self->{prio} }) {
		next if $self->{store}->fresh($it->{url}, $it->{mtime}, $it->{size}, $self->_now);
		$item = $it;
		last;
	}
	if (!$item && $self->{scan} && !$self->{scan_done}) {
		if ($self->{paused} && $self->{paused}->()) {
			$self->_kick(PAUSE);
			return;
		}
		$item = $self->_next_bg;
		$bg = 1;
		if (!$item) {
			$self->_kick(0.01) unless $self->{scan_done};    # sve u ovim upitima vec obradjeno: dalje
			return;
		}
	}
	return unless $item;

	my $out = sprintf '%s/job-%d-%d.json', $self->{tmpdir}, $$, ++$self->{seq};
	unlink $out, "$out.tmp";
	my $job = { item => $item, out => $out, bg => $bg };
	$self->{job} = $job;
	my $proc = eval {
		$self->{spawn}->(cmd => $self->{command}->($item, $out), on_exit => sub { $self->_on_exit($job, @_) });
	};
	if (!$proc) {
		warn "Waveform: pokretanje nije uspelo: $@" if $@;
		delete $self->{job};
		$self->{store}->fail($item->{url}, $item->{mtime}, $item->{size}, $self->_now);
		$self->_kick(GAP);
		return;
	}
	$job->{proc} = $proc;
	$self->{timeout_timer} = $self->{timer}->(TIMEOUT, sub {
		delete $self->{timeout_timer};
		return unless $self->{job} && $self->{job} == $job;
		$job->{timed_out} = 1;
		$proc->kill;
	});
	return;
}

sub _on_exit {
	my ($self, $job, $status) = @_;
	return if $job->{stopped};
	delete $self->{job} if $self->{job} && $self->{job} == $job;
	$self->_cancel('timeout_timer');
	my $it = $job->{item};
	my $w = Plugins::Waveform::Wave::read_file($job->{out});
	unlink $job->{out}, "$job->{out}.tmp";
	if ($job->{preempted} && !$w) {
		unshift @{ $self->{bg} }, $it;
	}
	elsif ($w) {
		$self->{store}->put($it->{url}, $it->{mtime}, $it->{size}, $w, $self->_now);
		$self->{on_ready}->($it->{url}) if $self->{on_ready};
	}
	else {
		$self->{store}->fail($it->{url}, $it->{mtime}, $it->{size}, $self->_now);
	}
	$self->_kick(@{ $self->{prio} } ? 0 : GAP);
	return;
}

1;

package Plugins::Waveform::Runner;

# Pokretanje jedne sh komande u LMS-u: fork u sopstvenoj grupi procesa (kill pogadja i sox i perl),
# stdout u /dev/null, stderr u $errfile. Kraj procesa se proverava tajmerom (waitpid WNOHANG); LMS-ov
# event loop ume sam da pokupi decu (waitpid tada vraca -1), zato uspeh ne zavisi od izlaznog koda:
# Worker gleda da li je izlazni fajl napisan.

use strict;
use warnings;

use POSIX ();

use constant POLL => 0.25;

# spawn(cmd => $sh, on_exit => sub($status), timer => sub($s, $cb), errfile => $path) -> $runner
sub spawn {
	my ($class, %a) = @_;
	die "not supported on Windows (fork there is a thread inside the server)
" if $^O eq 'MSWin32';
	STDOUT->flush;
	STDERR->flush;
	my $pid = fork();
	die "fork: $!\n" unless defined $pid;
	if (!$pid) {
		eval {
			POSIX::setpgid(0, 0);
			$SIG{$_} = 'DEFAULT' for qw(PIPE CHLD TERM INT);
			for my $h (\*STDIN, \*STDOUT, \*STDERR) { untie *$h if tied *$h }    # LMS vezuje STDOUT/STDERR za log
			open STDIN, '<', '/dev/null';
			open STDOUT, '>', '/dev/null';
			open STDERR, '>', ($a{errfile} // '/dev/null') or open STDERR, '>', '/dev/null';
			exec '/bin/sh', '-c', $a{cmd};    # POSIX sh: piCorePlayer (busybox) nema bash
		};
		POSIX::_exit(127);
	}
	POSIX::setpgid($pid, $pid);
	my $self = bless { pid => $pid, on_exit => $a{on_exit}, timer => $a{timer}, done => 0 }, $class;
	$self->_poll;
	return $self;
}

sub _poll {
	my ($self) = @_;
	return if $self->{done};
	my $r = waitpid($self->{pid}, POSIX::WNOHANG());
	if ($r == $self->{pid} || $r == -1) {
		$self->{done} = 1;
		my $st = $r == -1 ? 255 : ($? & 127 ? 128 + ($? & 127) : $? >> 8);
		CORE::kill('KILL', -$self->{pid});    # zaostali clan grupe (ESRCH se ignorise)
		my $cb = delete $self->{on_exit};
		if ($cb) { eval { $cb->($st); 1 } or warn "Waveform on_exit: $@" }
		return;
	}
	$self->{timer}->(POLL, sub { $self->_poll });
	return;
}

sub kill {
	my ($self) = @_;
	return if $self->{done};
	CORE::kill('TERM', -$self->{pid});
	$self->{timer}->(3, sub { CORE::kill('KILL', -$self->{pid}) unless $self->{done} });
	return;
}

1;

package Plugins::Waveform::Runner;

# Runs one sh command inside LMS: fork in its own process group (kill hits both sox and perl),
# stdout to /dev/null, stderr to $errfile. The end of the process is checked by a timer (waitpid WNOHANG);
# the LMS event loop may reap the children itself (waitpid then returns -1), so success does not depend on
# the exit code: the Worker checks whether the output file was written.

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
			for my $h (\*STDIN, \*STDOUT, \*STDERR) { untie *$h if tied *$h }    # LMS ties STDOUT/STDERR to its log
			open STDIN, '<', '/dev/null';
			open STDOUT, '>', '/dev/null';
			open STDERR, '>', ($a{errfile} // '/dev/null') or open STDERR, '>', '/dev/null';
			exec '/bin/sh', '-c', $a{cmd};    # POSIX sh: piCorePlayer (busybox) has no bash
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
		CORE::kill('KILL', -$self->{pid});    # a member of the group left behind (ESRCH is ignored)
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

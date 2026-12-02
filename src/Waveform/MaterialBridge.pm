package Plugins::Waveform::MaterialBridge;

# The block Material's custom.js uses to load our script (the waveform in place of the progress bar).
# Plain Perl, no Lyrion. Blocks of other plugins (AudioCD, Unified Music...) and any other code in
# custom.js are never touched: only the text between our markers changes. (Same as in the AudioCD plugin.)

use strict;
use warnings;
use utf8;

my $START = '// Waveform start';
my $END   = '// Waveform end';

my $BLOCK = <<"END_BLOCK";
$START
(function () {
    var script = document.createElement("script");
    script.src = "/plugins/Waveform/material/waveform-material.js?v=" + Math.floor(Date.now() / 3600000);
    document.body.appendChild(script);
})();
$END
END_BLOCK

# Removes only our block (with its trailing newline); without the block the text stays the same.
# Accepts \r\n. A leftover (start without an end): the marker is removed and, if our function follows
# right after it, that function up to the first "})();"; the code after it is not touched (nor other plugins' blocks).
sub remove_custom_js {
	my ($text) = @_;

	$text //= '';
	$text =~ s/^\Q$START\E[ \t]*\r?\n.*?^\Q$END\E[ \t]*(?:\r?\n|\z)//ms;
	$text =~ s/^\Q$START\E[ \t]*(?:\r?\n|\z)(?:\(function \(\) \{[^\n]*\n.*?^\}\)\(\);[ \t]*(?:\r?\n|\z))?//ms;
	$text =~ s/^\Q$END\E[ \t]*(?:\r?\n|\z)//m;
	return $text;
}

# Our block is at the end of the text, exactly once (calling again does not change the result).
sub merge_custom_js {
	my ($text) = @_;

	$text = remove_custom_js($text);
	$text .= "\n" if length $text && $text !~ /\n\z/;
	return $text . $BLOCK;
}

# Writes our block to <prefs>/material-skin/custom.js (creates the folder if needed); the rest of the file is not touched.
# The file is not written if the text does not change. Throws an exception on an I/O error.
sub install {
	my ($dir) = @_;

	return _rewrite("$dir/custom.js", \&merge_custom_js, 1);
}

# Removes our block from custom.js (a file that does not exist is not created).
sub uninstall {
	my ($dir) = @_;

	return _rewrite("$dir/custom.js", \&remove_custom_js, 0);
}

# Only ENOENT means "no file"; any other read error throws an exception (an existing file is never
# overwritten unless it was read). The write is atomic: a temporary file in the same folder, then rename;
# on an error the temporary file is deleted and the original stays.
sub _rewrite {
	my ($file, $fn, $create) = @_;

	my $current = '';
	my $mode;
	if (open my $in, '<:raw', $file) {
		local $/;
		$current = <$in>;
		defined $current or die "$file: $!";
		close $in or die "$file: $!";
		$mode = (stat $file)[2];
		$mode = $mode & 07777 if defined $mode;
	}
	elsif ($!{ENOENT}) {
		return 0 unless $create;
	}
	else {
		die "$file: $!";
	}
	my $new = $fn->($current);
	return 0 if $new eq $current;

	(my $parent = $file) =~ s{/[^/]*\z}{};
	require File::Path;
	File::Path::make_path($parent) unless -d $parent;

	my $tmp = "$file.waveform.$$";
	my $ok = eval {
		open my $out, '>:raw', $tmp or die "$tmp: $!\n";
		print {$out} $new or die "$tmp: $!\n";
		close $out or die "$tmp: $!\n";
		chmod $mode, $tmp if defined $mode;
		rename $tmp, $file or die "$file: $!\n";
		1;
	};
	unless ($ok) {
		my $err = $@;
		unlink $tmp;
		die $err;
	}
	return 1;
}

1;

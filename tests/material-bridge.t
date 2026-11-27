use strict;
use warnings;
use utf8;
use Test::More;

use Plugins::Waveform::MaterialBridge;

my $um = <<'JS';
// UnifiedMusic start
(function () {
    var script = document.createElement("script");
    script.src = "/plugins/UnifiedMusic/material/unified-material.js?v=" + Math.floor(Date.now() / 3600000);
    document.body.appendChild(script);
})();
// UnifiedMusic end
JS

sub count { my ($t, $re) = @_; my $n = () = $t =~ /$re/g; return $n }

# prazan custom.js
my $m = Plugins::Waveform::MaterialBridge::merge_custom_js('');
is count($m, qr{^// Waveform start$}m), 1, 'prazan: start marker jednom';
is count($m, qr{^// Waveform end$}m), 1, 'prazan: end marker jednom';
like $m, qr{/plugins/Waveform/material/waveform-material\.js\?v=" \+ Math\.floor\(Date\.now\(\) / 3600000\)}, 'blok ucitava skriptu sa verzijom po satu';

# tekst koji vec ima Unified Music blok
my $both = Plugins::Waveform::MaterialBridge::merge_custom_js($um);
is count($both, qr{^// UnifiedMusic start$}m), 1, 'UM blok prisutan';
is count($both, qr{^// UnifiedMusic end$}m), 1, 'UM kraj prisutan';
is count($both, qr{^// Waveform start$}m), 1, 'nas blok tacno jednom';
is index($both, $um), 0, 'UM blok netaknut (bajt po bajt, na pocetku)';

# ponovljen merge je idempotentan
my $again = Plugins::Waveform::MaterialBridge::merge_custom_js($both);
is $again, $both, 'ponovljen merge ne menja tekst';
is count($again, qr{^// Waveform start$}m), 1, 'i dalje jednom';

# korisnicki kod ispred ostaje
my $user = "// moj kod\nvar x = 1;\n";
my $mixed = Plugins::Waveform::MaterialBridge::merge_custom_js($user . $um);
like $mixed, qr/\A\Q$user$um\E/, 'korisnicki kod i UM ostaju ispred naseg bloka';
is Plugins::Waveform::MaterialBridge::merge_custom_js($mixed), $mixed, 'idempotentno i sa korisnickim kodom';

# nas blok usred teksta (iza njega ima koda): ostaje tacno jednom
my $mid = Plugins::Waveform::MaterialBridge::merge_custom_js($both . "// kasnije\n");
is count($mid, qr{^// Waveform start$}m), 1, 'nas blok jednom i kad iza ima koda';
like $mid, qr{// kasnije\n}, 'kod iza bloka ostaje';
is count($mid, qr{^// UnifiedMusic start$}m), 1, 'UM jednom';

# remove uklanja samo nas
is Plugins::Waveform::MaterialBridge::remove_custom_js($both), $um, 'remove: ostaje samo UM blok, bajt po bajt';
is Plugins::Waveform::MaterialBridge::remove_custom_js($m), '', 'remove: prazan ostatak';
is Plugins::Waveform::MaterialBridge::remove_custom_js($um), $um, 'remove: bez naseg bloka nista se ne menja';
is Plugins::Waveform::MaterialBridge::remove_custom_js(undef), '', 'remove: undef -> prazno';
is Plugins::Waveform::MaterialBridge::remove_custom_js($user . $both . "// kraj\n"), $user . $um . "// kraj\n", 'remove u sredini teksta';

# obrnut redosled: nas blok pa UM
my $rev = Plugins::Waveform::MaterialBridge::merge_custom_js('') . $um;
is Plugins::Waveform::MaterialBridge::remove_custom_js($rev), $um, 'remove: nas blok ispred UM';

# install/uninstall nad pravim folderom
{
	use File::Temp qw(tempdir);
	my $d = tempdir(CLEANUP => 1) . '/material-skin';
	sub slurp { open my $f, '<:raw', $_[0] or die "$_[0]: $!"; local $/; return <$f> }
	sub spew { open my $f, '>:raw', $_[0] or die "$_[0]: $!"; print {$f} $_[1]; close $f }

	is Plugins::Waveform::MaterialBridge::uninstall($d), 0, 'uninstall bez fajla: nista, ne pravi fajl';
	ok !-e "$d/custom.js", 'fajl nije napravljen';
	is Plugins::Waveform::MaterialBridge::install($d), 1, 'install pravi folder i fajl';
	is count(slurp("$d/custom.js"), qr{^// Waveform start$}m), 1, 'blok u fajlu';
	is Plugins::Waveform::MaterialBridge::install($d), 0, 'ponovni install ne menja fajl';

	spew("$d/custom.js", $um);
	Plugins::Waveform::MaterialBridge::install($d);
	my $f = slurp("$d/custom.js");
	is index($f, $um), 0, 'install: UM blok netaknut';
	is count($f, qr{^// Waveform start$}m), 1, 'install: nas blok jednom';
	is Plugins::Waveform::MaterialBridge::uninstall($d), 1, 'uninstall menja fajl';
	is slurp("$d/custom.js"), $um, 'uninstall: ostaje samo UM blok';

	spew("$d/custom.js", "var bez_novog_reda = 1;");
	Plugins::Waveform::MaterialBridge::install($d);
	like slurp("$d/custom.js"), qr{^// Waveform start$}m, 'blok pocinje u novom redu i kad fajl nema zavrsni newline';
}

# robusnost markera
{
	my $crlf = $um;
	$crlf =~ s/\n/\r\n/g;
	my $mc = Plugins::Waveform::MaterialBridge::merge_custom_js($crlf);
	is count($mc, qr{^// Waveform start\r?$}m), 1, 'CRLF: nas blok jednom';
	my $our = Plugins::Waveform::MaterialBridge::merge_custom_js('');
	(my $our_crlf = $our) =~ s/\n/\r\n/g;
	is Plugins::Waveform::MaterialBridge::remove_custom_js($crlf . $our_crlf), $crlf, 'CRLF: remove uklanja nas blok';
	is count(Plugins::Waveform::MaterialBridge::merge_custom_js($crlf . $our_crlf), qr{// Waveform start}), 1, 'CRLF: merge ne duplira';

	# start marker bez kraja (npr. rucno pokvaren fajl)
	(my $iife_only = $our) =~ s{\A// Waveform start\n}{};
	$iife_only =~ s{// Waveform end\n\z}{};
	my $dangling = "// Waveform start\n" . $iife_only;
	is Plugins::Waveform::MaterialBridge::remove_custom_js($user . $dangling . $um), $user . $um, 'start bez kraja: uklonjen sa svojim kodom, UM ostaje';
	my $mg = Plugins::Waveform::MaterialBridge::merge_custom_js($user . $dangling . $um);
	is count($mg, qr{// Waveform start}), 1, 'start bez kraja: merge ne duplira';
	is count($mg, qr{^// UnifiedMusic start$}m), 1, 'start bez kraja: UM jednom';
	is Plugins::Waveform::MaterialBridge::remove_custom_js($user . "// Waveform start\n" . $um), $user . $um, 'sam marker bez koda: samo marker se uklanja';
	is Plugins::Waveform::MaterialBridge::remove_custom_js($user . "// Waveform end\n"), $user, 'end bez starta: marker se uklanja';
	is count(Plugins::Waveform::MaterialBridge::merge_custom_js($user . "// Waveform start"), qr{// Waveform start}), 1, 'start na kraju bez novog reda';
}

# bezbedan upis
SKIP: {
	use File::Temp qw(tempdir);
	skip 'root zaobilazi dozvole', 10 if $> == 0;
	my $d = tempdir(CLEANUP => 1);
	my $file = "$d/custom.js";
	my $slurp = sub { open my $f, '<:raw', $_[0] or die "$_[0]: $!"; local $/; return <$f> };
	my $spew = sub { open my $f, '>:raw', $_[0] or die "$_[0]: $!"; print {$f} $_[1]; close $f };

	# nepročitan postojeci fajl: izuzetak, fajl nedirnut
	$spew->($file, $um);
	chmod 0000, $file;
	ok !eval { Plugins::Waveform::MaterialBridge::install($d); 1 }, 'install nad necitljivim fajlom baca izuzetak';
	like $@, qr/custom\.js/, 'poruka pominje fajl';
	ok !eval { Plugins::Waveform::MaterialBridge::uninstall($d); 1 }, 'uninstall nad necitljivim fajlom baca izuzetak';
	chmod 0644, $file;
	is $slurp->($file), $um, 'necitljiv fajl: sadrzaj (UM blok) netaknut';
	is_deeply [ glob("$d/*.waveform.*") ], [], 'nema privremenih fajlova';

	# neuspesan upis (folder bez dozvole za pisanje): original ostaje
	chmod 0555, $d;
	ok !eval { Plugins::Waveform::MaterialBridge::install($d); 1 }, 'neuspesan upis baca izuzetak';
	chmod 0755, $d;
	is $slurp->($file), $um, 'neuspesan upis: original netaknut';
	is_deeply [ glob("$d/*.waveform.*") ], [], 'neuspesan upis: nema privremenih fajlova';

	# mod se cuva
	chmod 0640, $file;
	Plugins::Waveform::MaterialBridge::install($d);
	is sprintf('%04o', (stat $file)[2] & 07777), '0640', 'mod postojeceg fajla se cuva';
	like $slurp->($file), qr{^// Waveform start$}m, 'upis uspeo';
}

# JS skripta (u run-tests.sh plugin je u $LIB/Plugins/Waveform)
(my $js = $INC{'Plugins/Waveform/MaterialBridge.pm'}) =~ s{MaterialBridge\.pm\z}{HTML/EN/plugins/Waveform/material/waveform-material.js};
ok -f $js, 'waveform-material.js postoji';
open my $fh, '<:encoding(UTF-8)', $js or die "$js: $!";
my $src = do { local $/; <$fh> };
like $src, qr{"waveform", "get", "url:"}, 'skripta trazi talas od LMS-a';
like $src, qr{lms-now-playing}, 'skripta nalazi Material now playing';
unlike $src, qr{UnifiedMusic|unified|AudioCD}i, 'skripta ne dira druge pluginove';

done_testing;

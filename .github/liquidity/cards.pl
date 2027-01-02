#!/usr/bin/perl
# Redraws the four small charts on the homepage's model cards, after update.pl: perl cards.pl [folder with taotensorlaw.com's two price files]
# It writes model-cards.json, which the homepage swaps in. Each chart is a list of SVG paths in the page's own order, 1200 by 400. If anything looks wrong, that pair keeps its last drawing
use strict; use warnings; use JSON::PP; use List::Util qw(min max); use FindBin; use File::Temp 'tempdir';
my ($W, $H, $PAD, $HOME) = (1200, 400, 16, $FindBin::Bin); my $OUT = "$HOME/../../model-cards.json"; my $from = shift;
sub slurp { open my $h, '<:raw', $_[0] or return ''; local $/; <$h> }
sub spit { open my $h, '>:raw', $_[0] or die "$_[0]: $!"; print $h $_[1]; close $h or die $! }
sub l10 { log($_[0]) / log(10) }
sub day { my @t = gmtime $_[0]; sprintf '%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3] }
# A path through whole-number points, each written as the step from the one before
sub line { my @p = map { [map { sprintf '%.0f', $_ } @$_] } @_; my $s = join ' ', map { ($p[$_][0] - $p[$_ - 1][0]) . ' ' . ($p[$_][1] - $p[$_ - 1][1]) } 1 .. $#p; $s =~ s/ -/-/g; "M$p[0][0] $p[0][1]l$s" }

# --- Global Liquidity, as its page opens: the last 10 years on log scales, with both lines filling the same height. Growth vs Bitcoin, then Total vs NASDAQ ---
sub liquidity {
  my $r = decode_json(slurp("$HOME/../../global-liquidity.json"))->{rows}; my $n = @$r; die "only $n weeks\n" if $n < 1878; my @level = map { $_->[2] } @$r; my @i = reverse map { $n - 1 - 2 * $_ } 0 .. 261;
  my $pair = sub { my ($main, $asset, @also) = @_; my ($lo, $hi, $a, $z) = (min(@$main), max(@$main), min(@$asset), max(@$asset)); my $top = max($hi, map { @$_ } @also); my $low = min($lo, map { @$_ } @also);
    my $y = sub { $PAD + ($top - $_[0]) / ($top - $low) * ($H - 2 * $PAD) }; my $path = sub { my $v = shift; line(map { [$_ * $W / $#i, $y->($v->[$_])] } 0 .. $#i) };
    ($y, $path->($main), $path->([map { $lo + ($_ - $a) / ($z - $a) * ($hi - $lo) } @$asset]), map { $path->($_) } @also) };
  my ($y, $growth, $bitcoin, $normal) = $pair->([map { l10($level[$_] / $level[$_ - 52]) } @i], [map { l10($r->[$_][3]) } @i], [map { my ($k, $s) = ($_, 0); $s += $level[$_] / $level[$_ - 52] for $k - 199 .. $k; l10($s / 200) } @i]); # the trend is the 200-week moving average of growth
  my (undef, $total, $nasdaq) = $pair->([map { l10($level[$_]) } @i], [map { l10($r->[$_][4]) } @i]);
  ($r->[-1][0], [sprintf('M0 %.0fH%d', $y->(0), $W), $normal, $bitcoin, $growth], [$nasdaq, $total]) }

# --- TAO Tensor Law: Bitcoin Ratio, then Power Law. The same sums as that page, with the 1st, 50th and 99th percentiles ---
sub tao {
  my $dir = $from || tempdir(CLEANUP => 1); my @file = ('price_data.json', 'bitcoin_price_data.json');
  if (!$from) { for (@file) { system('curl', '-sSfL', '--max-time', '60', '--retry', '2', '-o', "$dir/$_", "https://taotensorlaw.com/$_") and die "could not download $_\n" } }
  my ($tao, $btc) = map { +{ map { @$_ } @{decode_json(slurp("$dir/$_"))} } } @file;
  for (values %$tao, values %$btc) { die "a price is not a number above zero\n" unless $_ && $_ > 0 }
  my @all = sort { $a <=> $b } keys %$tao; my @d = grep { $btc->{$_} } @all; die 'only ' . @d . " days\n" if @d < 1400;
  my $pct = sub { my ($p, @v) = @_; @v = sort { $a <=> $b } @v; my $i = $p / 100 * $#v; my $l = int $i; my $u = min($l + 1, $#v); $v[$l] * (1 - $i + $l) + $v[$u] * ($i - $l) };
  my $n = 150; my @s = map { $d[sprintf '%.0f', $_ * $#d / $n] } 0 .. $n; my @ratio = map { l10($tao->{$_} / $btc->{$_}) } @d[-1400 .. -1]; my ($lo, $mid, $hi) = map { $pct->($_, @ratio) } 1, 50, 99;
  my @price = map { l10($tao->{$_}) } @s; my ($bottom, $trend, $top) = map { my $k = $_; [map { l10($btc->{$_}) + $k } @s] } $lo, $mid, $hi;
  my ($low, $high) = (min(@$bottom, @price), max(@$top, @price)); my $path = sub { my $v = shift; line(map { [$_ * $W / $n, $PAD + ($high - $v->[$_]) / ($high - $low) * ($H - 2 * $PAD)] } 0 .. $n) };
  my @ratio_chart = ($path->($top) . $path->($bottom), $path->($trend), $path->(\@price));
  # Straight lines on log price against log days since the Nakamoto launch, 485 days before the first price
  my @x = map { l10(sprintf('%.0f', ($_ - $all[0]) / 86400) + 486) } @all; my @y = map { l10($tao->{$_}) } @all; my ($sx, $sy, $sxx, $sxy) = (0) x 4; for (0 .. $#all) { $sx += $x[$_]; $sy += $y[$_]; $sxx += $x[$_] ** 2; $sxy += $x[$_] * $y[$_] }
  my $slope = (@all * $sxy - $sx * $sy) / (@all * $sxx - $sx * $sx); my @gap = map { $y[$_] - $slope * $x[$_] } 0 .. $#all; my ($p1, $p50, $p99) = map { $pct->($_, @gap) } 1, 50, 99;
  my ($pb, $pt) = (min($slope * $x[0] + $p1, @y), max($slope * $x[-1] + $p99, @y)); my $py = sub { $PAD + ($pt - $_[0]) / ($pt - $pb) * ($H - 2 * $PAD) }; my ($j, @p) = (0);
  for my $i (0 .. $n) { my $u = $x[0] + ($x[-1] - $x[0]) * $i / $n; $j++ while $j < $#all && $x[$j] < $u; push @p, [$i * $W / $n, $py->($y[$j])] }
  my $straight = sub { sprintf 'M0 %.0fL%d %.0f', $py->($slope * $x[0] + $_[0]), $W, $py->($slope * $x[-1] + $_[0]) };
  (day($all[-1]), \@ratio_chart, [$straight->($p99) . $straight->($p1), $straight->($p50), line(@p)]) }

my $old = eval { decode_json(slurp($OUT)) } || { to => ['', ''], charts => [[], [], [], []] }; my ($to, $charts) = @$old{'to', 'charts'}; my @log;
for (['Global Liquidity', 0, \&liquidity], ['TAO Tensor Law', 1, \&tao]) { my ($name, $k, $draw) = @$_;
  my ($last, @new) = eval { my ($d, @c) = $draw->(); die "older than the last drawing ($d)\n" if $d lt $to->[$k]; for (map { @$_ } @c) { die "a path is not clean\n" unless /^M[\dMLHl .-]+$/ } ($d, @c) };
  if (@new == 2) { $to->[$k] = $last; @$charts[2 * $k, 2 * $k + 1] = @new; push @log, "$name to $last" } else { (my $why = $@ || 'unknown') =~ s/\s+/ /g; push @log, "$name NOT REDRAWN ($why)" } }
spit($OUT, JSON::PP->new->canonical->encode({ to => $to, charts => $charts }) . "\n");
my $line = 'Homepage charts: ' . join(', ', @log) . "\n"; print $line; my $log = slurp("$HOME/update.log"); spit("$HOME/update.log", $log . $line) if $log;

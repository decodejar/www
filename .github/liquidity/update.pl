#!/usr/bin/perl
# Daily update for the Global Liquidity Index page.
# Downloads each source, checks it, merges it into series/*.csv and rewrites the page's data file.
# A source that fails or looks wrong is skipped, and its last good figures stay in use.
# Needs perl and curl only. Usage: perl update.pl [--offline] [--skip=NAME,NAME] [--accept=NAME,NAME]
# --accept lets a genuine large jump through for the named sources, after you have checked it.
use strict; use warnings;
use Time::Local 'timegm'; use JSON::PP; use File::Temp 'tempdir'; use File::Basename; use Cwd 'abs_path';
use IO::Uncompress::Unzip qw($UnzipError);

my $HOME = dirname(abs_path($0));
my $OUT = $ENV{GLI_OUT} || "$HOME/../../global-liquidity.json"; # The file the page loads
my $offline = grep { $_ eq '--offline' } @ARGV;
my %skip = map { $_ => 1 } map { /^--skip=(.*)/ ? split(/,/, $1) : () } @ARGV;
my %accept = map { $_ => 1 } map { /^--accept=(.*)/ ? split(/,/, $1) : () } @ARGV;
my $BOK = $ENV{BOK_KEY} || 'sample';          # The sample key returns 10 rows a call, enough for daily use
my $RU_SCALE = 72.452673e12 / 69318491e6;     # Balance sheet / central bank survey, January 2026
my $today = int(time / 86400);

sub dn { my ($y, $m, $d) = @_; int(timegm(0, 0, 0, $d, $m - 1, $y) / 86400) }
sub iso { my @g = gmtime($_[0] * 86400); sprintf '%04d-%02d-%02d', $g[5] + 1900, $g[4] + 1, $g[3] }
sub slurp { open my $h, '<:raw', $_[0] or return ''; local $/; my $t = <$h>; defined $t ? $t : '' }
sub text { my $t = slurp($_[0]); $t =~ s/[\0\r\n]//g; $t =~ s/<[^>]*>/ /g; $t =~ s/&nbsp;/ /g; $t =~ s/\s+/ /g; $t }
sub spit { my ($f, $t) = @_; open my $h, '>:raw', "$f.new" or die "$f: $!"; print $h $t; close $h or die $!; rename "$f.new", $f or die "$f: $!" }

# name => [largest believable step between readings, days before it counts as late, currency, in US dollars, zero if missing, sign]
my %S = (
  US_M2 => [.1, 75, 'usd', 1], US_CB => [.25, 21, 'usd', 1], US_TGA => [9, 21, 'usd', 1, 0, -1], US_RRP => [1e9, 14, 'usd', 1, 1, -1],
  EU_M2 => [.1, 100, 'eur'], JP_M2 => [.1, 100, 'jpy'], GB_M2 => [.1, 100, 'gbp'], CA_M2 => [.1, 130, 'cad'], BR_M2 => [.1, 100, 'brl'],
  RU_M2 => [.2, 100, 'rub'], KR_M2 => [.1, 130, 'krw'], CN_M2 => [.1, 80, 'cny'], IN_M2 => [.35, 75, 'inr'],
  AU_M2 => [.1, 100, 'aud'], CH_M2 => [.1, 100, 'chf'], TW_M2 => [.1, 100, 'twd'], HK_M2 => [.15, 130, 'hkd'], TW_CB => [.2, 100, 'twd'],
  EU_CB => [.25, 28, 'eur'], JP_CB => [.2, 100, 'jpy'], RU_CB => [.35, 100, 'rub'],
  (map { $_->[0] . '_CB' => [.6, 215, $_->[1]] } ['CN', 'cny'], ['IN', 'inr'], ['GB', 'gbp'], ['BR', 'brl'], ['CA', 'cad'], ['KR', 'krw'], ['AU', 'aud'], ['CH', 'chf'], ['HK', 'hkd']),
  USDT => [1e9, 7, 'usd', 1, 1], USDC => [1e9, 7, 'usd', 1, 1],
  (map { 'FX_' . $_ => [.35, 21] } qw(cny eur jpy inr gbp brl cad rub krw sek chf aud hkd twd)), BTC => [1e9, 5], NASDAQ => [.35, 10],
);

mkdir "$HOME/series";
my (%D, @log, %failed);
for my $n (keys %S) { for (split /\n/, slurp("$HOME/series/$n.csv")) { $D{$n}{dn($1, $2, $3)} = $4 if /^(\d{4})-(\d\d)-(\d\d),(\S+)/ } $D{$n} ||= {} }
sub last_day { my ($m) = sort { $b <=> $a } keys %{$D{$_[0]}}; $m }
sub fail { my ($n, $why) = @_; $failed{$n} = $why; push @log, "FAILED $n: $why" }

# Merge new readings. Any that jump too far from the reading before are refused, unless already on file.
sub merge {
  my ($n, $new) = @_; my $d = $D{$n}; my ($add, $bad) = (0, 0);
  return fail($n, 'nothing readable in the download') unless %$new;
  my @old = sort { $a <=> $b } keys %$d; my $trust = !@old || $accept{$n}; # A first load has nothing to compare with
  my $prev; for (@old) { last if $_ >= (sort { $a <=> $b } keys %$new)[0]; $prev = $d->{$_} }
  for my $t (sort { $a <=> $b } keys %$new) {
    my $v = $new->{$t}; next if $t > $today + 1;
    if ($v !~ /^-?\d+(\.\d+)?(e[+-]?\d+)?$/i || ($v <= 0 && $n ne 'US_RRP') || (!$trust && $prev && abs($v / $prev - 1) > $S{$n}[0] && !($d->{$t} && abs($v / $d->{$t} - 1) < .05))) { $bad++; next }
    $add++ if !defined $d->{$t}; $d->{$t} = $v; $prev = $v }
  fail($n, "$bad readings refused as unbelievable") if $bad;
  push @log, "$n: $add new, latest " . iso(last_day($n)) if $add;
}

# --- Downloads. Each entry is [file, url, user agent]; four at a time ---
my $tmp = tempdir(CLEANUP => 1); my $st = eval { decode_json(slurp("$HOME/series/state.json")) } || {}; my %state = %$st;
sub get {
  my @l = @_ or return; my $c = "parallel\nparallel-max = 4\n";
  $c .= join "next\n", map { my ($f, $u, $a) = @$_; "url = \"$u\"\noutput = \"$f\"\nsilent\nlocation\nfail\ncompressed\nmax-time = 60\nretry = 2\n" . ($a ? "user-agent = \"$a\"\n" : '') } @l;
  spit("$tmp/c.txt", $c); chdir $tmp; system 'curl', '--config', 'c.txt'; chdir $HOME }

sub since { my ($n, $days) = @_; my $l = last_day($n); iso($l ? $l - $days : dn(2008, 1, 1)) }
my %fred = (US_M2 => ['WM2NS', 1e9], US_CB => ['WALCL', 1e6], US_TGA => ['WTREGEN', 1e6], US_RRP => ['RRPONTSYD', 1e9], EU_CB => ['ECBASSETSW', 1e6], JP_CB => ['JPNASSETS', 1e8],
  FX_cny => ['DEXCHUS', 1], FX_eur => ['DEXUSEU', 1], FX_jpy => ['DEXJPUS', 1], FX_inr => ['DEXINUS', 1], FX_gbp => ['DEXUSUK', 1], FX_brl => ['DEXBZUS', 1],
  FX_cad => ['DEXCAUS', 1], FX_krw => ['DEXKOUS', 1], FX_sek => ['DEXSDUS', 1], FX_chf => ['DEXSZUS', 1],
  FX_aud => ['DEXUSAL', 1], FX_hkd => ['DEXHKUS', 1], FX_twd => ['DEXTAUS', 1], NASDAQ => ['NASDAQCOM', 1]);
my @BIS = qw(CN IN GB BR CA KR AU CH HK);
my $M = 'Mozilla/5.0'; my $PBC = 'http://www.pbc.gov.cn'; my $RBI = 'https://www.rbi.org.in'; my $WSS = '/publications/weekly-statistical-supplement/monthly-issues';
my @g = gmtime; my $Y = $g[5] + 1900; my $ym = sprintf '%04d%02d', $Y, $g[4] + 1;

unless ($offline) {
  my $bis = !$state{bis} || $today - $state{bis} >= 7 || grep { !last_day("${_}_CB") } @BIS; my $india = $today - (last_day('IN_M2') || 0) > 14;
  my ($ky, $km) = split /-/, since('KR_M2', 200); my $by = (split /-/, since('BR_M2', 400))[0]; my $ry = (split /-/, since('RU_M2', 400))[0];
  my ($ry2, $rm, $rd) = split /-/, since('FX_rub', 30);
  my @l = ((map { ["$_.csv", "https://fred.stlouisfed.org/graph/fredgraph.csv?id=$fred{$_}[0]&cosd=" . since($_, 400)] } sort keys %fred),
    ['EU_M2', 'https://data-api.ecb.europa.eu/service/data/BSI/M.U2.Y.V.M20.X.1.U2.2300.Z01.E?format=csvdata&startPeriod=' . substr(since('EU_M2', 400), 0, 7), $M],
    ['JP_M2', 'https://www.stat-search.boj.or.jp/api/v1/getDataCode?format=json&lang=en&db=MD02&code=MAM1NAM2M2MO&startDate=' . join('', (split /-/, since('JP_M2', 400))[0, 1]) . "&endDate=${Y}12", $M],
    ['GB_M2', 'https://www.bankofengland.co.uk/boeapps/database/_iadb-fromshowcolumns.asp?csv.x=yes&Datefrom=01/Jan/' . (split /-/, since('GB_M2', 400))[0] . '&Dateto=now&SeriesCodes=LPMVWYH&CSVF=TN&UsingCodes=Y&VPD=Y&VFD=N', $M],
    ['CA_M2', 'https://www.bankofcanada.ca/valet/observations/V41552796/json?start_date=' . since('CA_M2', 400), $M],
    ['BR_M2', "https://api.bcb.gov.br/dados/serie/bcdata.sgs.27810/dados?formato=json&dataInicial=01/01/$by&dataFinal=31/12/$Y", $M],
    ['RU_M2', "https://www.cbr.ru/dataservice/data?y1=$ry&y2=$Y&publicationId=5&datasetId=7", $M],
    ['RU_CB', 'https://www.cbr.ru/vfs/eng/statistics/credit_statistics/survey/survey_cb_e.xlsx', $M],
    ['FX_rub', sprintf('https://www.cbr.ru/scripts/XML_dynamic.asp?date_req1=%s/%s/%s&date_req2=%02d/%02d/%04d&VAL_NM_RQ=R01235', $rd, $rm, $ry2, $g[3], $g[4] + 1, $Y), $M],
    ['KR_M2', "https://ecos.bok.or.kr/api/StatisticSearch/$BOK/json/en/1/10/161Y006/M/$ky$km/$ym/BBHA00", $M],
    ['CN_M2', "$PBC/diaochatongjisi/116219/116225/index.html", $M],
    ['AU_M2', 'https://www.rba.gov.au/statistics/tables/csv/d3-data.csv', $M],
    ['CH_M2', 'https://data.snb.ch/api/cube/snbmonagg/data/csv/en?dimSel=D0(B),D1(GM2)&fromDate=' . substr(since('CH_M2', 400), 0, 7), $M],
    ['HK_M2', 'https://api.hkma.gov.hk/public/market-data-and-statistics/monthly-statistical-bulletin/money/supply-adjusted?pagesize=1000&sortby=end_of_month&sortorder=desc', $M],
    (map { [$_->[0], "https://cpx.cbc.gov.tw/API/DataAPI/Get?FileName=$_->[1]", $M] } ['TW_M2', 'EF17M01en'], ['TW_CB', 'EF23M01en']),
    ($india ? ['IN_M2', "$RBI$WSS", $M] : ()),
    ($bis ? ['BIS', 'https://data.bis.org/static/bulk/WS_CBTA_csv_flat.zip'] : ()),
    ['USDT', 'https://stablecoins.llama.fi/stablecoincharts/all?stablecoin=1'], ['USDC', 'https://stablecoins.llama.fi/stablecoincharts/all?stablecoin=2'],
    ['BTC', 'https://community-api.coinmetrics.io/v4/timeseries/asset-metrics?assets=btc&metrics=PriceUSD&frequency=1d&page_size=10000&start_time=' . (last_day('BTC') ? since('BTC', 30) : '2010-07-18')]);
  get(grep { (my $n = $_->[0]) =~ s/\.csv$//; !$skip{$n} } @l);

  # Second step: pages that the first downloads point to
  my (@cn, @more); my $p = slurp("$tmp/CN_M2"); $p =~ s/[\r\n\0]//g;
  my %m = ("\xe4\xb8\x80\xe5\xad\xa3\xe5\xba\xa6" => 3, "\xe4\xb8\x8a\xe5\x8d\x8a\xe5\xb9\xb4" => 6, "\xe5\x89\x8d\xe4\xb8\x89\xe5\xad\xa3\xe5\xba\xa6" => 9, '' => 12); # Q1, H1, Q1-Q3, full year
  while ($p =~ /href="([^"]+)"[^>]*>(\d{4})\xe5\xb9\xb4(?:(\d+)\xe6\x9c\x88|([^<\d]*?))\xe9\x87\x91\xe8\x9e\x8d\xe7\xbb\x9f\xe8\xae\xa1\xe6\x95\xb0\xe6\x8d\xae\xe6\x8a\xa5\xe5\x91\x8a/g) { # "<year><period>financial statistics report"
    my ($u, $y, $mo) = ($1, $2, $3 || $m{$4 // ''}); next unless $mo; my $t = dn($y, $mo, 1);
    push @cn, [$t, "cn$t"] and push @more, ["cn$t", $PBC . $u, $M] if !$D{CN_M2}{$t} && !grep { $_->[0] == $t } @cn }
  # India: the list of weekly issues (newest first), then that issue, then its money stock table
  my ($issue) = slurp("$tmp/IN_M2") =~ m{href="(\Q$WSS\E/weekly-statistical-supplement-[^"/?#]+)"}; push @more, ['issue', $RBI . $issue, $M] if $issue;
  get(@more); my ($table) = slurp("$tmp/issue") =~ m{href="(/[^"]*/money-stock-components-and-sources[^"]*)"}; get(['in', $RBI . $table, $M]) if $table;

  # --- Read each download. A parser that dies only loses its own source ---
  my $try = sub { my ($n, $f) = @_; return if $skip{$n} && push @log, "$n: skipped"; my %h; eval { $f->(\%h); 1 } or return fail($n, 'could not read the download'); merge($n, \%h) };
  my $js = sub { decode_json(slurp("$tmp/$_[0]")) };
  for my $n (sort keys %fred) { $try->($n, sub { for (split /\n/, slurp("$tmp/$n.csv")) { $_[0]{dn($1, $2, $3)} = $4 * $fred{$n}[1] if /^(\d{4})-(\d\d)-(\d\d),(-?[\d.]+)/ } }) }
  $try->('EU_M2', sub { for (split /\n/, slurp("$tmp/EU_M2")) { my @f = split /,/; $_[0]{dn($1, $2, 1)} = $f[13] * 1e6 if ($f[12] // '') =~ /^(\d{4})-(\d\d)$/ } });
  $try->('JP_M2', sub { my $t = slurp("$tmp/JP_M2"); my ($d) = $t =~ /"SURVEY_DATES":\s*\[([^\]]*)/; my ($v) = $t =~ /"VALUES":\s*\[([^\]]*)/; my @d = split /,/, $d; my @v = split /,/, $v;
    for (0 .. $#d) { $_[0]{dn($1, $2, 1)} = $v[$_] * 1e8 if $v[$_] =~ /\d/ && $d[$_] =~ /(\d{4})(\d\d)/ } });
  my %mo = (Jan => 1, Feb => 2, Mar => 3, Apr => 4, May => 5, Jun => 6, Jul => 7, Aug => 8, Sep => 9, Oct => 10, Nov => 11, Dec => 12);
  $try->('GB_M2', sub { for (split /\n/, slurp("$tmp/GB_M2")) { $_[0]{dn($2, $mo{$1}, 1)} = $3 * 1e6 if /^\d+ (\w{3}) (\d{4}),(\d+)/ } });
  $try->('CA_M2', sub { for (@{$js->('CA_M2')->{observations}}) { my $v = $_->{V41552796}{v}; $_[0]{dn($1, $2, 1)} = $v * 1e6 if $v && $_->{d} =~ /^(\d+)-(\d+)/ } });
  $try->('BR_M2', sub { for (@{$js->('BR_M2')}) { $_[0]{dn($2, $1, 1)} = $_->{valor} * 1e3 if $_->{data} =~ m{\d+/(\d+)/(\d+)} } });
  # Russia dates each reading the first of the next month
  $try->('RU_M2', sub { for (@{$js->('RU_M2')->{RawData}}) { next unless $_->{element_id} == 12 && $_->{date} =~ /^(\d+)-(\d+)/; my ($y, $m) = $2 > 1 ? ($1, $2 - 1) : ($1 - 1, 12); $_[0]{dn($y, $m, 1)} = $_->{obs_val} * 1e9 } });
  $try->('KR_M2', sub { for (@{$js->('KR_M2')->{StatisticSearch}{row}}) { $_[0]{dn($1, $2, 1)} = $_->{DATA_VALUE} * 1e9 if $_->{TIME} =~ /^(\d{4})(\d\d)$/ } });
  # Australia publishes M3, not M2. Its column is found by name, and the figures must still be in billions
  $try->('AU_M2', sub { my @l = split /\r?\n/, slurp("$tmp/AU_M2"); my ($n) = grep { /^Title,/ } @l; my ($u) = grep { /^Units,/ } @l; my @n = split /,/, $n; my ($i) = grep { $n[$_] eq 'M3' } 0 .. $#n; die unless $i && (split /,/, $u)[$i] =~ /billion/i;
    for (@l) { my @f = split /,/; $_[0]{dn($2, $1, 1)} = $f[$i] * 1e9 if $f[0] && $f[0] =~ m{^\d\d/(\d\d)/(\d{4})$} && $2 >= 2008 && $f[$i] } });
  $try->('CH_M2', sub { for (split /\n/, slurp("$tmp/CH_M2")) { $_[0]{dn($1, $2, 1)} = $3 * 1e6 if /^"(\d{4})-(\d\d)";"B";"GM2";"([\d.]+)"/ && $1 >= 2008 } });
  $try->('HK_M2', sub { for (@{$js->('HK_M2')->{result}{records}}) { $_[0]{dn($1, $2, 1)} = $_->{m2_total} * 1e6 if $_->{m2_total} && $_->{end_of_month} =~ /^(\d{4})-(\d\d)$/ && $1 >= 2008 } });
  # Taiwan: each row is the month, then an amount and a growth rate for every column
  for my $c (['TW_M2', 'Monetary aggregates-M2'], ['TW_CB', 'Total assets = Total lia. & equity']) { $try->($c->[0], sub { my $j = $js->($c->[0]); my @n = map { $_->{data} } @{$j->{data}{structure}{Table1}}; my ($i) = grep { $n[$_] eq $c->[1] } 0 .. $#n;
    die unless defined $i && $j->{meta}{units} =~ /^Millions of N\.T\. dollars/; for (@{$j->{data}{dataSets}}) { my $v = $_->[1 + 2 * $i]; $_[0]{dn($1, $2, 1)} = $v * 1e6 if $v =~ /^\d/ && $_->[0] =~ /^(\d{4})M(\d\d)$/ && $1 >= 2008 } }) }
  $try->('FX_rub', sub { my $t = slurp("$tmp/FX_rub"); while ($t =~ /Date="(\d+)\.(\d+)\.(\d+)".*?<Value>([\d,]+)/gs) { my ($k, $v) = (dn($3, $2, $1), $4); $v =~ s/,/./; $_[0]{$k} = $v } });
  $try->('RU_CB', sub { my $h = $_[0]; my $part = sub { my $z = IO::Uncompress::Unzip->new("$tmp/RU_CB", Name => $_[0]) or die; local $/; <$z> };
    my ($rid) = $part->('xl/workbook.xml') =~ /<sheet [^>]*name="Short Form"[^>]*r:id="([^"]+)"/ or die; my ($rel) = grep { /Id="$rid"/ } $part->('xl/_rels/workbook.xml.rels') =~ /<Relationship [^>]*>/g;
    my ($f) = $rel =~ /Target="([^"]+)"/; $f =~ s{^/?(xl/)?}{xl/}; my $x = $part->($f); my %c;
    while ($x =~ /<c r="([A-Z]+)([1235])"([^>]*)><v>([^<]+)</g) { $c{$1}{$2} = $4 unless $3 =~ /t="s"/ }
    for (values %c) { next unless $_->{1} && $_->{2}; my ($y, $m) = split /-/, iso($_->{1} - 25569 - 1); $h->{dn($y, $m, 1)} = ($_->{2} + $_->{3} + $_->{5}) * 1e6 * $RU_SCALE } });
  if ($skip{CN_M2}) { push @log, 'CN_M2: skipped' } elsif ($p !~ /\xe9\x87\x91\xe8\x9e\x8d\xe7\xbb\x9f\xe8\xae\xa1/) { fail('CN_M2', 'could not read the list of reports') }
  elsif (@cn) { $try->('CN_M2', sub { for (@cn) { my $t = slurp("$tmp/$_->[1]"); $t =~ s/<[^>]*>|&nbsp;|\s//g; $_[0]{$_->[0]} = $1 * 1e12 if $t =~ /M2(?:\)|\xef\xbc\x89)\xe4\xbd\x99\xe9\xa2\x9d([\d.]+)\xe4\xb8\x87\xe4\xba\xbf/ } }) } # "M2 balance <n> trillion"
  # India publishes M3 and its parts; currency + demand deposits + other deposits stands in for M2
  if ($india) { $try->('IN_M2', sub { my $t = text("$tmp/in"); $t =~ s/(\d),(?=\d)/$1/g; my ($m, $d, $y) = $t =~ /Date ?: ?([A-Za-z]{3})[a-z]* (\d+) ?,? ?(\d{4})/; $m = $mo{$m} if $m; ($d, $m, $y) = $t =~ m{Date ?: ?(\d\d)/(\d\d)/(\d{4})} unless $m; die unless $m; my $s = 0;
    my $u = $t =~ /\([^()]{0,30}billion\s*\)/i ? 1e9 : $t =~ /\([^()]{0,30}crore\s*\)/i ? 1e7 : die; # RBI has switched units before
    for my $k ("Currency with the Public", "Demand Deposits with Banks", "Other\\S* Deposits with (?:the )?(?:Reserve Bank|RBI)") { $t =~ /$k ([\d.]+) ([\d.]+)/ or die; $s += $2 } my $day = dn($y, $m, $d) - 10; $day = last_day('IN_M2') if $day < (last_day('IN_M2') || 0); $_[0]{$day} = $D{IN_M2}{$day} || $s * $u }) }
  if ($bis) { my %b; my %want = map { $_ => 1 } @BIS; my $z = IO::Uncompress::Unzip->new("$tmp/BIS");
    if ($z) { while (defined(my $l = <$z>)) { next unless $l =~ /,M: Monthly,(\w\w): [^,]*,B: [^,]*,XDC: [^,]*,[^,]*,[^,]*,(\d{4})-(\d\d),([\d.]+),/; $b{$1}{dn($2, $3, 1)} = $4 * 1e9 if $want{$1} && $2 >= 2008 } }
    $try->("${_}_CB", sub { %{$_[0]} = %{$b{$_[1] // $_} || {}} }) for sort keys %want; $state{bis} = $today if keys %b == @BIS }
  for my $n ('USDT', 'USDC') { $try->($n, sub { for (@{$js->($n)}) { my $v = $_->{totalCirculating}{peggedUSD}; $_[0]{int($_->{date} / 86400)} = $v if $v } }) }
  $try->('BTC', sub { for (@{$js->('BTC')->{data}}) { $_[0]{dn($1, $2, $3)} = $_->{PriceUSD} if $_->{PriceUSD} && $_->{time} =~ /^(\d+)-(\d+)-(\d+)/ } });
  for my $n (keys %S) { my $d = $D{$n}; spit("$HOME/series/$n.csv", join '', map { iso($_) . ",$d->{$_}\n" } sort { $a <=> $b } keys %$d) if %$d }
  spit("$HOME/series/state.json", encode_json(\%state));
}

# --- Weekly totals: economic data as it stood on the Monday, exchange rates and price at the week's end. This matches TradingView best ---
my %K = map { my $n = $_; $n => [sort { $a <=> $b } keys %{$D{$n}}] } keys %S;
sub at { my ($n, $t) = @_; my $k = $K{$n}; return undef if !@$k || $t < $k->[0]; my ($a, $b) = (0, $#$k); while ($a < $b) { my $m = int(($a + $b + 1) / 2); $k->[$m] <= $t ? ($a = $m) : ($b = $m - 1) }
  my $v = $D{$n}{$k->[$a]}; # Fill gaps of over 45 days between two readings along a straight line
  $v += ($D{$n}{$k->[$a + 1]} - $v) * ($t - $k->[$a]) / ($k->[$a + 1] - $k->[$a]) if $a < $#$k && $k->[$a + 1] - $k->[$a] > 45; $v }
my @parts = grep { !/^FX_|^BTC$|^NASDAQ$/ } keys %S; my (@rows, @week);
for (my $t = dn(1991, 1, 7); $t <= $today; $t += 7) {
  my $e = $t + 6; my (%v, $missing);
  for my $n (@parts) { my (undef, undef, $c, undef, $zero, $sign) = @{$S{$n}}; my $v = at($n, $t); if (!defined $v) { $missing = 1 unless $zero; next }
    if ($c ne 'usd') { my $r = at("FX_$c", $e); if (!$r) { $missing = 1; next } $v *= $c =~ /eur|gbp|aud/ ? $r : 1 / $r } $v{$n} = $v * ($sign || 1) }
  my %f = map { $_ => at("FX_$_", $e) } qw(eur jpy gbp cad sek chf);
  my $dxy = 50.14348112 * $f{eur} ** -.576 * $f{jpy} ** .136 * $f{gbp} ** -.119 * $f{cad} ** .091 * $f{sek} ** .042 * $f{chf} ** .036;
  # Closing prices. A new week shows the last close until it has one of its own
  my @p = map { last_day($_) >= $t - 7 ? at($_, $e) : undef } qw(BTC NASDAQ);
  push @week, [\%v, 100 / $dxy]; push @rows, [$t, ($missing ? (undef, undef) : sums(\%v, 100 / $dxy, keys %v)), @p] }
# The total, and the same with the US part adjusted for the dollar
sub sums { my ($v, $d, @n) = @_; my ($s, $u) = (0, 0); for (@n) { $s += $v->{$_}; $u += $v->{$_} if $S{$_}[3] } ($s / 1e12, ($s + $u * ($d - 1)) / 1e12) }
# Early weeks, before every source had begun, are worked backwards: each moves as the sources present in both weeks did, so that one starting is not a jump
for my $i (reverse 0 .. $#rows - 1) { next if defined $rows[$i][1]; my ($p, $q) = @week[$i, $i + 1]; my @both = grep { defined $q->[0]{$_} } keys %{$p->[0]}; my @a = sums(@$p, @both); my @b = sums(@$q, @both);
  $rows[$i][$_ + 1] = $rows[$i + 1][$_ + 1] * $a[$_] / $b[$_] for 0, 1 }

# --- Final checks before the live file is replaced ---
my $old = slurp($OUT); my @o = $old =~ /^\["(\d{4}-\d\d-\d\d)",([\d.]+)/mg; my %was = @o; my $why;
$why = 'no rows' unless @rows; $why ||= "most downloads failed" if keys %failed > 12;
$why ||= 'fewer rows than before' if @rows < keys %was;
if (!$why) { my ($l) = sort { $b cmp $a } keys %was; my ($r) = grep { $l && iso($_->[0]) eq $l } @rows; $why = "the total for $l moved more than 5%" if $r && abs($r->[1] / $was{$l} - 1) > .05 }
my @late = sort grep { my $l = last_day($_); !$l || $today - $l > $S{$_}[1] } keys %S; push @log, 'LATE ' . join ', ', map { "$_ (" . (last_day($_) ? iso(last_day($_)) : 'none') . ')' } @late if @late;
if ($why) { push @log, "NOT PUBLISHED: $why" }
else { # Weekly rows: Monday date, liquidity in USD trillions, same with the DXY adjustment, Bitcoin close, NASDAQ Composite close. Sources: last date, days before it counts as late
  spit($OUT, sprintf("{\"updated\":\"%s\",\"sources\":{%s},\"rows\":[\n%s\n]}\n", iso($today), join(',', map { sprintf '"%s":["%s",%d]', $_, last_day($_) ? iso(last_day($_)) : '', $S{$_}[1] } sort keys %S),
    join ",\n", map { sprintf '["%s",%.2f,%.2f,%s,%s]', iso($_->[0]), $_->[1], $_->[2], map { defined $_ ? 0 + sprintf('%.5g', $_) : 'null' } @$_[3, 4] } @rows));
  push @log, sprintf 'Published %d weeks. Latest total %.2f trillion', scalar @rows, $rows[-1][1] }
my @n = gmtime; my $stamp = sprintf '%s %02d:%02d UTC', iso($today), @n[2, 1]; my $out = "== $stamp\n" . join('', map { "$_\n" } @log); print $out;
my @keep = split /(?=^== )/m, slurp("$HOME/update.log"); splice @keep, 0, @keep - 59 if @keep > 59; spit("$HOME/update.log", join('', @keep) . $out);
exit($why ? 1 : 0);

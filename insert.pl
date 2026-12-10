#!/usr/bin/perl
# insert.pl <源文件> <代码片段文件>
# 把片段插到 PhxAMDFB::start() 里 PFBLOG("panel published"...) 之后（锚点是
# `"running" : "MISSING");` 这一行的换行）。插不进去就报错退出，绝不静默成功。
use strict;
use warnings;

my ($src, $inc) = @ARGV;
local $/;

open(my $f, '<', $src) or die "open $src: $!";
my $s = <$f>;
close($f);

open(my $g, '<', $inc) or die "open $inc: $!";
my $code = <$g>;
close($g);

my $anchor = qq{"running" : "MISSING");\n};
die "anchor not found in $src\n" if index($s, $anchor) < 0;
die "already patched\n" if index($s, 'paint test: gradient written') >= 0;

$s =~ s/\Q$anchor\E/$anchor$code/;

open(my $o, '>', $src) or die "write $src: $!";
print $o $s;
close($o);
print "  ✓ paint patch inserted\n";

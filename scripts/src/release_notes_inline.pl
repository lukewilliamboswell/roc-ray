use strict;
use warnings;
use Encode qw(encode_utf8);
use JSON::PP qw(decode_json);

binmode STDIN;
binmode STDOUT;

# Python's Unicode word and whitespace classes, including its ASCII separators.
my $word = qr/[\p{L}\p{N}_]/;
my $space = qr/[\p{White_Space}\x1C-\x1F]/;
my $nonspace = qr/[^\p{White_Space}\x1C-\x1F]/;
my $id = qr/[\p{L}\p{N}_.-]+/;
local $/;
my $data = decode_json(<STDIN>);
my @fields;

if ($ARGV[0] eq "classify") {
    my @lines = split /\r\n|[\n\r\x0B\x0C\x1C-\x1E\x85\x{2028}\x{2029}]/, $data, -1;
    pop @lines if @lines && $lines[-1] eq "";
    for my $line (@lines) {
        my $kind =
            $line =~ /\A\[(?:#$id|\[$id\])\]\z/ ? "anchor" :
            $line =~ /\A\[source(?:,[\p{L}\p{N}_+-]+)?\]\z/ ? "source" :
            $line =~ /\A\[cols="[^"]*"(?:,$space*options="header")?\]\z/
                ? (index($line, 'options="header"') >= 0 ? "table-header" : "table")
                : "plain";
        push @fields, $kind, $line, quoted($line);
    }
} elsif ($ARGV[0] eq "inline") {
    for my $request (@$data) {
        my ($line, $text) = @{$request}{qw(line text)};
        my @code_spans;
        $text =~ s/`([^`]*)`/
            my $code = $1;
            $code =~ s{\A\+(.*)\+\z}{$1};
            push @code_spans, "`$code`";
            "\0$#code_spans\0";
        /gex;
        $text =~ s{<<($id),([^>]+)>>}{[$2](#$1)}g;
        $text =~ s{xref:(?:[\p{L}\p{N}_./-]+\.adoc)?#($id)\[([^\]]+)\]}{[$2](#$1)}g;
        failure("line $line: a cross reference needs link text") if $text =~ /<<[^>]*>>/;
        $text =~ s{(?:link:)?((?:https?://|\#)[^\p{White_Space}\x1C-\x1F\[\]]+)\[([^\]]*)\]}{
            my $label = length($2) ? $2 : $1;
            "[$label]($1)";
        }gex;
        $text =~ s{(?<![\p{L}\p{N}_*])\*(?=$nonspace)([^*]*?$nonspace)\*(?![\p{L}\p{N}_*])}{**$1**}g;
        $text =~ s{(?<!$word)_(?=$nonspace)([^_]*?$nonspace)_(?!$word)}{*$1*}g;
        for my $macro (qw(link: xref: image: footnote: pass: kbd: btn: menu:)) {
            failure("line $line: unsupported inline macro $macro") if index($text, $macro) >= 0;
        }
        $text =~ s/\0([0-9]+)\0/$code_spans[$1]/g;
        push @fields, $text;
    }
} else {
    die "Unknown release-notes conversion phase\n";
}

# Return UTF-8 fields with an unsigned big-endian byte length.
for my $field (@fields) {
    my $bytes = encode_utf8($field);
    print pack("N", length($bytes)), $bytes;
}

sub quoted {
    my ($text) = @_;
    my $delimiter = $text =~ /'/ && $text !~ /"/ ? '"' : "'";
    my $escaped = join "", map {
        my $point = ord;
        $_ eq $delimiter || $_ eq "\\" ? "\\".$_ :
        $_ eq "\t" ? "\\t" :
        $_ eq "\r" ? "\\r" :
        $_ eq "\n" ? "\\n" :
        $_ ne " " && /[\p{C}\p{Z}]/ ?
            ($point < 0x100 ? sprintf("\\x%02x", $point) :
             $point < 0x10000 ? sprintf("\\u%04x", $point) : sprintf("\\U%08x", $point))
            : $_;
    } split //, $text;
    return $delimiter.$escaped.$delimiter;
}

sub failure {
    print STDERR encode_utf8($_[0]."\n");
    exit 1;
}

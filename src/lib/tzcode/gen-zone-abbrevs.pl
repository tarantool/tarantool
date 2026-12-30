#!/usr/bin/perl
=head1 NAME

gen-zone-abbrevs.pl - generate list of timezones

=head1 SYNOPSIS

  gen-zone-abbrevs.pl [zone-abbrevs.txt [main.zi [timezones.h [timezones.lua]]]]

Options:

  first argument is zone-abbrevs.txt or it's equivalent
  second argument is main.zi or it's equivalent
  third is a name of output header file (timezones.h by default)
  fourth is a name of output lua config (timezones.lua by default)

=head1 DESCRIPTION

Reads input description of known IANA timezone abbreviations (including single-
letter military zone names, e.g. Zulu 'Z'), and list of zones from Olson/tzcode
main.zi file, and then generates set of C/C++ macro calls defining timezone
with all attributes.

  ZONE_ABBREV(  25,    0, "Z", TZ_MILITARY)
  ZONE_ABBREV( 112,    0, "UT", TZ_UTC|TZ_RFC)
  ZONE_ABBREV( 128,    0, "ACT", TZ_AMBIGUOUS)
  ZONE_ABBREV( 237,  240, "MSD", 0)
  ZONE_ABBREV( 238,  180, "MSK", 0)

  ZONE_UNIQUE(1000, "Etc/GMT")
  ZONE_UNIQUE(1001, "Etc/UTC")
  ZONE_UNIQUE(1030, "Europe/Minsk")
  ZONE_UNIQUE(1032, "Europe/Moscow")

One may use this generated file directly (via include in C/C++) or generate
different artifact which could be used from other language (i.e. Go, or Python).
We guarantee that constants assigned to particular zone will be maintained in
future. To simplify future updates we leave some holes in list. When the
generated header already exists, the ids assigned there are reused as is, and
newly appeared zones get ids from the spare range, so the ids stay stable
across timezone database updates.

Another artifact - is Lua config file, which defines table for converting of
timezone index to the timezone name. e.g.
    [25] = "Z",
    [1000] = "Etc/GMT",

This config file is loaded by datetime.lua module into public `TZ` table.

=cut

use strict;
use warnings;

my $zone_abbrevs_file = shift || 'zone-abbrevs.txt';
my $tzdata_zi_file    = shift || 'main.zi';
my $output_h_file     = shift || 'timezones.h';
my $output_lua_file   = shift || 'timezones.lua';

# Timezone ids must not exceed MAX_TZINDEX in src/lib/core/datetime.h.
my $max_tzindex = 1024;

my $next_id    = 0;
my $last_first = undef;

sub check_tzindex {
    my ($id) = @_;
    die "invalid timezone id $id, raise MAX_TZINDEX in datetime.h\n"
        if $id <= 0 or $id >= $max_tzindex;
    return $id;
}

# simply increment id for each next string passed
# but jump to the nearest modulo 16 number if there
# was first character changed - to make possible
# manual inserts in future.
sub next_id {
    my ($string) = @_;
    my $first = substr( $string, 0, 1 );
    $next_id++;
    check_tzindex($next_id);
    return $next_id if length($string) == 1;    # sequential military zones
    return $next_id if defined $last_first and $first eq $last_first;
    $last_first = $first;
    $next_id += 7;
    $next_id &= ~0x7;   # jump to the next modulo of 8 for the next alpha letter
    check_tzindex($next_id);
    return $next_id;
}

sub encode {
    my ($string) = @_;
    my $v = 0;
    foreach my $c (split //, $string) {
        $v = ($v << 5) | ((ord($c) | 0x20) ^ 0x60);
    }
    return $v;
}

my %Universal = (
    GMT => 0,
    UTC => 0,
    UT  => 0,
);

my %Military = (
    A =>   1*60, B =>   2*60, C =>   3*60,
    D =>   4*60, E =>   5*60, F =>   6*60,
    G =>   7*60, H =>   8*60, I =>   9*60,
    K =>  10*60, L =>  11*60, M =>  12*60,

    N =>  -1*60, O =>  -2*60, P =>  -3*60,
    Q =>  -4*60, R =>  -5*60, S =>  -6*60,
    T =>  -7*60, U =>  -8*60, V =>  -9*60,
    W => -10*60, X => -11*60, Y => -12*60,

    Z => 0,
);

my %Rfc = (
    UT  => 0,
    UTC => 0,
    GMT => 0,
    EST => -5*60, EDT => -4*60,
    CST => -6*60, CDT => -5*60,
    MST => -7*60, MDT => -6*60,
    PST => -8*60, PDT => -7*60,
);

my %FlagName;
my %FlagValue;

BEGIN {
    my %flags = (
        TZ_UTC       => 0x01,
        TZ_RFC       => 0x02,
        TZ_MILITARY  => 0x04,
        TZ_AMBIGUOUS => 0x08,
        TZ_NYI       => 0x10,
        TZ_OLSON     => 0x20,
        TZ_ALIAS     => 0x40,
        TZ_DST       => 0x80,
        TZ_OLD       => 0x100,
    );
    require constant; constant->import(\%flags);
    %FlagName = reverse %flags;
    %FlagValue = %flags;
}

# ACT    -05:00          # Acre Time (South America)
# ACT    +10:30 / +09:30 # Australian Central Time (Australia)
# ACWST  +08:45          # Australian Central Western Standard Time (Australia)

my $EntryRx = do {
    my $name   = '[A-Z][A-Za-z]{0,5}';
    my $offset = '[+-] (?: [01][0-9] | [2][0-3]) [:] [0-5][0-9]';
    qr< ($name) \s+ ($offset) (?: \s+ / \s+ ($offset))? \s+ #>xo
};

my %ZoneAbbrevs;
my %ZoneAbbrevNames;

# read zone-abbrevs.txt with definition of all currently known
# timezone abbreviations.
sub read_abbrevs_file($) {
    my $filename = shift;
    open( my $fh, '<:raw', $filename )
      or die qq<Could not open '$filename' for reading: '$!'>;

    while (<$fh>) {
        next if /\A \s* \# /x;

        my ( $name, $offset1, $offset2 ) = m< \A $EntryRx >x
          or die qq/Could not parse zone entry at line $_: $./;

        my $encoded = encode($name);
        my $offset  = 0;
        my $flags   = 0;

        if ($offset2) {
            $flags = TZ_AMBIGUOUS;
        }
        else {
            my ( $h, $m ) = split /[:]/, $offset1;
            $offset = $h * 60 + $m;
        }

        if (/(Daylight|Summer)/) {
            $flags |= TZ_DST;
        }

        if ( exists $ZoneAbbrevs{$encoded} ) {
            $flags |= TZ_AMBIGUOUS;
            $offset = 0;
        }

        if ( exists $Universal{$name} ) {
            $flags |= TZ_UTC;
            $offset = 0;
        }

        if ( exists $Military{$name} ) {
            $flags |= TZ_MILITARY;
            $offset = $Military{$name};
        }

        if ( exists $Rfc{$name} ) {
            $flags |= TZ_RFC;
            $offset = $Rfc{$name};
        }

        $ZoneAbbrevs{$encoded} = [ $flags, $offset, $name ];
        $ZoneAbbrevNames{$name}++;
    }
}

my %ZoneNames;
my %ZoneIds;    # number to name
my %ZoneRevIds; # name to number
my %Links;      # link name to direct target zone name
my %Aliases;    # link name to target zone name, excluding abbrevs

my $stable_ids = 0;
my %OldAbbrevs;       # abbreviation name to [id, offset, flags]
my %OldAbbrevById;    # id to abbreviation name
my %OldUnique;        # unique zone name to id
my %OldUniqueById;    # id to unique zone name
my %OldAliases;       # alias name to [id, target zone name]
my %UsedIds;          # id to 1, already assigned ids
my $next_free_id = 0;
my %AbbrevOut;        # id to [offset, name, flags]
my %UniqueOut;        # id to name
my %AliasedUniqueOut; # id to name
my %DeletedUniqueOut; # id to name
my %AliasOut;         # alias name to [id, target zone name]

sub read_zi_file($) {
    my $filename = shift;
    open( my $fh, '<:raw', $filename )
      or die qq<Could not open '$filename' for reading: '$!'>;

    while (<$fh>) {
        next if /^#/;
        next if /^Rule/;
        if (/^Zone\s+([A-Za-z\-\_\/]+)\s+/) {
            my $zone = $1;
            next unless $zone =~ q|/|;
            $ZoneNames{$zone}++;
        } elsif (/^[#]?Link\s+(\S+)\s+(\S+)/) {
            my $zone = $1;
            my $link = $2;
            $Links{$link} = $zone;
            # do not create alias if it's known abbreviation
            next if defined $ZoneAbbrevNames{$link};
            $Aliases{$link} = $zone;
        }
    }
}

my $out_h;
my $out_lua;

sub validate_name {
    my ( $name, $kind, $line_no ) = @_;
    die qq<Invalid $kind name '$name' at line $line_no\n>
        if length($name) >= 64 or $name !~ /^[A-Za-z0-9][A-Za-z0-9_+\/-]*$/;
}

sub validate_abbrev_name {
    my ( $name, $line_no ) = @_;
    die qq<Invalid abbreviation name '$name' at line $line_no\n>
        unless $name =~ /^[A-Z][A-Za-z]{0,5}$/;
}

sub validate_id {
    my ( $id, $line_no ) = @_;
    die qq<Invalid timezone id '$id' at line $line_no\n>
        if $id <= 0 or $id >= $max_tzindex;
}

sub parse_flags {
    my ( $flags, $line_no ) = @_;
    return 0 if $flags eq '0';
    my %seen;
    my $mask = 0;
    for my $flag ( split /\|/, $flags, -1 ) {
        die qq<Invalid flags '$flags' at line $line_no\n>
            unless exists $FlagValue{$flag} and not $seen{$flag}++;
        $mask |= $FlagValue{$flag};
    }
    return $mask;
}

# Read the existing generated file, if any, and reuse the ids assigned there.
# It keeps the ids stable across timezone database updates, which is required
# to not break datetime values already stored on disk, as their timezone index
# is a part of the MessagePack format (see mp_datetime.c).
sub read_existing_file() {
    open( my $fh, '<:raw', $output_h_file ) or return;

    while ( my $line = <$fh> ) {
        chomp $line;
        next if $line =~ /^\s*$/;
        next if $line =~ /^\/\* Automatically generated /;

        my $id;
        if ( my ( $a_id, $offset, $a_name, $flags ) = $line =~
             /^\s*ZONE_ABBREV\(\s*(\d+),\s*(-?\d+),\s*"([^"]+)",\s*
              (.*?)\s*\)\s*$/x
        )
        {
            validate_id($a_id, $.);
            validate_abbrev_name($a_name, $.);
            die qq<Invalid offset '$offset' at line $.\n>
                if $offset < -1440 or $offset > 1440;
            die qq<Invalid abbreviation name '$a_name' at line $.\n>
                if exists $OldAbbrevs{$a_name};
            $id = $a_id;
            die qq<Duplicate timezone id '$id' at line $.\n>
                if exists $OldAbbrevById{$id} or exists $OldUniqueById{$id};
            $OldAbbrevs{$a_name} = [ $id, $offset, parse_flags($flags, $.) ];
            $OldAbbrevById{$id}  = $a_name;
        }
        elsif ( my ( $z_id, $z_name ) = $line =~
                /^\s*ZONE_UNIQUE\(\s*(\d+),\s*"([^"]+)"\s*\)\s*$/ )
        {
            validate_id($z_id, $.);
            validate_name($z_name, 'zone', $.);
            die qq<Duplicate zone name '$z_name' at line $.\n>
                if exists $OldUnique{$z_name} or exists $OldAbbrevs{$z_name};
            $id = $z_id;
            die qq<Duplicate timezone id '$id' at line $.\n>
                if exists $OldAbbrevById{$id} or exists $OldUniqueById{$id};
            $OldUnique{$z_name} = $id;
            $OldUniqueById{$id} = $z_name;
        }
        elsif ( my ( $u_id, $u_name ) = $line =~
                /^\s*ZONE_(?:ALIASED|DELETED)_UNIQUE\(\s*(\d+),\s*
                 "([^"]+)"\s*\)\s*$/x
        )
        {
            validate_id($u_id, $.);
            validate_name($u_name, 'zone', $.);
            die qq<Duplicate zone name '$u_name' at line $.\n>
                if exists $OldUnique{$u_name} or exists $OldAbbrevs{$u_name};
            $id = $u_id;
            die qq<Duplicate timezone id '$id' at line $.\n>
                if exists $OldAbbrevById{$id} or exists $OldUniqueById{$id};
            $OldUnique{$u_name} = $id;
            $OldUniqueById{$id} = $u_name;
        }
        elsif ( my ( $l_id, $l_alias, $l_target ) = $line =~
                /^\s*ZONE_ALIAS\(\s*(\d+),\s*"([^"]+)",\s*"([^"]+)"\s*\)\s*$/ )
        {
            validate_id($l_id, $.);
            validate_name($l_alias, 'alias', $.);
            validate_name($l_target, 'alias target', $.);
            die qq<Duplicate alias name '$l_alias' at line $.\n>
                if exists $OldAliases{$l_alias} or
                   exists $OldUnique{$l_alias} or
                   exists $OldAbbrevs{$l_alias};
            $id = $l_id;
            $OldAliases{$l_alias} = [ $id, $l_target ];
        }
        else {
            die qq<Could not parse line $.: '$line'\n>;
        }
        $UsedIds{$id} = 1;
    }
    close($fh);

    for my $alias ( sort keys %OldAliases ) {
        my ( $id, $target ) = @{ $OldAliases{$alias} };
        die qq<Invalid alias '$alias': unknown target '$target'\n>
            unless exists $OldUnique{$target};
        die qq<Invalid alias '$alias': id $id does not match target >
            . qq<'$target' id $OldUnique{$target}\n>
            unless $OldUnique{$target} == $id;
    }

    return unless %UsedIds;
    $stable_ids   = 1;
    $next_free_id = ( sort { $b <=> $a } keys %UsedIds )[0] + 1;
}

sub assign_new_id() {
    while ( exists $UsedIds{$next_free_id} ) {
        $next_free_id++;
    }
    check_tzindex($next_free_id);
    $UsedIds{$next_free_id} = 1;
    return $next_free_id;
}

# Return an id for the abbreviation name, reusing the previously assigned one
# when the generated file already exists.
sub assign_abbrev_id {
    my ( $name ) = @_;
    return $OldAbbrevs{$name}[0]
        if $stable_ids and exists $OldAbbrevs{$name};
    return assign_new_id() if $stable_ids;
    return next_id($name);
}

sub resolve_link_target {
    my ( $name ) = @_;
    my %seen;
    while ( exists $Links{$name} ) {
        die qq<Link loop at '$name'\n> if $seen{$name}++;
        $name = $Links{$name};
    }
    return $name;
}

sub open_out_files() {
    open($out_h, ">$output_h_file") or
        die qq<Could not open '$output_h_file' for writing: '$!'>;
    open($out_lua, ">$output_lua_file") or
        die qq<Could not open '$output_lua_file' for writing: '$!'>;
}

# first we generate abbreviations list
sub gen_abbrevs() {
    my %abbrev;  # name -> [offset, flags]

    foreach my $encoded ( sort { $a <=> $b } keys %ZoneAbbrevs ) {
        my ( $flags, $offset, $name ) = @{ $ZoneAbbrevs{$encoded} };
        $abbrev{$name} = [ $offset, $flags ];
    }
    # keep abbreviations of the existing file
    foreach my $name ( sort keys %OldAbbrevs ) {
        next if exists $abbrev{$name};
        $abbrev{$name} = [ $OldAbbrevs{$name}[1], $OldAbbrevs{$name}[2] ];
    }
    foreach my $name ( sort keys %abbrev ) {
        my ( $offset, $flags ) = @{ $abbrev{$name} };
        my $id = assign_abbrev_id($name);
        $ZoneIds{$id} = $name;

        if ( $flags != 0 ) {
            my @names;

            while ( ( my $flag = $flags & -$flags ) != 0 ) {
                push @names, $FlagName{$flag} || die sprintf '%4d', $flag;
                $flags &= ~$flag;
            }

            $flags = join '|', @names;
        }

        $AbbrevOut{$id} = [ $offset, $name, $flags ];
    }
}

# second we enumerate all known from main.zi primary zone names
sub gen_primary_zones() {
    foreach my $zonename ( sort keys %ZoneNames ) {
        my $id;
        if ( $stable_ids and exists $OldUnique{$zonename} ) {
            $id = $OldUnique{$zonename};
        }
        elsif ($stable_ids) {
            $id = assign_new_id();
        }
        else {
            $id = next_id($zonename);
        }
        $UniqueOut{$id}        = $zonename;
        $ZoneRevIds{$zonename} = $id;
        $ZoneIds{$id}          = $zonename;
    }
}

# Former unique zones keep their ids even if they become links or disappear.
sub gen_old_unique_zones() {
    return unless $stable_ids;

    foreach my $zonename ( sort keys %OldUnique ) {
        next if exists $ZoneRevIds{$zonename};
        my $id = $OldUnique{$zonename};
        if ( exists $Links{$zonename} ) {
            $AliasedUniqueOut{$id} = $zonename;
        }
        else {
            $DeletedUniqueOut{$id} = $zonename;
        }
        $ZoneIds{$id} = $zonename;
    }
}

# third we enumerate current aliases and point them to the current target zone
sub gen_aliases() {
    foreach my $alias ( sort keys %Aliases ) {
        next if defined $ZoneAbbrevNames{$alias};
        next if exists $ZoneRevIds{$alias};
        next if exists $OldUnique{$alias};

        my $target = resolve_link_target($alias);
        my $id = $ZoneRevIds{$target} or
            die qq<Could not find id for alias target '$target' of '$alias'\n>;
        $AliasOut{$alias} = [ $id, $target ];
    }
}

sub gen_c_header() {
    printf $out_h "/* Automatically generated by gen-zone-abbrevs.pl */\n";

    gen_abbrevs();
    gen_primary_zones();
    gen_old_unique_zones();
    gen_aliases();

    foreach my $id ( sort { $a <=> $b } keys %AbbrevOut ) {
        my ( $offset, $name, $flags ) = @{ $AbbrevOut{$id} };
        printf $out_h "ZONE_ABBREV(%4d, %4d, \"%s\", %s)\n",
          $id, $offset, $name, $flags;
    }
    foreach my $id ( sort { $a <=> $b } keys %UniqueOut ) {
        printf $out_h "ZONE_UNIQUE(%4d, \"%s\")\n", $id, $UniqueOut{$id};
    }
    foreach my $id ( sort { $a <=> $b } keys %AliasedUniqueOut ) {
        printf $out_h "ZONE_ALIASED_UNIQUE(%4d, \"%s\")\n",
          $id, $AliasedUniqueOut{$id};
    }
    foreach my $id ( sort { $a <=> $b } keys %DeletedUniqueOut ) {
        printf $out_h "ZONE_DELETED_UNIQUE(%4d, \"%s\")\n",
          $id, $DeletedUniqueOut{$id};
    }
    foreach my $alias ( sort keys %AliasOut ) {
        my ( $id, $target ) = @{ $AliasOut{$alias} };
        printf $out_h "ZONE_ALIAS(%4d, \"%s\", \"%s\")\n", $id, $alias, $target;
    }
}

sub gen_lua_config() {
    print $out_lua "-- Automatically generated by gen-zone-abbrevs.pl\n";
    print $out_lua "return {\n";
    foreach my $nextid (sort { $a <=> $b } keys %ZoneIds) {
        printf $out_lua "    [%4d] = \"%s\",\n", $nextid, $ZoneIds{$nextid};
        printf $out_lua "    [\"%s\"] = %d,\n", $ZoneIds{$nextid}, $nextid;
    }
    print $out_lua "}\n";
}

read_abbrevs_file($zone_abbrevs_file);
read_zi_file($tzdata_zi_file);
read_existing_file();
open_out_files();
gen_c_header();
gen_lua_config()

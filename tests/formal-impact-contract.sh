#!/usr/bin/env bash
#
# Formal-impact coverage map and primitive registry checks. See tests/formal-impact-contract.md.
#
# The selected scenario reads tracked Markdown, Lean, C and behavior-contract files.
# Every temporary copy, isolated control tree and log lives under `mktemp -d`; no tracked
# file is written outside this fixture and its Markdown page.  Exit 0: every relation of
# the selected scenario holds; exit 1: the selected scenario's own Then relation failed;
# exit 2: a setup failure before the Then (missing/malformed input or a failed detector
# control); exit 3: the base absence observation on an isolated base archive whose
# candidate paths and surface ids are absent.
#
# Usage, from the repository root:
#   nix develop -c bash tests/formal-impact-contract.sh FI1
#   nix develop -c bash tests/formal-impact-contract.sh FI2
#   nix develop -c bash tests/formal-impact-contract.sh dispose --changed <repo-relative path> [--changed ...] [--changed-list <file>] [--disposition <file>]
#   nix develop -c bash tests/formal-impact-contract.sh base
#   nix develop -c bash tests/formal-impact-contract.sh base --base-root /absolute/base/archive

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" ||
  {
    printf 'formal-impact-contract: SETUP ERROR: cannot locate the repository root\n' >&2
    exit 2
  }
cd "$repo_root" || {
  printf 'formal-impact-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly base_commit="f381966217d3c62fa86855e107cc12007a1401f6"
readonly map_rel="tests/formal-impact-contract.md"
readonly model_rel="leanin-core/LeanInCore/Model/RuntimeContract.lean"
readonly proof_model_rel="leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean"
readonly base_model_rel="LeanIn/Model/RuntimeContract.lean"
readonly event_loop_model_rel="LeanIn/Model/EventLoopSeam.lean"

scenario="${1:-}"
if [ "$#" -gt 0 ]; then shift; fi

setup_error() {
  printf 'formal-impact-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'formal-impact-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

validate_repo_path() {
  local p="$1"
  [ -n "$p" ] || return 1
  case "$p" in
  /*) return 1 ;;
  esac
  case "/$p/" in
  */../* | */./*) return 1 ;;
  esac
  case "$p" in
  .. | .) return 1 ;;
  esac
  printf '%s' "$p" | grep -Eq '^[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$' || return 1
  return 0
}

base_root=""
disposition_file=""
changed_list_file=""
declare -a changed_paths=()

case "$scenario" in
FI1 | FI2)
  [ "$#" -eq 0 ] || setup_error "unexpected argument: $1"
  ;;
base)
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --base-root)
      shift
      [ "$#" -gt 0 ] || setup_error "--base-root requires an archive path"
      base_root="$1"
      ;;
    *)
      setup_error "unexpected argument: $1"
      ;;
    esac
    shift
  done
  ;;
dispose)
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --changed)
      shift
      [ "$#" -gt 0 ] || setup_error "--changed requires a repository-relative path"
      validate_repo_path "$1" || setup_error "malformed changed path: $1"
      changed_paths+=("$1")
      ;;
    --changed-list)
      shift
      [ "$#" -gt 0 ] || setup_error "--changed-list requires a file path"
      changed_list_file="$1"
      ;;
    --disposition)
      shift
      [ "$#" -gt 0 ] || setup_error "--disposition requires a file path"
      disposition_file="$1"
      ;;
    *)
      setup_error "unexpected argument: $1"
      ;;
    esac
    shift
  done
  if [ -n "$changed_list_file" ]; then
    [ -f "$changed_list_file" ] || setup_error "changed list file is missing: $changed_list_file"
    [ -r "$changed_list_file" ] || setup_error "changed list file is unreadable: $changed_list_file"
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      [ -n "$line" ] || continue
      validate_repo_path "$line" || setup_error "malformed changed path in $changed_list_file: $line"
      changed_paths+=("$line")
    done <"$changed_list_file"
  fi
  [ "${#changed_paths[@]}" -gt 0 ] || setup_error "dispose requires at least one --changed path or a --changed-list entry"
  if [ -n "$disposition_file" ]; then
    [ -f "$disposition_file" ] || setup_error "disposition file is missing: $disposition_file"
    [ -r "$disposition_file" ] || setup_error "disposition file is unreadable: $disposition_file"
  fi
  ;;
*)
  setup_error "usage: nix develop -c bash tests/formal-impact-contract.sh FI1|FI2|dispose --changed <path>|base [--base-root <absolute path>]"
  ;;
esac

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
case "$tmp" in
"$repo_root" | "$repo_root"/*) setup_error "temporary directory lies inside the repository: $tmp" ;;
esac
trap 'rm -rf "$tmp"' EXIT

fact() {
  local file="$1" key="$2"
  grep -m1 "^${key}=" "$file" 2>/dev/null | cut -d= -f2- || true
}

# =====================================================================================================
# Shared detector — FI1 and dispose use the same map/model/contract/C/Lean parsing and closure checks
# =====================================================================================================

run_detector() {
  # run_detector <mode:fi1|dispose> <root> <workdir> <log> [disposition-file] [changed-list-file]
  local mode="$1" root="$2" work="$3" log="$4" disp_arg="${5:-}" changed_list_arg="${6:-}"
  mkdir -p "$work" || return 2
  : >"$log"
  perl - "$root" "$work" "$log" "$mode" "$disp_arg" "$changed_list_arg" <<'PERL'
use strict;
use warnings;
use File::Find;
use File::Spec;

my ($root, $work, $log, $mode, $disp_arg, $changed_list_arg) = @ARGV;
$root =~ s{/$}{};
$mode ||= 'fi1';
$disp_arg ||= '';
$changed_list_arg ||= '';
my $map_rel = "tests/formal-impact-contract.md";
my $model_rel = "leanin-core/LeanInCore/Model/RuntimeContract.lean";
my $proof_model_rel = "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean";
my $base_model_rel = "LeanIn/Model/RuntimeContract.lean";
my $event_loop_model_rel = "LeanIn/Model/EventLoopSeam.lean";
my @failures;
my @facts;

sub setup_fail {
  my ($msg) = @_;
  open my $lg, ">", $log or die "cannot write log: $!";
  print $lg "SETUP: $msg\n";
  close $lg;
  exit 2;
}

sub fail {
  my ($msg) = @_;
  push @failures, $msg;
}

sub note_fact {
  my ($k, $v) = @_;
  push @facts, "$k=$v";
}

sub read_file_or_setup {
  my ($path, $label) = @_;
  setup_fail("required file is absent: $label ($path)") unless -f $path;
  open my $fh, "<", $path or setup_fail("cannot read $label: $path: $!");
  local $/;
  my $s = <$fh>;
  close $fh;
  return $s;
}

sub backtick_tokens {
  my ($cell) = @_;
  return ($cell =~ /`([^`]+)`/g);
}

sub split_cells {
  my ($line) = @_;
  $line =~ s/\r$//;
  $line =~ s/^\|//;
  $line =~ s/\|$//;
  my @cells = split /\|/, $line, -1;
  s/^\s+|\s+$//g for @cells;
  return @cells;
}

sub section_lines {
  my ($text, $heading) = @_;
  my @lines = split /\n/, $text;
  my @idx = grep { $lines[$_] eq $heading } 0 .. $#lines;
  setup_fail("heading '$heading' count=" . scalar(@idx) . ", expected 1") unless @idx == 1;
  my $start = $idx[0] + 1;
  my @out;
  for my $i ($start .. $#lines) {
    last if $lines[$i] =~ /^## /;
    push @out, $lines[$i];
  }
  return \@out;
}

sub parse_table {
  my ($lines, $label, $expected_header) = @_;
  my $i = 0;
  $i++ while $i < @$lines && $lines->[$i] !~ /^\|/;
  setup_fail("$label table header is absent") if $i >= @$lines;
  my @hdr = split_cells($lines->[$i]);
  my $want = join('|', @$expected_header);
  my $got = join('|', @hdr);
  setup_fail("$label table header is [$got], expected [$want]") unless $got eq $want;
  $i++;
  setup_fail("$label table separator is absent") if $i >= @$lines || $lines->[$i] !~ /^\|\s*---/;
  $i++;
  my @rows;
  while ($i < @$lines && $lines->[$i] =~ /^\|/) {
    push @rows, $lines->[$i];
    $i++;
  }
  return \@rows;
}

sub parse_disposition_table {
  my ($text, $label) = @_;
  my $lines = section_lines($text, '## Disposition table');
  my $rows = parse_table($lines, "disposition table ($label)",
    ['Changed path', 'Surface', 'Disposition', 'Evidence']);
  for my $row (@$rows) {
    my @cells = split_cells($row);
    setup_fail("malformed disposition table row in $label: [$row]") unless @cells == 4;
  }
  return $rows;
}

my %slug_cache;
sub heading_slugs {
  my ($path) = @_;
  return %{$slug_cache{$path}} if exists $slug_cache{$path};
  my %h;
  open my $fh, "<", $path or return %h;
  while (<$fh>) {
    next unless /^\s{0,3}#{1,6}\s+/;
    s/^\s{0,3}#+\s+//;
    s/\r$//;
    s/\s+$//;
    $_ = lc $_;
    s/[^a-z0-9 _-]//g;
    s/ /-/g;
    $h{$_} = 1;
  }
  close $fh;
  $slug_cache{$path} = \%h;
  return %h;
}

# --- C export extraction: guard-aware preprocessor over the eight seam files ---------------------

my @c_files = qw(c/netuv.c leanin-core/c/sync_core.c c/lane_handoff_common.c c/lane_handoff_spsc.c c/lane_handoff_mpsc.c c/pinned_cell.c c/stream_job.c leanin-core/c/file_core.c);
my %test_bench_macros = map { $_ => 1 } qw(NATIVE_SYNC_TEST PINNED_CELL_TEST PINNED_CELL_BENCH_ONLY);
# Only the known target platform guard is modeled, with its explicit defined/value pair.
# Other predefined platform/compiler macros stay unmodeled: they evaluate as undefined/0
# for unrelated non-export guards, but a LEAN_EXPORT wrapped by one is a setup failure.
my %platform_macros = ('__linux__' => 1);
my %num_defines;
my %obj_defines;
my %func_defines;

sub defined_value {
  my ($name) = @_;
  return 0 if $test_bench_macros{$name};
  return 1 if exists $platform_macros{$name};
  return 1 if exists $num_defines{$name} || exists $obj_defines{$name} || exists $func_defines{$name};
  return 0;
}

sub ident_value {
  my ($name) = @_;
  return 0 if $test_bench_macros{$name};
  return $platform_macros{$name} if exists $platform_macros{$name};
  return $num_defines{$name} if exists $num_defines{$name};
  return 0;
}

sub guard_ident_allowed {
  my ($name) = @_;
  return 1 if $test_bench_macros{$name};
  return 1 if exists $platform_macros{$name};
  return 1 if exists $num_defines{$name};
  return 0;
}

sub tokenize_expr {
  my ($expr, $rel, $lineno) = @_;
  my @tokens;
  my @ids;
  my $i = 0;
  my $n = length($expr);
  while ($i < $n) {
    my $rest = substr($expr, $i);
    if ($rest =~ /^\s+/) { $i += $+[0] - $-[0]; next; }
    if ($rest =~ /^defined\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)/) {
      my ($name, $len) = ($1, $+[0]);
      push @tokens, { kind => 'defined', name => $name };
      push @ids, $name;
      $i += $len;
      next;
    }
    if ($rest =~ /^defined\s+([A-Za-z_][A-Za-z0-9_]*)/) {
      my ($name, $len) = ($1, $+[0]);
      push @tokens, { kind => 'defined', name => $name };
      push @ids, $name;
      $i += $len;
      next;
    }
    if ($rest =~ /^(0[xX][0-9A-Fa-f]+|\d+)[uUlL]*/) {
      my ($lit, $len) = ($1, $+[0]);
      my $val;
      {
        no warnings 'portable';
        $val = ($lit =~ /^0[xX]/) ? hex($lit) : 0 + $lit;
      }
      push @tokens, { kind => 'num', val => $val };
      $i += $len;
      next;
    }
    if ($rest =~ /^([A-Za-z_][A-Za-z0-9_]*)/) {
      my ($name, $len) = ($1, $+[0]);
      push @tokens, { kind => 'id', name => $name };
      push @ids, $name;
      $i += $len;
      next;
    }
    if ($rest =~ /^(&&|\|\||==|!=|<=|>=|<<|>>|[!~+\-*\/%&|^<>()])/) {
      my ($op, $len) = ($1, $+[0]);
      push @tokens, { kind => 'op', op => $op };
      $i += $len;
      next;
    }
    setup_fail("unsupported preprocessor expression token in $rel:$lineno near: $rest");
  }
  return (\@tokens, \@ids);
}

sub eval_tokens {
  my ($tokens, $rel, $lineno, $expr) = @_;
  my $pos = 0;
  my $peek = sub { return $pos < @$tokens ? $tokens->[$pos] : undef; };
  my $match_op = sub {
    my (@ops) = @_;
    my $t = $peek->();
    return 0 unless defined $t && $t->{kind} eq 'op';
    for my $op (@ops) {
      if ($t->{op} eq $op) { $pos++; return 1; }
    }
    return 0;
  };
  my ($p_or, $p_and, $p_bitor, $p_bitxor, $p_bitand, $p_eq, $p_rel, $p_shift, $p_add, $p_mul, $p_unary, $p_primary);
  $p_primary = sub {
    my $t = $peek->();
    setup_fail("malformed preprocessor expression in $rel:$lineno: $expr") unless defined $t;
    if ($t->{kind} eq 'num') { $pos++; return $t->{val}; }
    if ($t->{kind} eq 'defined') { $pos++; return defined_value($t->{name}) ? 1 : 0; }
    if ($t->{kind} eq 'id') { $pos++; return ident_value($t->{name}); }
    if ($t->{kind} eq 'op' && $t->{op} eq '(') {
      $pos++;
      my $v = $p_or->();
      my $t2 = $peek->();
      setup_fail("malformed preprocessor expression in $rel:$lineno: $expr")
        unless defined $t2 && $t2->{kind} eq 'op' && $t2->{op} eq ')';
      $pos++;
      return $v;
    }
    setup_fail("malformed preprocessor expression in $rel:$lineno: $expr");
  };
  $p_unary = sub {
    my $t = $peek->();
    if (defined $t && $t->{kind} eq 'op') {
      if ($t->{op} eq '!') { $pos++; return $p_unary->() ? 0 : 1; }
      if ($t->{op} eq '~') { $pos++; return ~$p_unary->(); }
      if ($t->{op} eq '-') { $pos++; return -$p_unary->(); }
      if ($t->{op} eq '+') { $pos++; return $p_unary->(); }
    }
    return $p_primary->();
  };
  $p_mul = sub {
    my $v = $p_unary->();
    while (1) {
      if ($match_op->('*')) { $v *= $p_unary->(); }
      elsif ($match_op->('/')) { my $r = $p_unary->(); setup_fail("division by zero in preprocessor expression in $rel:$lineno") unless $r; $v = int($v / $r); }
      elsif ($match_op->('%')) { my $r = $p_unary->(); setup_fail("division by zero in preprocessor expression in $rel:$lineno") unless $r; $v = $v % $r; }
      else { last; }
    }
    return $v;
  };
  $p_add = sub {
    my $v = $p_mul->();
    while (1) {
      if ($match_op->('+')) { $v += $p_mul->(); }
      elsif ($match_op->('-')) { $v -= $p_mul->(); }
      else { last; }
    }
    return $v;
  };
  $p_shift = sub {
    my $v = $p_add->();
    while (1) {
      if ($match_op->('<<')) { $v = $v << $p_add->(); }
      elsif ($match_op->('>>')) { $v = $v >> $p_add->(); }
      else { last; }
    }
    return $v;
  };
  $p_rel = sub {
    my $v = $p_shift->();
    while (1) {
      if ($match_op->('<=')) { $v = ($v <= $p_shift->()) ? 1 : 0; }
      elsif ($match_op->('>=')) { $v = ($v >= $p_shift->()) ? 1 : 0; }
      elsif ($match_op->('<')) { $v = ($v < $p_shift->()) ? 1 : 0; }
      elsif ($match_op->('>')) { $v = ($v > $p_shift->()) ? 1 : 0; }
      else { last; }
    }
    return $v;
  };
  $p_eq = sub {
    my $v = $p_rel->();
    while (1) {
      if ($match_op->('==')) { $v = ($v == $p_rel->()) ? 1 : 0; }
      elsif ($match_op->('!=')) { $v = ($v != $p_rel->()) ? 1 : 0; }
      else { last; }
    }
    return $v;
  };
  $p_bitand = sub {
    my $v = $p_eq->();
    while ($match_op->('&')) { $v = $v & $p_eq->(); }
    return $v;
  };
  $p_bitxor = sub {
    my $v = $p_bitand->();
    while ($match_op->('^')) { $v = $v ^ $p_bitand->(); }
    return $v;
  };
  $p_bitor = sub {
    my $v = $p_bitxor->();
    while ($match_op->('|')) { $v = $v | $p_bitxor->(); }
    return $v;
  };
  $p_and = sub {
    my $v = $p_bitor->();
    while ($match_op->('&&')) { my $r = $p_bitor->(); $v = ($v && $r) ? 1 : 0; }
    return $v;
  };
  $p_or = sub {
    my $v = $p_and->();
    while ($match_op->('||')) { my $r = $p_and->(); $v = ($v || $r) ? 1 : 0; }
    return $v;
  };
  my $val = $p_or->();
  setup_fail("malformed preprocessor expression in $rel:$lineno: $expr") unless $pos == @$tokens;
  return $val;
}

sub eval_if_condition {
  my ($expr, $rel, $lineno) = @_;
  my ($tokens, $ids) = tokenize_expr($expr, $rel, $lineno);
  setup_fail("empty preprocessor condition in $rel:$lineno") unless @$tokens;
  my $val = eval_tokens($tokens, $rel, $lineno, $expr);
  return ($val ? 1 : 0, $ids);
}

sub try_numeric_define {
  my ($value, $rel, $lineno) = @_;
  return undef unless defined $value;
  $value =~ s/^\s+|\s+$//g;
  return undef if $value eq '';
  my ($tokens, $ids);
  {
    local $@;
    # Quiet probe: malformed or type-castful macro values are simply not numeric constants.
    my $ok = eval {
      ($tokens, $ids) = tokenize_expr($value, $rel, $lineno);
      1;
    };
    return undef unless $ok;
  }
  for my $id (@$ids) {
    return undef if $test_bench_macros{$id};
    return undef unless exists $platform_macros{$id} || exists $num_defines{$id};
  }
  local $@;
  my $num = eval { eval_tokens($tokens, $rel, $lineno, $value) };
  return undef if $@;
  return $num;
}

sub logical_lines {
  my ($path, $rel) = @_;
  my $raw = read_file_or_setup($path, $rel);
  my @phys = split /\n/, $raw, -1;
  my @logical;
  my $buf = "";
  my $start = 0;
  for (my $i = 0; $i < @phys; $i++) {
    my $line = $phys[$i];
    $line =~ s/\r$//;
    $start = $i + 1 if $buf eq "";
    if ($line =~ s/\\$//) {
      $buf .= $line;
      next;
    }
    $buf .= $line;
    push @logical, { text => $buf, line => $start };
    $buf = "";
  }
  push @logical, { text => $buf, line => $start } if $buf ne '';
  my $in_block = 0;
  for my $entry (@logical) {
    my $s = $entry->{text};
    my $out = "";
    my $i = 0;
    my $n = length $s;
    while ($i < $n) {
      my $c = substr($s, $i, 1);
      my $c2 = substr($s, $i, 2);
      if ($in_block) {
        if ($c2 eq "*/") { $in_block = 0; $i += 2; $out .= " "; next; }
        $i++;
        next;
      }
      if ($c2 eq "/*") { $in_block = 1; $i += 2; $out .= " "; next; }
      if ($c2 eq "//") { last; }
      if ($c eq '"' || $c eq "'") {
        my $q = $c;
        $out .= $q;
        $i++;
        while ($i < $n) {
          my $ch = substr($s, $i, 1);
          $out .= $ch;
          $i++;
          if ($ch eq "\\") {
            if ($i < $n) { $out .= substr($s, $i, 1); $i++; }
            next;
          }
          last if $ch eq $q;
        }
        next;
      }
      $out .= $c;
      $i++;
    }
    $entry->{text} = $out;
  }
  return \@logical;
}

sub resolve_export_macro {
  my ($rel, $lineno, $macro, $arg) = @_;
  my $resolve;
  $resolve = sub {
    my ($name, $argstr, $depth) = @_;
    setup_fail("function-like macro recursion in LEAN_EXPORT in $rel:$lineno: $name") if $depth > 16;
    my $def = $func_defines{$name};
    setup_fail("unresolved function-like macro in LEAN_EXPORT in $rel:$lineno: $name") unless $def;
    setup_fail("macro $name in LEAN_EXPORT does not take one argument in $rel:$lineno")
      unless @{$def->{params}} == 1;
    my $param = $def->{params}[0];
    my $b = $def->{body};
    $b =~ s/\b\Q$param\E\b/$argstr/g;
    $b =~ s/\s*##\s*//g;
    $b =~ s/^\s+|\s+$//g;
    if ($b =~ /^([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*([A-Za-z0-9_]+)\s*\)$/) {
      return $resolve->($1, $2, $depth + 1);
    }
    if ($b =~ /^([A-Za-z_][A-Za-z0-9_]*)$/) {
      return $1;
    }
    setup_fail("cannot resolve function-like macro in LEAN_EXPORT in $rel:$lineno: $macro -> $b");
  };
  my $name = $resolve->($macro, $arg, 0);
  setup_fail("resolved LEAN_EXPORT name '$name' does not match np_[A-Za-z0-9_]+ in $rel:$lineno")
    unless $name =~ /^np_[A-Za-z0-9_]+$/;
  return $name;
}

sub extract_c_exports {
  my %names;
  for my $rel (@c_files) {
    my $path = "$root/$rel";
    setup_fail("required C seam file is absent: $rel") unless -f $path;
    %num_defines = ();
    %obj_defines = ();
    %func_defines = ();
    my $logical = logical_lines($path, $rel);
    my @stack;
    my $active = 1;
    for my $entry (@$logical) {
      my $text = $entry->{text};
      my $lineno = $entry->{line};
      my $trim = $text;
      $trim =~ s/^\s+//;
      $trim =~ s/\s+$//;
      if ($trim =~ /^#\s*([A-Za-z]+)\b(.*)$/) {
        my ($dir, $rest) = ($1, $2);
        if ($dir eq 'if' || $dir eq 'ifdef' || $dir eq 'ifndef') {
          my (@ids, $cond);
          if ($dir eq 'if') {
            my ($tokens, $idref) = tokenize_expr($rest, $rel, $lineno);
            setup_fail("empty preprocessor condition in $rel:$lineno") unless @$tokens;
            @ids = @$idref;
            $cond = eval_tokens($tokens, $rel, $lineno, $rest) ? 1 : 0;
          } else {
            my $t = $rest;
            $t =~ s/^\s+|\s+$//g;
            my ($name) = $t =~ /^([A-Za-z_][A-Za-z0-9_]*)$/;
            setup_fail("malformed #$dir in $rel:$lineno") unless defined $name;
            @ids = ($name);
            my $d = defined_value($name) ? 1 : 0;
            $cond = $dir eq 'ifdef' ? $d : ($d ? 0 : 1);
          }
          my %u = map { $_ => 1 } grep { !guard_ident_allowed($_) } @ids;
          push @stack, {
            parent => $active, taken => $cond, active => ($active && $cond),
            unknown => [sort keys %u],
          };
          $active = $active && $cond;
          next;
        }
        if ($dir eq 'elif') {
          setup_fail("unmatched #elif in $rel:$lineno") unless @stack;
          my $top = $stack[-1];
          my ($tokens, $idref) = tokenize_expr($rest, $rel, $lineno);
          setup_fail("empty preprocessor condition in $rel:$lineno") unless @$tokens;
          my $cond = eval_tokens($tokens, $rel, $lineno, $rest) ? 1 : 0;
          my %u = map { $_ => 1 } grep { !guard_ident_allowed($_) } @$idref;
          push @{$top->{unknown}}, sort keys %u;
          my $branch = ($top->{parent} && !$top->{taken} && $cond) ? 1 : 0;
          $top->{taken} = 1 if $cond;
          $top->{active} = $branch;
          $active = $branch;
          next;
        }
        if ($dir eq 'else') {
          setup_fail("unmatched #else in $rel:$lineno") unless @stack;
          my $top = $stack[-1];
          $top->{active} = ($top->{parent} && !$top->{taken}) ? 1 : 0;
          $top->{taken} = 1;
          $active = $top->{active};
          next;
        }
        if ($dir eq 'endif') {
          setup_fail("unmatched #endif in $rel:$lineno") unless @stack;
          my $top = pop @stack;
          $active = $top->{parent};
          next;
        }
        if ($dir eq 'define') {
          next unless $active;
          if ($rest =~ /^\s*([A-Za-z_][A-Za-z0-9_]*)\(([^)]*)\)\s*(.*)$/) {
            my ($name, $params_s, $body) = ($1, $2, $3);
            my @params = grep { $_ ne '' } map { s/^\s+|\s+$//gr } split /,/, $params_s;
            $func_defines{$name} = { params => \@params, body => $body };
          } elsif ($rest =~ /^\s*([A-Za-z_][A-Za-z0-9_]*)(?:\s+(.*))?$/) {
            my ($name, $val) = ($1, defined $2 ? $2 : "");
            $obj_defines{$name} = $val;
            my $num = try_numeric_define($val, $rel, $lineno);
            $num_defines{$name} = $num if defined $num;
          }
          next;
        }
        if ($dir eq 'undef') {
          if ($active && $rest =~ /^\s*([A-Za-z_][A-Za-z0-9_]*)/) {
            delete $num_defines{$1};
            delete $obj_defines{$1};
            delete $func_defines{$1};
          }
          next;
        }
        next;
      }
      next unless $text =~ /\bLEAN_EXPORT\b/;
      my %unknown;
      for my $frame (@stack) {
        $unknown{$_} = 1 for @{$frame->{unknown}};
      }
      if (keys %unknown) {
        setup_fail("unknown preprocessor guard around LEAN_EXPORT in $rel:$lineno: " . join(",", sort keys %unknown));
      }
      next unless $active;
      my $decl = $text;
      my $name;
      if ($decl =~ /\bLEAN_EXPORT\b.*?\b([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)\s*\(/) {
        $name = resolve_export_macro($rel, $lineno, $1, $2);
      } elsif ($decl =~ /\bLEAN_EXPORT\b[^;(]*?\b([A-Za-z_][A-Za-z0-9_]*)\s*\(/) {
        $name = $1;
        setup_fail("malformed LEAN_EXPORT name '$name' in $rel:$lineno") unless $name =~ /^np_[A-Za-z0-9_]+$/;
      } else {
        setup_fail("malformed LEAN_EXPORT declaration in $rel:$lineno");
      }
      $names{$name}{$rel} = 1;
    }
  }
  return \%names;
}

# --- Lean extern extraction with comment stripping and closure scan ------------------------------

sub strip_lean {
  my ($s) = @_;
  my $out = "";
  my $i = 0;
  my $n = length($s);
  my $depth = 0;
  while ($i < $n) {
    my $c = substr($s, $i, 1);
    my $c2 = substr($s, $i, 2);
    if ($depth > 0) {
      if ($c2 eq "/-") { $depth++; $i += 2; next; }
      if ($c2 eq "-/") { $depth--; $i += 2; next; }
      $i++;
      next;
    }
    if ($c2 eq "--") {
      while ($i < $n && substr($s, $i, 1) ne "\n") { $i++; }
      next;
    }
    if ($c2 eq "/-") { $depth++; $out .= " "; $i += 2; next; }
    if ($c eq '"') {
      $out .= '"';
      $i++;
      while ($i < $n) {
        my $ch = substr($s, $i, 1);
        $out .= $ch;
        $i++;
        if ($ch eq "\\") {
          if ($i < $n) { $out .= substr($s, $i, 1); $i++; }
          next;
        }
        last if $ch eq '"';
      }
      next;
    }
    $out .= $c;
    $i++;
  }
  return $out;
}

my @fixed_lean_files = qw(
  LeanIn/Runtime/Io.lean
  LeanIn/Runtime/PinnedCell.lean
  LeanIn/Runtime/OwnerLaneCell.lean
  LeanIn/Sched/LaneProvenance.lean
  LeanIn/Runtime/AtomicUInt64.lean
  LeanIn/Runtime/VM.lean
  LeanIn/Runtime/LaneHandoff/Core.lean
  LeanIn/Runtime/LaneHandoff/Spsc.lean
  LeanIn/Runtime/LaneHandoff/Mpsc.lean
  LeanIn/Runtime/LaneHandoff/MpscControl.lean
  LeanIn/Runtime/StreamJob.lean
  LeanIn/Task/Sync.lean
  LeanIn/Task/Basic.lean
  leanin-core/LeanInCore/Native/SyncCore.lean
  leanin-core/LeanInCore/Native/FileCore.lean
);
my %fixed_lean_set = map { $_ => 1 } @fixed_lean_files;

sub extract_lean_externs {
  setup_fail("required directory is absent: LeanIn") unless -d "$root/LeanIn";
  setup_fail("required directory is absent: leanin-core/LeanInCore") unless -d "$root/leanin-core/LeanInCore";
  for my $rel (@fixed_lean_files) {
    setup_fail("required Lean seam file is absent: $rel") unless -f "$root/$rel";
  }
  my @all_lean;
  for my $base ("$root/LeanIn", "$root/leanin-core/LeanInCore") {
    find({
      no_chdir => 1,
      wanted => sub {
        return unless /\.lean$/;
        my $rel = File::Spec->abs2rel($_, $root);
        return if $rel =~ m{(?:^|/)(?:Test|Exe)/};
        push @all_lean, $rel;
      },
    }, $base);
  }
  my %names;
  my %extern_files;
  for my $rel (sort @all_lean) {
    my $content = read_file_or_setup("$root/$rel", $rel);
    my $stripped = strip_lean($content);
    my $had = 0;
    while ($stripped =~ /\@\[extern\s+"([^"]+)"\]/g) {
      $names{$1}{$rel} = 1;
      $had = 1;
    }
    $extern_files{$rel} = 1 if $had;
  }
  for my $f (sort keys %extern_files) {
    fail("Lean extern appears outside the production seam files: $f") unless $fixed_lean_set{$f};
  }
  return (\%names, \%extern_files);
}

my $c_names = extract_c_exports();
my ($l_names, $l_files) = extract_lean_externs();

# --- model obligations, register and declarations ------------------------------------------------

my $model_path = "$root/$model_rel";
my $model = read_file_or_setup($model_path, $model_rel);

my @obligations;
if ($model =~ /^inductive\s+ObligationId\s+where\s*\n(.*?)^deriving\b/ms) {
  my $block = $1;
  for my $line (split /\n/, $block) {
    if ($line =~ /^\s*\|\s*([A-Za-z_][A-Za-z0-9_]*)\s*$/) {
      push @obligations, $1;
    }
  }
} else {
  setup_fail("model file lacks inductive ObligationId where block: $model_rel");
}
setup_fail("model ObligationId constructor parse failed: $model_rel") unless @obligations;
my %obligation_set = map { $_ => 1 } @obligations;
fail("model ObligationId constructor count=" . scalar(@obligations) . ", expected 8") if @obligations != 8;
fail("model ObligationId constructors repeat") if scalar(keys %obligation_set) != scalar(@obligations);

my %register_obligations;
if ($model =~ /^def\s+obligationRegister\b[^\n]*:=\s*\[(.*?)\]/ms) {
  my $block = $1;
  while ($block =~ /\.([A-Za-z_][A-Za-z0-9_]*)/g) {
    $register_obligations{$1} = 1;
  }
} else {
  setup_fail("model file lacks def obligationRegister list: $model_rel");
}
for my $o (sort keys %obligation_set) {
  fail("obligationRegister lacks declared obligation: $o") unless $register_obligations{$o};
}
for my $o (sort keys %register_obligations) {
  fail("obligationRegister names undeclared obligation: $o") unless $obligation_set{$o};
}

my %declarations;
while ($model =~ /^(?:@\[[^\]]*\]\s*)?(?:(?:private|protected|noncomputable|partial|unsafe)\s+)*(?:structure|inductive|def|theorem|abbrev|class|opaque|axiom|constant)\s+([A-Za-z_][A-Za-z0-9_.']*)/mg) {
  $declarations{$1} = 1;
}
setup_fail("model declaration parse produced no declarations: $model_rel") unless keys %declarations;

my $proof_model = read_file_or_setup("$root/$proof_model_rel", $proof_model_rel);
my $proof_model_declarations = 0;
while ($proof_model =~ /^(?:@\[[^\]]*\]\s*)?(?:(?:private|protected|noncomputable|partial|unsafe)\s+)*(?:structure|inductive|def|theorem|abbrev|class|opaque|axiom|constant)\s+([A-Za-z_][A-Za-z0-9_.']*)/mg) {
  $declarations{$1} = 1;
  $proof_model_declarations++;
}
setup_fail("proof model declaration parse produced no declarations: $proof_model_rel") unless $proof_model_declarations;

my $event_loop_model = read_file_or_setup("$root/$event_loop_model_rel", $event_loop_model_rel);
my $event_loop_declarations = 0;
while ($event_loop_model =~ /^(?:@\[[^\]]*\]\s*)?(?:(?:private|protected|noncomputable|partial|unsafe)\s+)*(?:structure|inductive|def|theorem|abbrev|class|opaque|axiom|constant)\s+([A-Za-z_][A-Za-z0-9_.']*)/mg) {
  $declarations{$1} = 1;
  $event_loop_declarations++;
}
setup_fail("model declaration parse produced no declarations: $event_loop_model_rel") unless $event_loop_declarations;

# --- coverage map parsing and closure ------------------------------------------------------------

my $map_path = "$root/$map_rel";
my $map = read_file_or_setup($map_path, $map_rel);

my @required_surfaces = qw(raw-registry-withdraw wake-waiter owner-stop-close-drain ownership handoff loop-ffi);
my %required_surface = map { $_ => 1 } @required_surfaces;

my $cov_lines = section_lines($map, '## Coverage map');
my $cov_rows = parse_table($cov_lines, 'coverage map',
  ['Surface', 'Scope and operations', 'Source and Lean paths', 'Obligations',
   'Model declarations and relations', 'Behavior contracts']);

my (%seen_surface, %mapped_obligations, %surface_info);
my @contract_refs;
for my $row (@$cov_rows) {
  my @cells = split_cells($row);
  setup_fail("coverage map row does not have 6 cells: [$row]") unless @cells == 6;
  my @surf = backtick_tokens($cells[0]);
  if (@surf != 1) {
    fail("coverage map row surface is not one backticked token: [$cells[0]]");
    next;
  }
  my $sid = $surf[0];
  fail("unknown coverage surface id: $sid") unless $required_surface{$sid};
  fail("duplicate coverage surface row: $sid") if $seen_surface{$sid}++;
  fail("surface $sid has empty scope") if $cells[1] eq '';

  my @paths = backtick_tokens($cells[2]);
  fail("surface $sid has no source or Lean paths") unless @paths;
  for my $p (@paths) {
    fail("surface $sid path is not repository-relative: $p") if $p =~ m{^/} || $p =~ m{(^|/)\.\.(/|$)};
    fail("unresolved path for surface $sid: $p") unless -f "$root/$p";
  }

  my @obls = backtick_tokens($cells[3]);
  fail("surface $sid has no obligation") unless @obls;
  for my $o (@obls) {
    fail("unknown obligation for surface $sid: $o") unless $obligation_set{$o};
    $mapped_obligations{$o} = 1;
  }

  my @decls = backtick_tokens($cells[4]);
  fail("surface $sid has no model declarations") unless @decls;
  for my $d (@decls) {
    fail("unresolved model declaration for surface $sid: $d") unless $declarations{$d};
  }

  my @refs = backtick_tokens($cells[5]);
  fail("surface $sid has no behavior contract") unless @refs;
  for my $ref (@refs) {
    unless ($ref =~ m{^tests/[A-Za-z0-9._/-]+\.md#[a-z0-9_-]+$}) {
      fail("malformed behavior contract reference for surface $sid: $ref");
      next;
    }
    my ($file, $anchor) = split /#/, $ref, 2;
    my $fp = "$root/$file";
    if (!-f $fp) {
      fail("unresolved contract file for surface $sid: $file");
      next;
    }
    my %sl = heading_slugs($fp);
    fail("unresolved contract anchor: $ref") unless $sl{$anchor};
    push @contract_refs, $ref;
  }
  $surface_info{$sid} = {
    paths => { map { $_ => 1 } @paths },
    obligations => { map { $_ => 1 } @obls },
    models => { map { $_ => 1 } @decls },
    contracts => { map { $_ => 1 } @refs },
  };
}

for my $s (@required_surfaces) {
  fail("missing required surface row: $s") unless $seen_surface{$s};
}
for my $s (sort keys %seen_surface) {
  fail("unexpected surface row: $s") unless $required_surface{$s};
}
for my $o (sort keys %obligation_set) {
  fail("uncovered model obligation: $o") unless $mapped_obligations{$o};
}

my %path_surfaces;
for my $sid (sort keys %surface_info) {
  for my $p (sort keys %{$surface_info{$sid}{paths}}) {
    $path_surfaces{$p} ||= [];
    push @{$path_surfaces{$p}}, $sid unless grep { $_ eq $sid } @{$path_surfaces{$p}};
  }
}

# --- relative Markdown links ---------------------------------------------------------------------

my $link_count = 0;
my $md_dir = File::Spec->catdir($root, 'tests');
while ($map =~ /\[[^\]]*\]\(([^)\s]+)\)/g) {
  my $target = $1;
  next if $target =~ m{^(?:https?://|mailto:|tel:)}i;
  my ($pathpart, $anchor) = split /#/, $target, 2;
  my $filepath;
  if (!defined $pathpart || $pathpart eq '') {
    $filepath = $map_path;
  } else {
    $filepath = File::Spec->canonpath(File::Spec->rel2abs($pathpart, $md_dir));
    if (index($filepath, "$root/") != 0) {
      fail("relative Markdown link escapes repository: $target");
      next;
    }
    if (!-f $filepath) {
      fail("unresolved Markdown link path: $target");
      next;
    }
  }
  if (defined $anchor && $anchor ne '') {
    my %sl = heading_slugs($filepath);
    fail("unresolved Markdown link anchor: $target") unless $sl{$anchor};
  }
  $link_count++;
}

# --- primitive registry parsing and exact set/source equality -----------------------------------

my $reg_lines = section_lines($map, '## Primitive registry');
my $reg_rows = parse_table($reg_lines, 'primitive registry',
  ['Primitive', 'C source', 'Lean source', 'Surface']);

my %registry;
sub parse_source_cell {
  my ($cell, $name, $side) = @_;
  my $t = $cell;
  $t =~ s/^\s+|\s+$//g;
  return () if $t eq 'none';
  my @paths = ($t =~ /`([^`]+)`/g);
  my $rest = $t;
  $rest =~ s/`[^`]+`//g;
  $rest =~ s/[,\s]//g;
  if ($rest ne '' || !@paths) {
    fail("malformed $side source cell for primitive $name: [$cell]");
  }
  return @paths;
}

for my $row (@$reg_rows) {
  my @cells = split_cells($row);
  setup_fail("primitive registry row does not have 4 cells: [$row]") unless @cells == 4;
  my @pt = backtick_tokens($cells[0]);
  if (@pt != 1) {
    fail("primitive registry row has no single backticked primitive: [$cells[0]]");
    next;
  }
  my $name = $pt[0];
  unless ($name =~ /^np_[A-Za-z0-9_]+$/) {
    fail("malformed primitive name: $name");
    next;
  }
  if (exists $registry{$name}) {
    fail("duplicate primitive registry row: $name");
    next;
  }
  my @cs = parse_source_cell($cells[1], $name, 'C');
  my @ls = parse_source_cell($cells[2], $name, 'Lean');
  for my $p (@cs, @ls) {
    fail("unresolved registry source path for primitive $name: $p") unless -f "$root/$p";
  }
  my @st = backtick_tokens($cells[3]);
  if (@st != 1) {
    fail("primitive $name must name exactly one backticked surface");
    next;
  }
  my $surf = $st[0];
  fail("primitive $name names unknown surface: $surf") unless $required_surface{$surf};
  $registry{$name} = {
    c => { map { $_ => 1 } @cs },
    l => { map { $_ => 1 } @ls },
    surface => $surf,
  };
}

# C side exact equality, including source file sets.
for my $n (sort keys %$c_names) {
  if (!exists $registry{$n}) {
    fail("unregistered C export: $n");
    next;
  }
  if (!keys %{$registry{$n}{c}}) {
    fail("registered primitive $n has no C source for extracted C export");
    next;
  }
  my $rs = join(',', sort keys %{$registry{$n}{c}});
  my $xs = join(',', sort keys %{$c_names->{$n}});
  fail("wrong C source file for primitive $n: registry=$rs extracted=$xs") unless $rs eq $xs;
}
for my $n (sort keys %registry) {
  next if exists $c_names->{$n};
  if (keys %{$registry{$n}{c}}) {
    fail("registered C primitive missing from C exports: $n");
  }
}

# Lean side exact equality, including source file sets.
for my $n (sort keys %$l_names) {
  if (!exists $registry{$n}) {
    fail("unregistered Lean extern: $n");
    next;
  }
  if (!keys %{$registry{$n}{l}}) {
    fail("registered primitive $n has no Lean source for extracted Lean extern");
    next;
  }
  my $rs = join(',', sort keys %{$registry{$n}{l}});
  my $xs = join(',', sort keys %{$l_names->{$n}});
  fail("wrong Lean source file for primitive $n: registry=$rs extracted=$xs") unless $rs eq $xs;
}
for my $n (sort keys %registry) {
  next if exists $l_names->{$n};
  if (keys %{$registry{$n}{l}}) {
    fail("registered Lean primitive missing from Lean externs: $n");
  }
}

# Union equality and every row has at least one side.
my %union_names = (%$c_names, %$l_names);
for my $n (sort keys %registry) {
  if (!exists $union_names{$n}) {
    fail("registry primitive has neither C export nor Lean extern: $n");
  }
}
for my $n (sort keys %union_names) {
  fail("unregistered primitive: $n") unless exists $registry{$n};
}

# --- affirmative byte-pinned controls on the same detectors -------------------------------------

for my $p (qw(np_uv_read np_ctx_raw_register np_pinned_cell_new
              np_uv_affinity_set np_uv_affinity_get np_uv_pipe_test_configure_next_pair
              np_file_open np_file_error_message)) {
  fail("affirmative primitive control missing from extracted C exports: $p") unless exists $c_names->{$p};
  fail("affirmative primitive control missing from registry: $p") unless exists $registry{$p};
}
for my $name (sort keys %$c_names) {
  if ($name eq 'np_pinned_cell_is_destroyed' || $name =~ /^np_sync_test_/ || $name =~ /^np_pinned_probe_/) {
    fail("excluded non-production C export was extracted: $name");
  }
}
{
  my $pinned_src = read_file_or_setup("$root/c/pinned_cell.c", "c/pinned_cell.c");
  fail("affirmative exclusion source control missing NP_CELL(is_destroyed)") unless $pinned_src =~ /NP_CELL\s*\(\s*is_destroyed\s*\)\s*\(/;
  fail("affirmative exclusion source control missing np_pinned_probe_") unless $pinned_src =~ /np_pinned_probe_/;
  my $sync_src = read_file_or_setup("$root/leanin-core/c/sync_core.c", "leanin-core/c/sync_core.c");
  fail("affirmative exclusion source control missing np_sync_test_") unless $sync_src =~ /np_sync_test_/;
}
for my $d (qw(ObjInv WakeInv IoSeamInv)) {
  fail("affirmative model declaration control missing: $d") unless $declarations{$d};
}
for my $ref (
  'tests/lane-handoff-core-contract.md#c1--wake-target-routes-to-the-recorded-owner-and-falls-back-exactly-once-on-refusal',
  'tests/lane-handoff-core-contract.md#c4--close-and-destroy-tombstones-refuse-publication-drain-ready-slots-and-drop-residual-references-once-at-quiescence',
) {
  my ($file, $anchor) = split /#/, $ref, 2;
  my $fp = "$root/$file";
  if (!-f $fp) {
    fail("affirmative contract heading control file missing: $file");
    next;
  }
  my %sl = heading_slugs($fp);
  fail("affirmative contract heading control missing: $ref") unless $sl{$anchor};
}

# --- disposition table parsing and validation ----------------------------------------------------

my $map_disp_rows = parse_disposition_table($map, $map_rel);
my $disp_rows = $map_disp_rows;
if ($mode eq 'dispose' && $disp_arg ne '') {
  my $dp = File::Spec->file_name_is_absolute($disp_arg)
    ? $disp_arg : File::Spec->catfile($root, $disp_arg);
  setup_fail("disposition file is absent: $disp_arg") unless -f $dp;
  open my $dfh, "<", $dp or setup_fail("cannot read disposition file: $disp_arg: $!");
  local $/;
  my $dtxt = <$dfh>;
  close $dfh;
  $disp_rows = parse_disposition_table($dtxt, $disp_arg);
}

if ($mode eq 'dispose') {
  my @changed;
  setup_fail("changed list file is absent: $changed_list_arg") unless -f $changed_list_arg;
  open my $cfh, "<", $changed_list_arg or setup_fail("cannot read changed list: $changed_list_arg: $!");
  while (my $line = <$cfh>) {
    $line =~ s/\r?\n$//;
    next if $line eq '';
    push @changed, $line;
  }
  close $cfh;

  my %allowed_disp = map { $_ => 1 } (
    'semantics preserved + matching controls', 'model updated', 'new seam operation');
  my %seen_pair;
  my %disp_index;
  for my $row (@$disp_rows) {
    my @cells = split_cells($row);
    setup_fail("malformed disposition table row: [$row]") unless @cells == 4;
    my ($path_cell, $surf_cell, $disp_cell, $ev_cell) = @cells;

    my @pt = backtick_tokens($path_cell);
    my $prest = $path_cell;
    $prest =~ s/`[^`]+`//g;
    $prest =~ s/\s//g;
    if (@pt != 1 || $prest ne '') {
      fail("malformed disposition changed path cell: [$path_cell]");
      next;
    }
    my $path = $pt[0];
    if ($path eq '' || $path =~ m{^/} || $path =~ m{(^|/)\.(?:\.)?(/|$)} ||
        $path !~ m{^[A-Za-z0-9._+-]+(?:/[A-Za-z0-9._+-]+)*$}) {
      fail("malformed disposition changed path: $path");
      next;
    }

    my @st = backtick_tokens($surf_cell);
    my $srest = $surf_cell;
    $srest =~ s/`[^`]+`//g;
    $srest =~ s/\s//g;
    if (@st != 1 || $srest ne '') {
      fail("malformed disposition surface cell: [$surf_cell]");
      next;
    }
    my $sid = $st[0];
    if (!$required_surface{$sid}) {
      fail("unknown disposition surface: $sid");
      next;
    }

    my @dt = backtick_tokens($disp_cell);
    my $drest = $disp_cell;
    $drest =~ s/`[^`]+`//g;
    $drest =~ s/\s//g;
    if (@dt != 1 || $drest ne '') {
      fail("malformed disposition cell for $path on surface $sid: [$disp_cell]");
      next;
    }
    my $disp = $dt[0];
    my $disp_ok = $allowed_disp{$disp} ? 1 : 0;
    fail("invalid disposition token for $path on surface $sid: $disp") unless $disp_ok;

    if ($seen_pair{"$path\0$sid"}++) {
      fail("duplicate disposition row for $path on surface $sid");
    }
    unless ($surface_info{$sid} && exists $surface_info{$sid}{paths}{$path}) {
      fail("disposition path/surface pair is not mapped: $path on surface $sid");
    }

    my @ev = backtick_tokens($ev_cell);
    my $erest = $ev_cell;
    $erest =~ s/`[^`]+`//g;
    $erest =~ s/[,\s]//g;
    if ($erest ne '' || !@ev) {
      fail("malformed disposition evidence cell for $path on surface $sid: [$ev_cell]");
      next;
    }
    my ($has_scenario, $has_model, $has_obligation, $has_primitive) = (0, 0, 0, 0);
    for my $tok (@ev) {
      if ($tok =~ /^scenario:(.+)$/) {
        my $ref = $1;
        if ($ref !~ m{^tests/[A-Za-z0-9._/-]+\.md#[a-z0-9_-]+$}) {
          fail("malformed scenario evidence token for $path on surface $sid: $tok");
          next;
        }
        my ($file, $anchor) = split /#/, $ref, 2;
        my $fp = "$root/$file";
        if (!-f $fp) {
          fail("unresolved scenario evidence token for $path on surface $sid: $tok");
          next;
        }
        my %sl = heading_slugs($fp);
        if (!$sl{$anchor}) {
          fail("unresolved scenario evidence token for $path on surface $sid: $tok");
          next;
        }
        if (!$surface_info{$sid}{contracts}{$ref}) {
          fail("scenario evidence is not mapped to surface $sid: $ref");
          next;
        }
        $has_scenario = 1;
      } elsif ($tok =~ /^model:(.+)$/) {
        my $decl = $1;
        if ($decl !~ /^[A-Za-z_][A-Za-z0-9_.']*$/) {
          fail("malformed model evidence token for $path on surface $sid: $tok");
          next;
        }
        if (!$declarations{$decl}) {
          fail("unknown model declaration evidence for $path on surface $sid: $decl");
          next;
        }
        if (!$surface_info{$sid}{models}{$decl}) {
          fail("model evidence is not mapped to surface $sid: $decl");
          next;
        }
        $has_model = 1;
      } elsif ($tok =~ /^obligation:(.+)$/) {
        my $oid = $1;
        if ($oid !~ /^[A-Za-z_][A-Za-z0-9_]*$/) {
          fail("malformed obligation evidence token for $path on surface $sid: $tok");
          next;
        }
        if (!$obligation_set{$oid}) {
          fail("unknown obligation evidence for $path on surface $sid: $oid");
          next;
        }
        if (!$surface_info{$sid}{obligations}{$oid}) {
          fail("obligation evidence is not mapped to surface $sid: $oid");
          next;
        }
        $has_obligation = 1;
      } elsif ($tok =~ /^primitive:(.+)$/) {
        my $pname = $1;
        if ($pname !~ /^np_[A-Za-z0-9_]+$/) {
          fail("malformed primitive evidence token for $path on surface $sid: $tok");
          next;
        }
        if (!$registry{$pname}) {
          fail("unregistered primitive evidence for $path on surface $sid: $pname");
          next;
        }
        if ($registry{$pname}{surface} ne $sid) {
          fail("primitive evidence is not assigned to surface $sid: $pname");
          next;
        }
        $has_primitive = 1;
      } else {
        fail("malformed disposition evidence token for $path on surface $sid: $tok");
      }
    }
    if ($disp_ok) {
      if ($disp eq 'semantics preserved + matching controls') {
        fail("missing scenario evidence for disposition '$disp' on $path surface $sid") unless $has_scenario;
      } elsif ($disp eq 'model updated') {
        fail("missing model evidence for disposition '$disp' on $path surface $sid") unless $has_model;
        fail("missing scenario evidence for disposition '$disp' on $path surface $sid") unless $has_scenario;
      } elsif ($disp eq 'new seam operation') {
        fail("missing primitive evidence for disposition '$disp' on $path surface $sid") unless $has_primitive;
        fail("missing obligation evidence for disposition '$disp' on $path surface $sid") unless $has_obligation;
        fail("missing scenario evidence for disposition '$disp' on $path surface $sid") unless $has_scenario;
      }
    }
    $disp_index{"$path\0$sid"} = $disp;
  }

  my ($changed_count, $mapped_pairs, $unrelated) = (0, 0, 0);
  open my $tsv, ">", "$work/dispose.tsv" or setup_fail("cannot write dispose records: $!");
  for my $cp (@changed) {
    $changed_count++;
    my $surfs = $path_surfaces{$cp};
    if (!$surfs || !@$surfs) {
      $unrelated++;
      print $tsv "unrelated\t$cp\n";
      next;
    }
    for my $sid (sort @$surfs) {
      $mapped_pairs++;
      my $key = "$cp\0$sid";
      if (!exists $disp_index{$key}) {
        fail("missing disposition for $cp on surface $sid");
        next;
      }
      print $tsv "pair\t$cp\t$sid\t$disp_index{$key}\n";
    }
  }
  close $tsv;
  note_fact('disposeChanged', $changed_count);
  note_fact('disposeMappedPairs', $mapped_pairs);
  note_fact('disposeUnrelated', $unrelated);
}

note_fact('cPrimitives', scalar keys %$c_names);
note_fact('leanPrimitives', scalar keys %$l_names);
note_fact('leanExternFiles', scalar keys %$l_files);
note_fact('registryRows', scalar keys %registry);
note_fact('surfaces', scalar keys %seen_surface);
note_fact('obligations', scalar keys %obligation_set);
note_fact('declarations', scalar keys %declarations);
note_fact('contractRefs', scalar @contract_refs);
note_fact('markdownLinks', $link_count);

open my $fact_fh, ">", "$work/facts" or die "cannot write facts: $!";
print $fact_fh "$_\n" for @facts;
close $fact_fh;

open my $log_fh, ">", $log or die "cannot write log: $!";
if (@failures) {
  print $log_fh "$_\n" for @failures;
  close $log_fh;
  exit 1;
}
close $log_fh;
exit 0;
PERL
}

# =====================================================================================================
# FI1 — coverage map, model declarations, contract anchors and primitive registry closure
# =====================================================================================================

run_fi1() {
  local work="$tmp/fi1-real" log="$tmp/fi1-real.log"
  run_detector fi1 "$repo_root" "$work" "$log" "" ""
  local rc=$?
  if [ "$rc" -eq 2 ]; then
    setup_error "FI1 detector reported a setup failure" "$(cat "$log")"
  fi
  if [ "$rc" -ne 0 ]; then
    local -a details=()
    while IFS= read -r line; do details+=("$line"); done <"$log"
    assertion_failed "coverage-map or primitive-registry closure failed" "${details[@]}"
  fi

  local c_count l_count rows surfaces obligations declarations refs links
  c_count="$(fact "$work/facts" cPrimitives)"
  l_count="$(fact "$work/facts" leanPrimitives)"
  rows="$(fact "$work/facts" registryRows)"
  surfaces="$(fact "$work/facts" surfaces)"
  obligations="$(fact "$work/facts" obligations)"
  declarations="$(fact "$work/facts" declarations)"
  refs="$(fact "$work/facts" contractRefs)"
  links="$(fact "$work/facts" markdownLinks)"
  printf 'fi1|role=affirmative-control|root=%s|primitives=np_uv_read,np_ctx_raw_register,np_pinned_cell_new,np_uv_affinity_set,np_uv_affinity_get,np_uv_pipe_test_configure_next_pair,np_file_open,np_file_error_message|excluded=np_pinned_cell_is_destroyed,np_sync_test_*,np_pinned_probe_*|declarations=ObjInv,WakeInv,IoSeamInv|scenarioHeadings=C1,C4|status=accepted|done=1\n' "$repo_root"
  printf 'fi1|role=map-closure|root=%s|surfaces=%s|obligations=%s|modelDeclarations=%s|contractRefs=%s|markdownLinks=%s|accepted=1|done=1\n' \
    "$repo_root" "$surfaces" "$obligations" "$declarations" "$refs" "$links"
  printf 'fi1|role=primitive-registry|root=%s|cPrimitives=%s|leanPrimitives=%s|registryRows=%s|exactEquality=1|done=1\n' \
    "$repo_root" "$c_count" "$l_count" "$rows"

  local pristine="$tmp/fi1-tree"
  mkdir -p "$pristine/c" "$pristine/LeanIn" "$pristine/tests" \
    "$pristine/leanin-core/LeanInCore" "$pristine/leanin-core/c" \
    "$pristine/leanin-core-proofs/LeanInCoreProofs/Model" ||
    setup_error "cannot create isolated copy tree"
  cp -R "$repo_root/c/." "$pristine/c/" || setup_error "cannot copy C seam files into isolated tree"
  cp -R "$repo_root/LeanIn/." "$pristine/LeanIn/" || setup_error "cannot copy Lean files into isolated tree"
  cp "$repo_root"/tests/*.md "$pristine/tests/" || setup_error "cannot copy behavior-contract pages into isolated tree"
  cp -R "$repo_root/leanin-core/LeanInCore/." "$pristine/leanin-core/LeanInCore/" ||
    setup_error "cannot copy leanin-core Lean seam files into isolated tree"
  cp -R "$repo_root/leanin-core/c/." "$pristine/leanin-core/c/" ||
    setup_error "cannot copy leanin-core C seam files into isolated tree"
  cp "$repo_root/$proof_model_rel" "$pristine/$proof_model_rel" || setup_error "cannot copy concrete model into isolated tree"

  local case_dir case_work case_log case_rc
  run_negative() {
    local name="$1" dir="$2" expect="$3"
    case_work="$tmp/fi1-neg-$name"
    case_log="$tmp/fi1-neg-$name.log"
    run_detector fi1 "$dir" "$case_work" "$case_log" "" ""
    case_rc=$?
    if [ "$case_rc" -ne 1 ]; then
      setup_error "negative control $name returned $case_rc, expected 1" "$(cat "$case_log" 2>/dev/null || true)"
    fi
    if ! grep -Fq -- "$expect" "$case_log"; then
      setup_error "negative control $name did not report the expected relation: $expect" "$(cat "$case_log")"
    fi
    printf 'fi1|role=negative-control|case=%s|rejected=1|expectedRelation=%s|done=1\n' "$name" "$expect"
  }

  run_setup_negative() {
    local name="$1" dir="$2" expect="$3"
    case_work="$tmp/fi1-setup-$name"
    case_log="$tmp/fi1-setup-$name.log"
    run_detector fi1 "$dir" "$case_work" "$case_log" "" ""
    case_rc=$?
    if [ "$case_rc" -ne 2 ]; then
      setup_error "setup negative control $name returned $case_rc, expected 2" "$(cat "$case_log" 2>/dev/null || true)"
    fi
    if ! grep -Fq -- "$expect" "$case_log"; then
      setup_error "setup negative control $name did not report the expected relation: $expect" "$(cat "$case_log")"
    fi
    printf 'fi1|role=negative-control|case=%s|setupFailed=1|expectedRelation=%s|done=1\n' "$name" "$expect"
  }

  case_dir="$tmp/fi1-case-unregistered-c-export"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for unregistered C export control"
  printf '\nLEAN_EXPORT lean_object *np_synthetic_unregistered_export(void) { return lean_box(0); }\n' >>"$case_dir/c/netuv.c"
  run_negative "unregistered-c-export" "$case_dir" "unregistered C export: np_synthetic_unregistered_export"

  case_dir="$tmp/fi1-case-unregistered-lean-extern"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for unregistered Lean extern control"
  printf '\n@[extern "np_synthetic_unregistered_extern"]\nopaque syntheticUnregisteredExtern : IO Unit\n' >>"$case_dir/LeanIn/Runtime/Io.lean"
  run_negative "unregistered-lean-extern" "$case_dir" "unregistered Lean extern: np_synthetic_unregistered_extern"

  case_dir="$tmp/fi1-case-unregistered-file-core-c-export"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for unregistered file_core C export control"
  printf '\nLEAN_EXPORT lean_object *np_file_synthetic_unregistered_export(void) { return lean_box(0); }\n' >>"$case_dir/leanin-core/c/file_core.c"
  run_negative "unregistered-file-core-c-export" "$case_dir" "unregistered C export: np_file_synthetic_unregistered_export"

  case_dir="$tmp/fi1-case-unregistered-file-core-lean-extern"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for unregistered file_core Lean extern control"
  printf '\n@[extern "np_file_synthetic_unregistered_extern"]\nopaque syntheticFileUnregisteredExtern : IO Unit\n' >>"$case_dir/leanin-core/LeanInCore/Native/FileCore.lean"
  run_negative "unregistered-file-core-lean-extern" "$case_dir" "unregistered Lean extern: np_file_synthetic_unregistered_extern"

  case_dir="$tmp/fi1-case-missing-obligation"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for missing obligation control"
  perl -i -pe 's/`leanPolicyBoundary`//g' "$case_dir/$map_rel"
  run_negative "missing-obligation" "$case_dir" "uncovered model obligation: leanPolicyBoundary"

  case_dir="$tmp/fi1-case-missing-model-declaration"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for missing model declaration control"
  perl -i -ne 'print unless /^structure SlotInv\b/' "$case_dir/$model_rel"
  run_negative "missing-model-declaration" "$case_dir" "unresolved model declaration"

  case_dir="$tmp/fi1-case-missing-event-loop-model-declaration"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for missing event-loop model declaration control"
  perl -i -ne 'print unless /^inductive LoopStep\b/' "$case_dir/$event_loop_model_rel"
  run_negative "missing-event-loop-model-declaration" "$case_dir" "unresolved model declaration for surface loop-ffi: LoopStep"

  case_dir="$tmp/fi1-case-missing-contract-anchor"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for missing contract anchor control"
  perl -i -ne 'print unless /^### MC1\b/' "$case_dir/tests/mpsc-control-contract.md"
  run_negative "missing-contract-anchor" "$case_dir" "unresolved contract anchor: tests/mpsc-control-contract.md#mc1--"

  # Acceptance control: a test-guarded export is recognized as non-production and accepted.
  case_dir="$tmp/fi1-case-test-guarded-export"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for test-guarded export control"
  printf '\n#ifdef NATIVE_SYNC_TEST\nLEAN_EXPORT uint64_t np_f274_test_guarded_export(void) { return 0; }\n#endif\n' >>"$case_dir/leanin-core/c/sync_core.c"
  case_work="$tmp/fi1-acc-test-guarded-export"
  case_log="$tmp/fi1-acc-test-guarded-export.log"
  run_detector fi1 "$case_dir" "$case_work" "$case_log" "" ""
  case_rc=$?
  if [ "$case_rc" -ne 0 ]; then
    setup_error "acceptance control test-guarded export returned $case_rc, expected 0" "$(cat "$case_log" 2>/dev/null || true)"
  fi
  if grep -Fq 'np_f274_test_guarded_export' "$case_log"; then
    setup_error "acceptance control test-guarded export was treated as registered"
  fi
  printf 'fi1|role=acceptance-control|case=test-guarded-export|accepted=1|registered=0|done=1\n'

  # Setup negative: an export under an unknown preprocessor guard is a setup failure.
  case_dir="$tmp/fi1-case-unknown-preprocessor-guard"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for unknown guard control"
  printf '\n#ifdef F274_UNKNOWN_GUARD\nLEAN_EXPORT uint64_t np_f274_unknown_guarded_export(void) { return 0; }\n#endif\n' >>"$case_dir/c/netuv.c"
  run_setup_negative "unknown-preprocessor-guard" "$case_dir" "unknown preprocessor guard"

  # Setup negative: an unmodeled platform/compiler guard around an export is a setup failure.
  case_dir="$tmp/fi1-case-unmodeled-platform-guard"
  cp -R "$pristine" "$case_dir" || setup_error "cannot copy isolated tree for unmodeled platform guard control"
  printf '\n#if defined(__GNUC__)\nLEAN_EXPORT uint64_t np_f274_gnuc_guarded_export(void) { return 0; }\n#endif\n' >>"$case_dir/c/netuv.c"
  run_setup_negative "unmodeled-platform-guard" "$case_dir" "unknown preprocessor guard"
}

# =====================================================================================================
# FI2 — disposition checker affirmative and negative controls on the real tree and isolated copies
# =====================================================================================================

write_changed_list_file() {
  local file="$1"
  shift
  : >"$file" || setup_error "cannot write changed list $file"
  local p
  for p in "$@"; do
    printf '%s\n' "$p" >>"$file" || setup_error "cannot append changed path to $file"
  done
}

write_disposition_file() {
  local file="$1"
  shift
  {
    printf '## Disposition table\n\n'
    printf '| Changed path | Surface | Disposition | Evidence |\n'
    printf '| --- | --- | --- | --- |\n'
    local row
    for row in "$@"; do printf '%s\n' "$row"; done
  } >"$file" || setup_error "cannot write disposition file $file"
}

copy_isolated_tree() {
  local dest="$1"
  mkdir -p "$dest/c" "$dest/LeanIn" "$dest/tests" \
    "$dest/leanin-core/LeanInCore" "$dest/leanin-core/c" \
    "$dest/leanin-core-proofs/LeanInCoreProofs/Model" ||
    setup_error "cannot create isolated tree $dest"
  cp -R "$repo_root/c/." "$dest/c/" || setup_error "cannot copy C seam files into $dest"
  cp -R "$repo_root/LeanIn/." "$dest/LeanIn/" || setup_error "cannot copy Lean files into $dest"
  cp "$repo_root"/tests/*.md "$dest/tests/" || setup_error "cannot copy contract pages into $dest"
  cp -R "$repo_root/leanin-core/LeanInCore/." "$dest/leanin-core/LeanInCore/" ||
    setup_error "cannot copy leanin-core Lean seam files into $dest"
  cp -R "$repo_root/leanin-core/c/." "$dest/leanin-core/c/" ||
    setup_error "cannot copy leanin-core C seam files into $dest"
  cp "$repo_root/$proof_model_rel" "$dest/$proof_model_rel" || setup_error "cannot copy concrete model into $dest"
}

run_dispose() {
  local work="$tmp/dispose-work" log="$tmp/dispose.log"
  local list="$tmp/dispose-changed.list"
  write_changed_list_file "$list" "${changed_paths[@]}"
  run_detector dispose "$repo_root" "$work" "$log" "$disposition_file" "$list"
  local rc=$?
  if [ "$rc" -eq 2 ]; then
    setup_error "dispose detector reported a setup failure" "$(cat "$log")"
  fi
  if [ "$rc" -ne 0 ]; then
    local -a details=()
    while IFS= read -r line; do details+=("$line"); done <"$log"
    assertion_failed "disposition check failed" "${details[@]}"
  fi
  local kind path surface disp
  while IFS=$'\t' read -r kind path surface disp; do
    case "$kind" in
    unrelated)
      printf 'dispose|role=unrelated|path=%s|surfaces=none|status=accepted|done=1\n' "$path"
      ;;
    pair)
      printf 'dispose|role=disposition|path=%s|surface=%s|disposition=%s|status=accepted|done=1\n' \
        "$path" "$surface" "$disp"
      ;;
    esac
  done <"$work/dispose.tsv"
  printf 'dispose|role=summary|changed=%s|mappedPairs=%s|unrelated=%s|status=accepted|done=1\n' \
    "$(fact "$work/facts" disposeChanged)" \
    "$(fact "$work/facts" disposeMappedPairs)" \
    "$(fact "$work/facts" disposeUnrelated)"
}

fi2_count=0
fi2_accept() {
  local case_name="$1" root="$2" disp="$3" list="$4"
  local work="$tmp/fi2-acc-$case_name" log="$tmp/fi2-acc-$case_name.log"
  run_detector dispose "$root" "$work" "$log" "$disp" "$list"
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "FI2 affirmative control $case_name returned $rc, expected 0" "$(cat "$log" 2>/dev/null || true)"
  fi
}

fi2_negative() {
  local case_name="$1" root="$2" disp="$3" list="$4" expect="$5"
  local work="$tmp/fi2-neg-$case_name" log="$tmp/fi2-neg-$case_name.log"
  run_detector dispose "$root" "$work" "$log" "$disp" "$list"
  local rc=$?
  if [ "$rc" -ne 1 ]; then
    setup_error "FI2 negative control $case_name returned $rc, expected 1" "$(cat "$log" 2>/dev/null || true)"
  fi
  if ! grep -Fq -- "$expect" "$log"; then
    setup_error "FI2 negative control $case_name did not report the expected relation: $expect" "$(cat "$log" 2>/dev/null || true)"
  fi
  fi2_count=$((fi2_count + 1))
  printf 'fi2|role=negative-control|case=%s|rejected=1|expectedRelation=%s|done=1\n' "$case_name" "$expect"
}

fi2_cli_accept() {
  local case_name="$1" path="$2" surface="$3" disp_file="$4" expected_disp="$5"
  local out="$tmp/fi2-cli-$case_name.out" err="$tmp/fi2-cli-$case_name.err"
  bash "$repo_root/tests/formal-impact-contract.sh" dispose --changed "$path" --disposition "$disp_file" \
    >"$out" 2>"$err"
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "FI2 CLI affirmative control $case_name returned $rc, expected 0" \
      "$(cat "$out" 2>/dev/null || true)" "$(cat "$err" 2>/dev/null || true)"
  fi
  local record="dispose|role=disposition|path=$path|surface=$surface|disposition=$expected_disp|status=accepted|done=1"
  if ! grep -Fq -- "$record" "$out"; then
    setup_error "FI2 CLI affirmative control $case_name did not emit the accepted disposition record: $record" \
      "$(cat "$out" 2>/dev/null || true)"
  fi
  if ! grep -Fq -- "dispose|role=summary|changed=1|mappedPairs=1|unrelated=0|status=accepted|done=1" "$out"; then
    setup_error "FI2 CLI affirmative control $case_name did not emit the summary mappedPairs=1 record" \
      "$(cat "$out" 2>/dev/null || true)"
  fi
  fi2_count=$((fi2_count + 1))
  printf 'fi2|role=cli-control|case=%s|path=%s|surface=%s|disposition=%s|rc=0|status=accepted|done=1\n' \
    "$case_name" "$path" "$surface" "$expected_disp"
}

fi2_cli_negative() {
  local case_name="$1" path="$2" surface="$3" disp_file="$4" expect="$5"
  local out="$tmp/fi2-cli-$case_name.out" err="$tmp/fi2-cli-$case_name.err"
  bash "$repo_root/tests/formal-impact-contract.sh" dispose --changed "$path" --disposition "$disp_file" \
    >"$out" 2>"$err"
  local rc=$?
  if [ "$rc" -ne 1 ]; then
    setup_error "FI2 CLI negative control $case_name returned $rc, expected 1" \
      "$(cat "$out" 2>/dev/null || true)" "$(cat "$err" 2>/dev/null || true)"
  fi
  if ! grep -Fq -- "$expect" "$err"; then
    setup_error "FI2 CLI negative control $case_name did not report the expected relation: $expect" \
      "$(cat "$err" 2>/dev/null || true)"
  fi
  fi2_count=$((fi2_count + 1))
  printf 'fi2|role=cli-control|case=%s|path=%s|surface=%s|rc=1|rejected=1|expectedRelation=%s|done=1\n' \
    "$case_name" "$path" "$surface" "$expect"
}

fi2_setup_control() {
  local case_name="$1" root="$2" disp="$3" list="$4" expect="$5"
  local work="$tmp/fi2-setup-$case_name" log="$tmp/fi2-setup-$case_name.log"
  run_detector dispose "$root" "$work" "$log" "$disp" "$list"
  local rc=$?
  if [ "$rc" -ne 2 ]; then
    setup_error "FI2 setup control $case_name returned $rc, expected 2" "$(cat "$log" 2>/dev/null || true)"
  fi
  if ! grep -Fq -- "$expect" "$log"; then
    setup_error "FI2 setup control $case_name did not report the expected relation: $expect" "$(cat "$log" 2>/dev/null || true)"
  fi
  fi2_count=$((fi2_count + 1))
  printf 'fi2|role=setup-control|case=%s|setupFailed=1|expectedRelation=%s|done=1\n' "$case_name" "$expect"
}

run_fi2() {
  local work="$tmp/fi2-work"
  mkdir -p "$work" || setup_error "cannot create FI2 scratch directory"
  local handoff_path="LeanIn/Runtime/LaneHandoff/MpscControl.lean"
  local handoff_scenario="tests/mpsc-control-contract.md#mc1--independent-capacities-bounded-control-prefix-before-data-fifo-and-flood-resistance"
  local handoff_model="ChannelInv"
  local handoff_obligation="boundedPrimitives"
  local handoff_primitive="np_lane_slot_new"

  local handoff_list="$tmp/fi2-handoff.list" unrelated_list="$tmp/fi2-unrelated.list"
  write_changed_list_file "$handoff_list" "$handoff_path"
  write_changed_list_file "$unrelated_list" docs/proof-strategy.md

  # Affirmative: a real unrelated path is accepted with no mapped surface.
  local u_work="$tmp/fi2-unrelated-work" u_log="$tmp/fi2-unrelated.log"
  run_detector dispose "$repo_root" "$u_work" "$u_log" "" "$unrelated_list"
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "FI2 unrelated control returned $rc, expected 0" "$(cat "$u_log" 2>/dev/null || true)"
  fi
  if ! grep -Fq $'unrelated\tdocs/proof-strategy.md' "$u_work/dispose.tsv"; then
    setup_error "FI2 unrelated control did not record docs/proof-strategy.md as unrelated"
  fi
  fi2_count=$((fi2_count + 1))
  printf 'fi2|role=affirmative-control|case=unrelated-path|path=docs/proof-strategy.md|surfaces=none|status=accepted|done=1\n'

  # Affirmative: each disposition token is accepted on a mapped single-surface path.
  local disp_semantics="$tmp/fi2-semantics.md"
  write_disposition_file "$disp_semantics" \
    "| \`$handoff_path\` | \`handoff\` | \`semantics preserved + matching controls\` | \`scenario:$handoff_scenario\` |"
  fi2_accept "semantics-preserved" "$repo_root" "$disp_semantics" "$handoff_list"
  fi2_count=$((fi2_count + 1))
  printf 'fi2|role=affirmative-control|case=disposition-semantics-preserved|path=%s|surface=handoff|disposition=semantics preserved + matching controls|status=accepted|done=1\n' "$handoff_path"

  local disp_model="$tmp/fi2-model.md"
  write_disposition_file "$disp_model" \
    "| \`$handoff_path\` | \`handoff\` | \`model updated\` | \`model:$handoff_model\`, \`scenario:$handoff_scenario\` |"
  fi2_accept "model-updated" "$repo_root" "$disp_model" "$handoff_list"
  fi2_count=$((fi2_count + 1))
  printf 'fi2|role=affirmative-control|case=disposition-model-updated|path=%s|surface=handoff|disposition=model updated|status=accepted|done=1\n' "$handoff_path"

  local disp_new="$tmp/fi2-new-seam.md"
  write_disposition_file "$disp_new" \
    "| \`$handoff_path\` | \`handoff\` | \`new seam operation\` | \`primitive:$handoff_primitive\`, \`obligation:$handoff_obligation\`, \`scenario:$handoff_scenario\` |"
  fi2_accept "new-seam-operation" "$repo_root" "$disp_new" "$handoff_list"
  fi2_count=$((fi2_count + 1))
  printf 'fi2|role=affirmative-control|case=disposition-new-seam-operation|path=%s|surface=handoff|disposition=new seam operation|status=accepted|done=1\n' "$handoff_path"

  # Synthetic mapped path control on an isolated copy of the tree.
  local syn_tree="$tmp/fi2-synthetic-tree"
  copy_isolated_tree "$syn_tree"
  printf 'namespace F274Synthetic\nend F274Synthetic\n' >"$syn_tree/LeanIn/Runtime/F274Synthetic.lean" ||
    setup_error "cannot create synthetic Lean path in isolated tree"
  perl -i -pe 'if (/^\| `handoff` \|/) { my @c = split /\|/, $_, -1; $c[3] =~ s/\s+$//; $c[3] .= q{, `LeanIn/Runtime/F274Synthetic.lean` }; $_ = join("|", @c); }' \
    "$syn_tree/$map_rel" || setup_error "cannot append synthetic path to copied coverage map"
  if ! grep -Fq '`LeanIn/Runtime/F274Synthetic.lean`' "$syn_tree/$map_rel"; then
    setup_error "synthetic path append did not change the copied coverage map"
  fi
  local syn_path="LeanIn/Runtime/F274Synthetic.lean"
  local syn_list="$tmp/fi2-synthetic.list"
  write_changed_list_file "$syn_list" "$syn_path"
  local syn_disp="$tmp/fi2-synthetic.md"
  write_disposition_file "$syn_disp" \
    "| \`$syn_path\` | \`handoff\` | \`semantics preserved + matching controls\` | \`scenario:$handoff_scenario\` |"
  fi2_accept "synthetic-mapped-path" "$syn_tree" "$syn_disp" "$syn_list"
  fi2_count=$((fi2_count + 1))
  printf 'fi2|role=affirmative-control|case=synthetic-mapped-path|path=%s|surface=handoff|status=accepted|done=1\n' "$syn_path"
  local syn_empty="$tmp/fi2-synthetic-empty.md"
  write_disposition_file "$syn_empty"
  fi2_negative "synthetic-mapped-path-missing-row" "$syn_tree" "$syn_empty" "$syn_list" \
    "missing disposition for $syn_path on surface handoff"

  # Negative: missing disposition row.
  local empty_disp="$tmp/fi2-empty.md"
  write_disposition_file "$empty_disp"
  fi2_negative "missing-disposition" "$repo_root" "$empty_disp" "$handoff_list" \
    "missing disposition for $handoff_path on surface handoff"

  # Negative: invalid disposition token.
  local bad_token="$tmp/fi2-bad-token.md"
  write_disposition_file "$bad_token" \
    "| \`$handoff_path\` | \`handoff\` | \`proved\` | \`scenario:$handoff_scenario\` |"
  fi2_negative "invalid-disposition-token" "$repo_root" "$bad_token" "$handoff_list" \
    "invalid disposition token"

  # Negative: missing required scenario evidence.
  local no_scenario="$tmp/fi2-no-scenario.md"
  write_disposition_file "$no_scenario" \
    "| \`$handoff_path\` | \`handoff\` | \`semantics preserved + matching controls\` | \`model:$handoff_model\` |"
  fi2_negative "missing-evidence-no-scenario" "$repo_root" "$no_scenario" "$handoff_list" \
    "missing scenario evidence for disposition"

  # Negative: unregistered primitive used by a new seam operation.
  local unreg_prim="$tmp/fi2-unregistered-primitive.md"
  write_disposition_file "$unreg_prim" \
    "| \`$handoff_path\` | \`handoff\` | \`new seam operation\` | \`primitive:np_f274_unknown\`, \`obligation:$handoff_obligation\`, \`scenario:$handoff_scenario\` |"
  fi2_negative "new-seam-unregistered-primitive" "$repo_root" "$unreg_prim" "$handoff_list" \
    "unregistered primitive evidence"

  # Public CLI: the documented dispose route on the mapped path accepts a valid row and
  # rejects a missing row, an invalid token and an unregistered primitive.
  fi2_cli_accept "cli-dispose-semantics-preserved" "$handoff_path" handoff "$disp_semantics" \
    "semantics preserved + matching controls"
  fi2_cli_negative "cli-dispose-missing-disposition" "$handoff_path" handoff "$empty_disp" \
    "missing disposition for $handoff_path on surface handoff"
  fi2_cli_negative "cli-dispose-invalid-token" "$handoff_path" handoff "$bad_token" \
    "invalid disposition token"
  fi2_cli_negative "cli-dispose-unregistered-primitive" "$handoff_path" handoff "$unreg_prim" \
    "unregistered primitive evidence"

  # Negative: disposition path/surface pair is not a mapped pair.
  local unmapped_pair="$tmp/fi2-unmapped-pair.md"
  write_disposition_file "$unmapped_pair" \
    "| \`$handoff_path\` | \`ownership\` | \`semantics preserved + matching controls\` | \`scenario:tests/lane-handoff-core-contract.md#c3--native-slot-publication-retains-and-marks-before-publication-moves-on-take-and-hands-back-owned-refusals\` |"
  fi2_negative "unmapped-path-surface-pair" "$repo_root" "$unmapped_pair" "$handoff_list" \
    "disposition path/surface pair is not mapped"

  # Negative: duplicate (path, surface) rows.
  local dup_rows="$tmp/fi2-duplicate.md"
  write_disposition_file "$dup_rows" \
    "| \`$handoff_path\` | \`handoff\` | \`semantics preserved + matching controls\` | \`scenario:$handoff_scenario\` |" \
    "| \`$handoff_path\` | \`handoff\` | \`semantics preserved + matching controls\` | \`scenario:$handoff_scenario\` |"
  fi2_negative "duplicate-path-surface-row" "$repo_root" "$dup_rows" "$handoff_list" \
    "duplicate disposition row for $handoff_path on surface handoff"

  # Negative: unknown or unmapped evidence tokens of every kind.
  run_token_negative() {
    local cname="$1" disp="$2" evidence="$3" expect="$4"
    local f="$tmp/fi2-disp-$cname.md"
    write_disposition_file "$f" \
      "| \`$handoff_path\` | \`handoff\` | \`$disp\` | $evidence |"
    fi2_negative "$cname" "$repo_root" "$f" "$handoff_list" "$expect"
  }
  run_token_negative "unmapped-scenario-evidence" "semantics preserved + matching controls" \
    '`scenario:tests/awaitable-contract.md#aa1--a-foreign-threads-serve-completes-a-parked-awaited-receive-on-the-carrier-thread`' \
    "scenario evidence is not mapped to surface handoff"
  run_token_negative "unknown-scenario-evidence" "semantics preserved + matching controls" \
    '`scenario:tests/mpsc-control-contract.md#f274-no-such-anchor`' \
    "unresolved scenario evidence token"
  run_token_negative "unmapped-model-evidence" "model updated" \
    "\`model:ObjInv\`, \`scenario:$handoff_scenario\`" \
    "model evidence is not mapped to surface handoff"
  run_token_negative "unknown-model-evidence" "model updated" \
    "\`model:F274UnknownDeclaration\`, \`scenario:$handoff_scenario\`" \
    "unknown model declaration evidence"
  run_token_negative "unmapped-obligation-evidence" "semantics preserved + matching controls" \
    '`obligation:ioCapabilitySeam`, `scenario:tests/mpsc-control-contract.md#mc1--independent-capacities-bounded-control-prefix-before-data-fifo-and-flood-resistance`' \
    "obligation evidence is not mapped to surface handoff"
  run_token_negative "unknown-obligation-evidence" "semantics preserved + matching controls" \
    '`obligation:f274UnknownObligation`, `scenario:tests/mpsc-control-contract.md#mc1--independent-capacities-bounded-control-prefix-before-data-fifo-and-flood-resistance`' \
    "unknown obligation evidence"
  run_token_negative "unmapped-primitive-evidence" "semantics preserved + matching controls" \
    '`primitive:np_uv_read`, `scenario:tests/mpsc-control-contract.md#mc1--independent-capacities-bounded-control-prefix-before-data-fifo-and-flood-resistance`' \
    "primitive evidence is not assigned to surface handoff"
  run_token_negative "unknown-primitive-evidence" "semantics preserved + matching controls" \
    '`primitive:np_f274_unknown`, `scenario:tests/mpsc-control-contract.md#mc1--independent-capacities-bounded-control-prefix-before-data-fifo-and-flood-resistance`' \
    "unregistered primitive evidence"

  # Negative: an injected unguarded C export cannot be excused by valid dispositions.
  local inj_tree="$tmp/fi2-injected-tree"
  copy_isolated_tree "$inj_tree"
  printf '\nLEAN_EXPORT lean_object *np_f274_unregistered_export(void) { return lean_box(0); }\n' >>"$inj_tree/c/netuv.c" ||
    setup_error "cannot inject unguarded C export into isolated tree"
  local inj_disp="$tmp/fi2-injected.disposition.md"
  write_disposition_file "$inj_disp" \
    '| `c/netuv.c` | `raw-registry-withdraw` | `semantics preserved + matching controls` | `scenario:tests/native-registration-contract.md#nr2--distinct-raw-keys-remain-distinct` |' \
    '| `c/netuv.c` | `wake-waiter` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c1--wake-target-routes-to-the-recorded-owner-and-falls-back-exactly-once-on-refusal` |' \
    '| `c/netuv.c` | `owner-stop-close-drain` | `semantics preserved + matching controls` | `scenario:tests/stop-drain-contract.md#sd18--the-owner-stop-capability-arbitrates-one-settlement-per-registration` |' \
    '| `c/netuv.c` | `ownership` | `semantics preserved + matching controls` | `scenario:tests/lane-handoff-core-contract.md#c3--native-slot-publication-retains-and-marks-before-publication-moves-on-take-and-hands-back-owned-refusals` |' \
    '| `c/netuv.c` | `loop-ffi` | `semantics preserved + matching controls` | `scenario:tests/awaitable-contract.md#aa1--a-foreign-threads-serve-completes-a-parked-awaited-receive-on-the-carrier-thread` |'
  local inj_list="$tmp/fi2-injected.list"
  write_changed_list_file "$inj_list" c/netuv.c
  fi2_negative "injected-unregistered-c-export" "$inj_tree" "$inj_disp" "$inj_list" \
    "unregistered C export: np_f274_unregistered_export"

  # Setup controls: missing disposition file and malformed disposition table are exit 2.
  fi2_setup_control "missing-disposition-file" "$repo_root" "$tmp/fi2-no-such-disposition.md" "$handoff_list" \
    "disposition file is absent"
  local malformed_disp="$tmp/fi2-malformed.md"
  {
    printf '## Disposition table\n\n'
    printf '| Changed path | Surface | Disposition | Wrong |\n'
    printf '| --- | --- | --- | --- |\n'
  } >"$malformed_disp" || setup_error "cannot write malformed disposition table"
  fi2_setup_control "malformed-disposition-table" "$repo_root" "$malformed_disp" "$handoff_list" \
    "disposition table"

  printf 'fi2|role=summary|controls=%s|status=accepted|done=1\n' "$fi2_count"
}

# =====================================================================================================
# base — absence observation on an isolated base archive, with detector control and exposure check
# =====================================================================================================

scoped_literal_count() {
  local root="$1" literal="$2"
  { grep -rIF -- "$literal" "$root/docs" "$root/LeanIn" "$root/c" "$root/tests" "$root/lakefile.lean" 2>/dev/null || true; } |
    wc -l | tr -d ' '
}

scoped_regex_count() {
  local root="$1" regex="$2"
  { grep -rIE -- "$regex" "$root/docs" "$root/LeanIn" "$root/c" "$root/tests" "$root/lakefile.lean" 2>/dev/null || true; } |
    wc -l | tr -d ' '
}

file_present() {
  [ -e "$1" ] && printf '1' || printf '0'
}

model_obligation_count() {
  awk '
    /^inductive ObligationId where$/ { inblock = 1; next }
    inblock && /^deriving/ { exit }
    inblock && /^[[:space:]]*\|[[:space:]]*[A-Za-z_]/ { n++ }
    END { print n + 0 }
  ' "$1"
}

run_base() {
  local root="$base_root"
  if [ -z "$root" ]; then
    command -v git >/dev/null 2>&1 || setup_error "git is unavailable and no --base-root was supplied"
    command -v tar >/dev/null 2>&1 || setup_error "tar is unavailable and no --base-root was supplied"
    root="$tmp/base-archive"
    mkdir -p "$root" || setup_error "cannot create the isolated base archive directory"
    if ! git archive "$base_commit" 2>"$tmp/base-archive.err" | tar -x -C "$root"; then
      setup_error "could not extract the isolated base archive for $base_commit" "$(cat "$tmp/base-archive.err")"
    fi
  else
    case "$root" in
    /*) ;;
    *) setup_error "--base-root must be an absolute path: $root" ;;
    esac
    [ -d "$root" ] || setup_error "base archive directory is missing: $root"
  fi
  [ -d "$root/docs" ] || setup_error "base archive has no docs directory: $root"
  [ -d "$root/LeanIn" ] || setup_error "base archive has no LeanIn directory: $root"
  [ -d "$root/c" ] || setup_error "base archive has no c directory: $root"
  [ -d "$root/tests" ] || setup_error "base archive has no tests directory: $root"

  local md_present sh_present
  md_present="$(file_present "$root/tests/formal-impact-contract.md")"
  sh_present="$(file_present "$root/tests/formal-impact-contract.sh")"
  [ "$md_present" -eq 0 ] || setup_error "base archive contains tests/formal-impact-contract.md; it is not the absent base"
  [ "$sh_present" -eq 0 ] || setup_error "base archive contains tests/formal-impact-contract.sh; it is not the absent base"

  # Role 1: absence evidence on the file, heading and literal detectors.
  local composite_matches coverage_heading_matches registry_heading_matches
  local formal_name_matches fi1_matches fi2_matches disposition_heading_matches disposition_command_matches
  local roadmap_matches tree_matches spike_matches
  composite_matches="$(scoped_regex_count "$root" 'raw-registry-withdraw|wake-waiter|owner-stop-close-drain|loop-ffi')"
  coverage_heading_matches="$(scoped_regex_count "$root" '^#+ .*(Coverage map|Primitive registry)')"
  registry_heading_matches="$(scoped_regex_count "$root" '^#+ .*Primitive registry')"
  formal_name_matches="$(scoped_literal_count "$root" 'formal-impact-contract')"
  fi1_matches="$(scoped_literal_count "$root" 'FI1')"
  fi2_matches="$(scoped_literal_count "$root" 'FI2')"
  disposition_heading_matches="$(scoped_regex_count "$root" '^#+ .*Disposition table')"
  disposition_command_matches="$(scoped_literal_count "$root" 'dispose --changed')"
  roadmap_matches="$({ grep -IF -- 'formal-impact-contract' "$root/ROADMAP.md" 2>/dev/null || true; } | wc -l | tr -d ' ')"
  tree_matches="$({ grep -rIF -- 'formal-impact-contract' "$root" 2>/dev/null || true; } | wc -l | tr -d ' ')"
  spike_matches="$({ grep -IF -- 'formal-impact' "$root/docs/design/15-native-verification-spike.md" 2>/dev/null || true; } | wc -l | tr -d ' ')"

  local abs_pair
  for abs_pair in \
    "formalImpactMdPresent=$md_present" \
    "formalImpactShPresent=$sh_present" \
    "compositeSurfaceIdMatches=$composite_matches" \
    "coverageMapHeadingMatches=$coverage_heading_matches" \
    "primitiveRegistryHeadingMatches=$registry_heading_matches" \
    "formalImpactContractNameMatches=$formal_name_matches" \
    "fi1ModeMatches=$fi1_matches" \
    "fi2ModeMatches=$fi2_matches" \
    "dispositionTableHeadingMatches=$disposition_heading_matches" \
    "dispositionCommandMatches=$disposition_command_matches"; do
    if [ "${abs_pair#*=}" -ne 0 ]; then
      setup_error "base absence detector did not find zero: ${abs_pair} ($root)"
    fi
  done
  printf 'formal-impact-contract|role=absence-evidence|baseRoot=%s|baseCommit=%s|formalImpactMdPresent=%s|formalImpactShPresent=%s|compositeSurfaceIdMatches=%s|coverageMapHeadingMatches=%s|primitiveRegistryHeadingMatches=%s|formalImpactContractNameMatches=%s|fi1ModeMatches=%s|fi2ModeMatches=%s|dispositionTableHeadingMatches=%s|dispositionCommandMatches=%s|roadmapFixtureNameMatches=%s|treeFixtureNameMatches=%s|spikeFormalImpactMentions=%s|done=1\n' \
    "$root" "$base_commit" "$md_present" "$sh_present" "$composite_matches" \
    "$coverage_heading_matches" "$registry_heading_matches" "$formal_name_matches" \
    "$fi1_matches" "$fi2_matches" "$disposition_heading_matches" "$disposition_command_matches" \
    "$roadmap_matches" "$tree_matches" "$spike_matches"

  # Role 2: detector-validity control on the same file, export, extern, obligation and heading detectors.
  [ -f "$root/tests/lower-layer-contract.md" ] ||
    setup_error "base detector-validity control lacks tests/lower-layer-contract.md"
  [ -f "$root/tests/lower-layer-contract.sh" ] ||
    setup_error "base detector-validity control lacks tests/lower-layer-contract.sh"
  [ -f "$root/$base_model_rel" ] || setup_error "base detector-validity control lacks $base_model_rel"
  local lower_md lower_sh lower_model_mentions netuv_exports sync_externs obligations c1_heading
  lower_md="$(file_present "$root/tests/lower-layer-contract.md")"
  lower_sh="$(file_present "$root/tests/lower-layer-contract.sh")"
  lower_model_mentions="$({ grep -Ec 'ObligationId|obligationRegister' "$root/tests/lower-layer-contract.md" || true; } | tr -d ' ')"
  netuv_exports="$({ grep -c 'LEAN_EXPORT' "$root/c/netuv.c" || true; } | tr -d ' ')"
  sync_externs="$({ grep -c '@\[extern' "$root/LeanIn/Task/Sync.lean" || true; } | tr -d ' ')"
  obligations="$(model_obligation_count "$root/$base_model_rel")"
  c1_heading="$({ grep -c '^### C1 ' "$root/tests/lane-handoff-core-contract.md" || true; } | tr -d ' ')"
  [ "$lower_md" -eq 1 ] && [ "$lower_sh" -eq 1 ] || setup_error "file-presence control did not resolve base lower-layer fixture files"
  [ "$lower_model_mentions" -gt 0 ] || setup_error "obligation mention control did not resolve base lower-layer contract page"
  [ "$netuv_exports" -gt 0 ] || setup_error "C export detector did not resolve LEAN_EXPORT in base c/netuv.c"
  [ "$sync_externs" -gt 0 ] || setup_error "Lean extern detector did not resolve @[extern in base LeanIn/Task/Sync.lean"
  [ "$obligations" -eq 8 ] || setup_error "base obligation count=$obligations, expected 8"
  [ "$c1_heading" -gt 0 ] || setup_error "heading detector did not resolve ### C1 in base lane-handoff-core-contract.md"
  printf 'formal-impact-contract|role=detector-validity-control|baseRoot=%s|lowerLayerMdPresent=%s|lowerLayerShPresent=%s|lowerLayerModelRegisterMentions=%s|netuvLeanExportMatches=%s|syncExternMatches=%s|obligationIdConstructors=%s|laneHandoffC1HeadingMatches=%s|done=1\n' \
    "$root" "$lower_md" "$lower_sh" "$lower_model_mentions" "$netuv_exports" \
    "$sync_externs" "$obligations" "$c1_heading"

  # Role 3: equivalent exposure under another name.
  local native_sync_present lane_handoff_present runtime_model_present
  local obligation_register_matches primitive_table_header_matches
  native_sync_present="$(file_present "$root/tests/native-sync-contract.md")"
  lane_handoff_present="$(file_present "$root/tests/lane-handoff-core-contract.md")"
  runtime_model_present="$(file_present "$root/$base_model_rel")"
  obligation_register_matches="$({ grep -c 'obligationRegister' "$root/$base_model_rel" || true; } | tr -d ' ')"
  primitive_table_header_matches="$(scoped_literal_count "$root" '| Primitive | C source |')"
  [ "$native_sync_present" -eq 1 ] && [ "$lane_handoff_present" -eq 1 ] && [ "$runtime_model_present" -eq 1 ] ||
    setup_error "equivalent-exposure check did not resolve base native contract pages and model"
  [ "$lower_model_mentions" -gt 0 ] && [ "$obligations" -eq 8 ] && [ "$obligation_register_matches" -gt 0 ] ||
    setup_error "equivalent-exposure check did not resolve base model obligation register"
  [ "$composite_matches" -eq 0 ] && [ "$coverage_heading_matches" -eq 0 ] &&
    [ "$registry_heading_matches" -eq 0 ] && [ "$primitive_table_header_matches" -eq 0 ] &&
    [ "$md_present" -eq 0 ] && [ "$sh_present" -eq 0 ] &&
    [ "$fi2_matches" -eq 0 ] && [ "$disposition_heading_matches" -eq 0 ] &&
    [ "$disposition_command_matches" -eq 0 ] ||
    setup_error "base archive exposes an equivalent formal-impact map under another name"
  printf 'formal-impact-contract|role=equivalent-exposure|baseRoot=%s|lowerLayerContractPresent=%s|lowerLayerModelRegisterMentions=%s|nativeSyncContractPresent=%s|laneHandoffContractPresent=%s|runtimeContractModelPresent=%s|obligationIdConstructors=%s|obligationRegisterMatches=%s|compositeSurfaceIdMatches=%s|coverageMapHeadingMatches=%s|primitiveRegistryHeadingMatches=%s|primitiveRegistryTableHeaderMatches=%s|formalImpactMdPresent=%s|formalImpactShPresent=%s|fi2ModeMatches=%s|dispositionTableHeadingMatches=%s|equivalentExposure=absent|equivalentUnderAnotherName=none|done=1\n' \
    "$root" "$lower_md" "$lower_model_mentions" "$native_sync_present" "$lane_handoff_present" \
    "$runtime_model_present" "$obligations" "$obligation_register_matches" "$composite_matches" \
    "$coverage_heading_matches" "$registry_heading_matches" "$primitive_table_header_matches" \
    "$md_present" "$sh_present" "$fi2_matches" "$disposition_heading_matches"
  printf 'formal-impact-contract: base absence observation complete (not a scenario red)\n'
  exit 3
}

case "$scenario" in
FI1) run_fi1 ;;
FI2) run_fi2 ;;
dispose) run_dispose ;;
base) run_base ;;
esac

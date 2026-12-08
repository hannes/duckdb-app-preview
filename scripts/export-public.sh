#!/usr/bin/env bash
# Copies the public part of this repository into an empty folder and checks the copy.
#
#   scripts/export-public.sh <target-dir>
#
# What is copied: the files of the commit that is checked out (HEAD; changes that are not
# committed are not in it), without the paths in EXCLUDED below. Nothing is published by
# this script; it only writes into <target-dir>.
#
# What is checked afterwards, in the copy: that none of the excluded paths is there, that
# LICENSE and README.md are, and that no line of any text file contains one of the words
# that must not be published, nor two lines that follow each other where a line break parts
# such words. A line that fails is printed as file:line and the script ends
# with status 1. A capital "Computer" in the middle of a sentence is printed as a warning,
# for a person to judge; it does not fail the check.
#
# This file is part of what is copied and names the words it looks for, so it would fail its
# own check: it is the one file the check does not read. (Some of the words are put together
# from halves below, so that a search of the repository for them finds nothing here either.)
set -euo pipefail

usage() { echo "usage: scripts/export-public.sh <target-dir>" >&2; exit 2; }
[ $# -eq 1 ] || usage
TARGET="$1"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SELF="scripts/export-public.sh"

# What stays private. Paths from the root of the repository; a folder stands for all of it.
EXCLUDED=(
  "eval"       # the evaluation material of Ask: question sets, references, runs
  "STATE.md"   # notes on the state of the work
)

mkdir -p "$TARGET"
if [ -n "$(ls -A "$TARGET")" ]; then
  echo "export-public: $TARGET is not empty" >&2
  exit 2
fi
TARGET="$(cd "$TARGET" && pwd)"

pathspec=(".")
for path in "${EXCLUDED[@]}"; do pathspec+=(":(exclude)$path"); done
git -C "$ROOT" archive --format=tar HEAD -- "${pathspec[@]}" | tar -x -C "$TARGET"
echo "export-public: $(git -C "$ROOT" rev-parse --short HEAD) -> $TARGET ($(find "$TARGET" -type f | wc -l | tr -d ' ') files)"

status=0
for path in "${EXCLUDED[@]}"; do
  if [ -e "$TARGET/$path" ]; then echo "FAIL: $path is in the export"; status=1; fi
done
for path in LICENSE README.md; do
  if [ ! -f "$TARGET/$path" ]; then echo "FAIL: $path is missing"; status=1; fi
done

# The words. Compared without regard to case, after what is allowed has been taken out of
# the line:
#   - the public repository's name, the one place the first word below may stand;
#   - a home folder of a made-up person in a test or an example (/Users/someone, ...);
#   - "Amazon S3", the name of the storage service DuckDB reads.
if ! (cd "$TARGET" && SELF="$SELF" perl -e '
  use strict; use warnings;
  my @words = ("duck" . "chat", "key" . "note", "riv" . "-data", "/Users/", ".claude", "hannes", "amazon",
               "computer-ask", "ComputerAsk", "COMPUTER_", "Computer.app", "computer-eval", "computer-gpu",
               "the owner", "held-out", "held out", "eval/ask",
               "enter" . "prise", "pic" . "ard", "ri" . "ker", "star" . "fleet");
  my $words = join("|", map { quotemeta } @words);
  my $people = join("|", "someone-with-a-long-name", "someoneelse", "someone", "mock", "me", "xy", "x", "o\x27(?:\\\\+\x27\x27)?brien");
  my ($failures, $warnings) = (0, 0);
  my @files = split(/\0/, `find . -type f -print0`);
  for my $file (sort @files) {
    (my $name = $file) =~ s{^\./}{};
    next if $name eq $ENV{SELF};
    if ($name =~ /($words)/i) { print "FAIL: $name: the name of the file contains \"$1\"\n"; $failures++; }
    next unless -T $file;
    open(my $in, "<", $file) or die "$file: $!";
    my $tail = "";
    while (my $line = <$in>) {
      chomp $line;
      my $rest = $line;
      $rest =~ s{hannes/duckdb-app-preview}{}g;
      $rest =~ s{/Users/(?:$people)(?![A-Za-z0-9_-])}{}g;
      $rest =~ s{Amazon S3}{}g;
      if ($rest =~ /($words)/i) {
        print "FAIL: $name:$.: \"$1\": $line\n"; $failures++;
      } else {
        # Words that a line break parts (a wrapped comment or paragraph): the end of the line before and the
        # beginning of this one, without what begins a comment or an item, as one piece of text.
        (my $head = substr($rest, 0, 60)) =~ s{^[\s/#*>|-]+}{};
        my $joined = $tail =~ /-$/ ? $tail . $head : $tail . " " . $head;
        if ($tail ne "" && $joined =~ /($words)/i) {
          print "FAIL: $name:$.: \"$1\" over the line break before: $line\n"; $failures++;
        }
      }
      ($tail = length($rest) > 60 ? substr($rest, -60) : $rest) =~ s{\s+$}{};
      while ($rest =~ /\bComputer\b/g) {
        my $before = substr($rest, 0, $-[0]);
        $before =~ s{^[\s/#*>|"\x27(\[`-]+}{};          # what begins a comment, a quotation or an item of a list
        next if $before eq "" || $before =~ /[.!?:]["\x27)\]]?\s+["\x27(\[`]?$/;
        print "WARNING: $name:$.: \"Computer\" inside a sentence: $line\n"; $warnings++;
      }
    }
    close($in);
  }
  print "export-public: $failures failing, $warnings to look at\n";
  exit($failures ? 1 : 0);
'); then status=1; fi

if [ "$status" -ne 0 ]; then
  echo "export-public: the check FAILED; do not publish $TARGET" >&2
  exit 1
fi
echo "export-public: the check passed"

#!/usr/bin/env bash
set -euo pipefail
awk '
  /^[[:space:]]*(- +)?uses:[[:space:]]/ {
    sub(/^.*uses:[[:space:]]+/, "")
    sub(/[[:space:]].*$/, "")
    if ($0 !~ /^\.\// && ($0 !~ /@[0-9a-f]+$/ || length($0) - index($0, "@") != 40)) {
      print FILENAME ":" FNR ": unpinned action " $0
      bad = 1
    }
  }
  END { exit bad }
' .github/workflows/*.yml .github/actions/*/action.yml

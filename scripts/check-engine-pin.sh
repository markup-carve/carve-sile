#!/bin/sh
# Local checks validate the exact npm pin. Scheduled drift checks also
# compare it with npm's latest release and exit 3 on a mismatch.
set -eu

mode=${1:-all}
case "$mode" in
  all|local|drift) ;;
  *) echo "usage: $0 [local|drift]" >&2; exit 2 ;;
esac

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
package="@markup-carve/carve"
pinned=$(awk -v prefix="$package@" '
  /^RUN npm install .*--prefix \/opt\/carve / {
    for (i = 1; i <= NF; i++) {
      if (index($i, prefix) == 1) {
        count++
        version = substr($i, length(prefix) + 1)
      }
    }
  }
  END { if (count == 1) print version }
' "$repo_dir/Dockerfile")

if ! printf '%s\n' "$pinned" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'; then
  echo "FAIL: expected an exact $package@major.minor.patch install in Dockerfile."
  exit 1
fi

echo "engine pin (Dockerfile): $package@$pinned"
if [ "$mode" = local ]; then
  exit 0
fi

latest=$(npm view "$package@latest" version --json=false) || exit 1
if [ -z "$latest" ]; then
  echo "FAIL: could not read the latest release of $package from npm."
  exit 1
fi

if [ "$pinned" = "$latest" ]; then
  echo "OK: the engine pin matches the latest npm release."
  exit 0
fi

echo "DRIFT: npm latest is $package@$latest."
if [ "$mode" = drift ]; then exit 3; fi
exit 1

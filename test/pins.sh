#!/bin/sh
# scripts/check-upstream-pins.sh must tell a failed lookup from a missing
# rockspec. A stand-in curl gives the answers, so this needs no network.
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
rockspec=$(sed -n 's|.*rockspecs/\(resilient\.sile-[0-9.]*-1\.rockspec\).*|\1|p' "$repo_dir/Dockerfile")
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT INT TERM
failed=0

expect () { # name, exit status, text of the output, curl body
  printf '#!/bin/sh\n%s\n' "$4" > "$work_dir/curl"
  chmod +x "$work_dir/curl"
  code=0
  PATH="$work_dir:$PATH" "$repo_dir/scripts/check-upstream-pins.sh" local > "$work_dir/log" 2>&1 || code=$?
  if [ "$code" -ne "$2" ] || ! grep -qF "$3" "$work_dir/log"; then
    echo "FAIL: $1 (exit $code)"
    cat "$work_dir/log"
    failed=1
  fi
}

expect "a failed request" 1 "the GitHub API request for rockspecs/ failed" 'exit 6'
expect "an answer that is not JSON" 1 "the GitHub API gave no file list for rockspecs/" 'echo "<html>"'
expect "an error document" 1 "the GitHub API gave no file list for rockspecs/" "echo '{\"message\": \"x\"}'"
expect "an empty object" 1 "the GitHub API gave no file list for rockspecs/" "echo '{}'"
expect "a missing rockspec" 1 "is not in rockspecs/ at the pinned revision" "echo '[]'"
expect "an existing rockspec" 0 "exists at the pinned revision" "echo '[{\"name\": \"$rockspec\"}]'"

test "$failed" -eq 0 || exit 1
echo "PASS: the pin check tells a failed lookup from a missing rockspec"

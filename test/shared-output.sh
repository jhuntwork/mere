#!/bin/sh
# mere adds to a file that other commands write to as well, and does not
# overwrite what they wrote. Usage: shared-output.sh <mere binary>
set -eu

mere=$1
dir=$(mktemp -d)

# On any failure, show the file: a command that failed wrote its error there.
exec 3>&2
finish() {
    status=$?
    if [ "$status" -ne 0 ] && [ -f "$dir/shared" ]; then
        echo "error: shared-output.sh failed; the shared file has:" >&3
        cat "$dir/shared" >&3
    fi
    rm -rf "$dir"
}
trap finish EXIT

version=$("$mere" --version)

{
    echo "before"
    "$mere" --version
    "$mere" --help
    echo "between"
    "$mere" help profile
    "$mere" --root "$dir" profile list
    # A usage error, on stderr, which shares the file.
    "$mere" --root "$dir" frobnicate || true
    echo "after"
} > "$dir/shared" 2>&1

fail() {
    echo "error: $1" >&2
    exit 1
}

[ "$(sed -n 1p "$dir/shared")" = "before" ] || fail "the first line was overwritten"
[ "$(sed -n 2p "$dir/shared")" = "$version" ] || fail "the version is not on the second line"
grep -q "^Usage: mere <subcommand>" "$dir/shared" || fail "the help is missing"
grep -q "^between$" "$dir/shared" || fail "the line after the help was overwritten"
grep -q "^Usage: mere profile" "$dir/shared" || fail "the command's help is missing"
grep -q "No profiles found" "$dir/shared" || fail "the result is missing"
grep -q "unknown command 'frobnicate'" "$dir/shared" || fail "the error is missing"
[ "$(tail -n 1 "$dir/shared")" = "after" ] || fail "the last line is not last"

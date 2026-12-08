#!/bin/sh
# Promote exactly the architecture images smoke-tested by the current run.
set -eu
[ "$#" -eq 2 ]
version=$1
run_id=$2
: "${GITHUB_REPOSITORY:?Missing GitHub repository}"
work=$(mktemp -d)
trap 'rm -rf "$work"' 0

manifest() {
    docker buildx imagetools inspect --format '{{json .Manifest}}' "$1"
}

digest() {
    manifest "$1" | jq -er '.digest | select(test("^sha256:[0-9a-f]{64}$"))'
}

platform_digests() {
    jq -ce '[.manifests[] | select(.platform.os == "linux") |
        [.platform.architecture, .digest]] | sort'
}

for image in base ci; do
    repo="docker.io/mere/$image"
    tagged="$repo:v$version"
    amd64=$(digest "$repo:staging-$run_id-amd64")
    arm64=$(digest "$repo:staging-$run_id-arm64")
    expected=$(jq -cn --arg amd64 "$amd64" --arg arm64 "$arm64" \
        '[["amd64", $amd64], ["arm64", $arm64]]')

    if manifest "$tagged" > "$work/manifest.json" 2> "$work/error"; then
        printf 'Checking existing %s (will not overwrite)\n' "$tagged"
    elif grep -Eqi 'not found|manifest unknown' "$work/error"; then
        docker buildx imagetools create --tag "$tagged" "$repo@$amd64" "$repo@$arm64"
        manifest "$tagged" > "$work/manifest.json"
    else
        cat "$work/error" >&2
        exit 1
    fi
    actual=$(platform_digests < "$work/manifest.json")
    if [ "$actual" != "$expected" ]; then
        printf 'Version tag %s does not match the tested images; refusing to replace it\n' "$tagged" >&2
        exit 1
    fi
    # Save exact digests so promotion does not re-resolve a mutable tag.
    jq -er '.digest | select(test("^sha256:[0-9a-f]{64}$"))' "$work/manifest.json" > "$work/$image"
done

latest=$(gh release view --repo "$GITHUB_REPOSITORY" --json tagName --jq .tagName)
if [ "$latest" != "v$version" ]; then
    printf 'Published v%s; leave latest unchanged because GitHub latest is %s\n' "$version" "$latest"
    exit 0
fi
for image in base ci; do
    repo="docker.io/mere/$image"
    read -r index < "$work/$image"
    docker buildx imagetools create --tag "$repo:latest" "$repo@$index"
    [ "$(digest "$repo:latest")" = "$index" ]
done

#!/bin/bash
# Xcode's MacRelayTools target builds the two Linux packages and universal helper.
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin:$PATH"
export CGO_ENABLED=0 GOWORK=off COPYFILE_DISABLE=1
repo_dir=$(cd "$(dirname "$0")/../.." && pwd)
output_dir="${1:-$repo_dir/Artifacts/MacRelay}"
mkdir -p "$output_dir"
output_dir=$(cd "$output_dir" && pwd)
cd "$repo_dir/Support/Tools/MacRelay"
if ! command -v go >/dev/null; then echo 'error: Go is required to build MacRelayTools.' >&2; exit 1; fi
build_flags=(-trimpath -mod=readonly -buildvcs=false -ldflags='-s -w -buildid=')
stage=$(mktemp -d "$output_dir/stage.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
for arch in arm64 amd64; do
    GOOS=darwin GOARCH="$arch" go build "${build_flags[@]}" -o "$stage/bridge-$arch" ./cmd/bridge
    GOOS=linux GOARCH="$arch" go build "${build_flags[@]}" -o "$stage/inchspace-relay" ./cmd/relay
    cp install.sh "$stage/"
    (
        cd "$stage"
        chmod 755 inchspace-relay install.sh
        name="inchspace-relay-linux-$arch.tar.gz"
        shasum -a 256 inchspace-relay install.sh > SHA256SUMS
        TZ=UTC touch -t 200001010000.00 inchspace-relay install.sh SHA256SUMS
        tar --uid 0 --gid 0 --uname root --gname root -czf "$name" inchspace-relay install.sh SHA256SUMS
        shasum -a 256 "$name" > "$name.sha256"
    )
done
lipo -create "$stage/bridge-arm64" "$stage/bridge-amd64" -output "$stage/inchspace-bridge"
codesign --force --options runtime --timestamp=none --sign - --identifier vip.lylab.inchspace.bridge "$stage/inchspace-bridge"
cp install.sh "$stage/inchspace-relay-admin.sh"
# Include third-party notices for both binaries in the app.
(
    go list -mod=readonly -deps -f '{{with .Module}}{{.Path}} {{.Dir}}{{end}}' ./cmd/... | sort -u | while read -r name directory; do
        for license in LICENSE LICENSE.md LICENSE.txt; do
            if [[ -f "$directory/$license" ]]; then
                printf '\n%s\n\n' "$name"
                cat "$directory/$license"
                break
            fi
        done
    done
    goroot=$(go env GOROOT)
    if [[ -f "$goroot/LICENSE" ]]; then cat "$goroot/LICENSE"; else cat "$goroot/../LICENSE"; fi
) > "$stage/inchspace-relay-licenses.txt"
for file in "$stage"/inchspace-bridge "$stage"/inchspace-relay-*; do
    dest="$output_dir/$(basename "$file")"
    if ! cmp -s "$file" "$dest"; then mv -f "$file" "$dest"; fi
done

#!/bin/zsh
set -eu
repo_dir="$(cd "$(dirname "$0")/../.." && pwd)"
stage_dir="$(mktemp -d /tmp/inchspace-sync-watch.XXXXXX)"
trap 'rm -rf "$stage_dir"' EXIT
mkdir -p "$repo_dir/inchspace/FileSync/Downloads"
cd "$repo_dir/Support/Tools/SyncWatcher"
export GOCACHE="${GOCACHE:-/tmp/inchspace-sync-go-cache}"
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w -buildid=' -o "$stage_dir/inchspace-sync-watch" .
cp README.md install.sh "$stage_dir/"
cd "$stage_dir"
shasum -a 256 inchspace-sync-watch README.md install.sh > SHA256SUMS
COPYFILE_DISABLE=1 tar -czf "$repo_dir/inchspace/FileSync/Downloads/inchspace-sync-watch-linux-amd64.tar.gz" inchspace-sync-watch README.md install.sh SHA256SUMS
printf 'Built Linux AMD64 watcher package.\n'

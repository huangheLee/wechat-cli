#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
target="${1:-$HOME/wechat-langbot-docker}"
[[ -f "$target/mac_host.py" ]] || { echo "Missing mac_host.py in $target" >&2; exit 1; }
branch=$(git symbolic-ref --short HEAD)
expected="macOS-$(sw_vers -productVersion)+WeChat-$(defaults read /Applications/WeChat.app/Contents/Info CFBundleShortVersionString)"
[[ "$branch" == "$expected" ]] || { echo "Expected $expected, found $branch" >&2; exit 1; }
git diff --quiet HEAD -- Sources/main.swift || { echo "Commit source changes first" >&2; exit 1; }
tmp=$(mktemp -d "$PWD/.deploy.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
swiftc Sources/main.swift -o "$tmp/wechat"
"$tmp/wechat" --help >/dev/null
mv -f "$tmp/wechat" ./wechat
ln -sfn "$PWD/wechat" "$target/wechat"
ln -sfn "$PWD/Bridge/monitor.py" "$target/monitor.py"
ln -sfn "$PWD/Bridge/start.command" "$target/启动桥接.command"
echo "Deployed $branch $(git rev-parse --short HEAD)"

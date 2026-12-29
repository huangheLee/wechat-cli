#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [[ ! -f langbot-ready.sh ]]; then cd "$HOME/wechat-langbot-docker"; fi
export PATH="/usr/local/bin:/opt/homebrew/bin:/Applications/Docker.app/Contents/Resources/bin:$PATH"
bash langbot-ready.sh
exec python3 -Bu monitor.py --live

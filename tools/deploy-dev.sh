#!/usr/bin/env bash
# Copies src/Waveform into the Lyrion Plugins folder on .202 (no sudo).
# The folder is made once: sudo install -d -o audio -g nogroup -m 755 /var/lib/squeezeboxserver/Plugins/Waveform
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST=/var/lib/squeezeboxserver/Plugins/Waveform
SSH=(ssh -o BatchMode=yes -o HostName=192.168.1.202 -o User=audio lyrion)
"${SSH[@]}" "test -w '$DEST' || { echo 'once: sudo install -d -o audio -g nogroup -m 755 $DEST' >&2; exit 1; }; rm -rf '$DEST'/*"
tar -C "$ROOT/src/Waveform" -cf - . | "${SSH[@]}" "tar -C '$DEST' -xf - && chmod -R a+rX '$DEST'"
echo "deploy ok: $DEST"

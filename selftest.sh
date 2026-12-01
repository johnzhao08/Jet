#!/bin/sh
# Syncs two simulated devices through a loopback HTTP server. Pass --https to also test a public HTTPS clone.
set -e
BIN=$("$(dirname "$0")/Dev/build.sh")
exec "$BIN/jet-selftest" "$@"

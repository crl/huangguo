#!/bin/bash
# Run from any directory; requires macOS, Xcode command-line tools and Python 3.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/huangguo-tests.XXXXXXXX")"
SERVER_PID=""
cleanup() {
  if [[ -n "$SERVER_PID" ]]; then kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
swiftc -swift-version 5 -parse-as-library "$ROOT"/Huangguo/Models/*.swift "$ROOT"/Huangguo/Services/*.swift "$ROOT/Tests/Download/DownloadTests.swift" -o "$TMP/download-tests"
python3 -I "$ROOT/Tests/Download/server.py" > "$TMP/port" 2> "$TMP/server.log" &
SERVER_PID=$!
for _ in {1..100}; do
  [[ -s "$TMP/port" ]] && break
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then printf 'Fixture server failed to start\n' >&2; exit 1; fi
  sleep 0.05
done
if [[ ! -s "$TMP/port" ]]; then printf 'Fixture server did not start\n' >&2; exit 1; fi
"$TMP/download-tests" "$(<"$TMP/port")"

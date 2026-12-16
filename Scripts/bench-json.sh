#!/bin/sh
# Times Hop's JSON parser on the files given:
#   Scripts/bench-json.sh big.json [more.json …] [--compare]
# --compare also times Foundation's JSONSerialization and JavaScriptCore's
# JSON.parse on the same files.
set -eu
cd "$(dirname "$0")/.."
out="${TMPDIR:-/tmp}/hop-bench-json"
swiftc -O -wmo -package-name HopJSON -o "$out" Sources/HopJSON/JSONDocument.swift Sources/HopJSON/JSONFolding.swift Scripts/bench-json/main.swift
exec "$out" "$@"

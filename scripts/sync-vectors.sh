#!/usr/bin/env sh
# Copies the API's test vectors into spec/ and says whether they changed. Needs the API checked out beside this repository.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
source="${API_DIR:-$root/../api}/resources/experiments/test-vectors.json"
target="$root/spec/test-vectors/experiments.json"

if [ ! -f "$source" ]; then
  echo "No API vectors at $source (set API_DIR to the API's checkout)." >&2
  exit 1
fi
if cmp -s "$source" "$target"; then
  echo "The vectors are the API's already."
else
  cp "$source" "$target"
  echo "Copied the API's vectors: run every SDK's tests, and fix the SDKs, not the vectors."
fi

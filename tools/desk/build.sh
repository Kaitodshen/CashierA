#!/usr/bin/env bash
# Build an offline copy of the UI. Supabase is configured on the PC.
set -euo pipefail
cd "$(dirname "$0")"
desk=$PWD
out="${1:-$desk/CashierA-Desk.exe}"
(
  cd ../../app
  flutter pub get --enforce-lockfile
  flutter build web --release --no-web-resources-cdn --no-pub --no-wasm-dry-run
)
# Do not include old web bundles or unrelated local files from ui/.
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
mkdir -p "$stage/ui"
cp ./*.go go.mod "$stage/"
cp ui/desk.html "$stage/ui/"
cp -R ../../app/build/web "$stage/ui/"
(
  cd "$stage"
  go test ./...
  GOOS=windows GOARCH=amd64 go build -trimpath -ldflags="-H windowsgui -s -w" -o CashierA-Desk.exe .
)
cp "$stage/CashierA-Desk.exe" "$out"

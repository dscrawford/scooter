#!/usr/bin/env bash
# Runs every model config and checks TLC's outcome against expect.txt.
set -euo pipefail
export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:--Xmx1500m}"
cd "$(dirname "$0")/.."
status=0
for dir in */; do
  [ -f "$dir/expect.txt" ] || continue
  first=$(cd "$dir" && ls *.tla | head -1)
  while read -r cfg want; do
    case "$cfg" in ''|'#'*) continue ;; esac
    # A dir with several specs prefixes each config with its spec.
    spec=$first
    [ -f "$dir${cfg%%_*}.tla" ] && spec="${cfg%%_*}.tla"
    meta=$(mktemp -d)
    out=$(cd "$dir" && tlc -workers "${TLC_WORKERS:-2}" -metadir "$meta" -config "$cfg.cfg" "$spec" 2>&1 || true)
    rm -rf "$meta"
    if [ "$want" = pass ]; then pat='No error has been found'; else pat="Invariant $want is violated"; fi
    if grep -q "$pat" <<<"$out"; then
      echo "ok   $dir$cfg ($want)"
    else
      echo "FAIL $dir$cfg: wanted $want"; tail -40 <<<"$out"; status=1
    fi
  done < "$dir/expect.txt"
done
exit $status

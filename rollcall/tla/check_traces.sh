#!/usr/bin/env bash
# Checks each trace in tla/traces/ against the model with TLC.
# Usage: tla/check_traces.sh [scenario ...]
# With no argument, the script checks every trace. The traces come from
# `mix test test/rollcall/replay_test.exs --only replay`. See REPLAY.md.
set -u

tla_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
jar="$(mise where github:tlaplus/tlaplus)/tla2tools.jar"
status=0
checked=0

for trace_dir in "$tla_dir"/traces/*/; do
  [ -d "$trace_dir" ] || continue
  name="$(basename "$trace_dir")"
  if [ "$#" -gt 0 ] && ! printf '%s\n' "$@" | grep -qx "$name"; then continue; fi
  echo "== $name"
  checked=$((checked + 1))
  java -Djava.io.tmpdir="${TMPDIR:-/tmp}" -DTLA-Library="$trace_dir" -XX:+UseParallelGC -cp "$jar" tlc2.TLC \
    -workers auto -metadir "$trace_dir/states" -config "$tla_dir/PresenceReplay.cfg" "$tla_dir/PresenceReplay.tla" || status=1
done

if [ "$checked" -eq 0 ]; then
  echo "No trace to check. Run the replay tests first." >&2
  exit 1
fi

exit "$status"

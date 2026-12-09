#!/usr/bin/env bash
#
# Runs the presence scale test of dev/bench/presence_scale.exs. The arguments are the settings, such
# as `--tenants 100 --entries 1000 --changes-per-s 10`. The header of presence_scale.exs lists them
# and explains the figures. Start the realtime database first: `mise run db-start`.
#
# The script writes the results to _build/presence_scale/latest.json, or to the file of `--out`. The
# report goes next to the results, with the extension .html. The script changes to the repo root, so
# a relative path resolves from the repo root and not from the current directory.
set -euo pipefail

cd "$(dirname "$0")/../.."

mkdir -p _build/presence_scale

# `--hidden` keeps the coordinator out of the cluster, so it receives no presence traffic.
exec elixir --hidden --name scale@127.0.0.1 --cookie cookie -S mix run --no-start dev/bench/presence_scale.exs \
  ${@+"$@"}

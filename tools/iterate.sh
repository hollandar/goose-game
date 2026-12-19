#!/bin/sh
# The fast iteration loop (M5-T10, ADR-08): rebuild + run in one
# command, with the wall time reported so the cost stays visible.
#
# `goose run` transpiles the whole program and compiles with TinyCC
# in-process — measured FASTER than a full `goose build` (gcc) at
# every program size (ADR-08 F5): 0.73 s for examples/05_game,
# 1.57 s for examples/01_scene end to end. Iteration target: < 2 s.
#
# Usage (from the repo root):
#   tools/iterate.sh examples/05_game/game.goose
#   tools/iterate.sh examples/01_scene/game.goose -- --scene=path
#
# A new machine pays the one-time native build first (~2 min, the
# vendored deps under ~/.goose/build — ADR-08 F5); every run after
# that is sub-2s.
set -e
if [ $# -lt 1 ]; then
    echo "usage: $0 <game.goose> [-- program args...]" >&2
    exit 2
fi
start=$(date +%s%N)
goose run "$@"
end=$(date +%s%N)
echo "iterate: $(( (end - start) / 1000000 )) ms"

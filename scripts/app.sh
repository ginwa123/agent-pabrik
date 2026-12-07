#!/bin/sh
# One command for the pair: build both, run the backend in the background, put the window in front of it,
# and take the server down when the window closes. Every default stays with the binaries (port 8791,
# `scripted` provider, `./.agent-pabrik`) so this script never has an opinion of its own to drift from them.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

zig build
zig build ui

./zig-out/bin/agent-pabrik serve &
server=$!
# The window closes on its own; the server is the half that would otherwise outlive it.
trap 'kill "$server" 2>/dev/null || true' EXIT INT TERM

# Ready means /health answered, so the window's first read is never a connection refused.
port=${AGENT_PABRIK_PORT:-8791}
spent=0
while [ "$spent" -lt 100 ]; do
    if ! kill -0 "$server" 2>/dev/null; then
        echo "the server stopped before it could answer — see what it printed above" >&2
        exit 1
    fi
    if curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1; then break; fi
    spent=$((spent + 1))
    sleep 0.1
done

if [ "$port" = "8791" ]; then
    ./zig-out/bin/agent-pabrik-ui "$@"
else
    ./zig-out/bin/agent-pabrik-ui --base-url "http://127.0.0.1:$port" "$@"
fi

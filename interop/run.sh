#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  v1) agent=agent_v1.py; client=interop_v1 ;;
  v0_3) agent=agent_v0_3.py; client=interop_v0_3 ;;
  *) echo 'Usage: bash interop/run.sh v1|v0_3' >&2; exit 2 ;;
esac

python_bin=${PYTHON:-python3}
port=$("$python_bin" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
url="http://127.0.0.1:$port"
log=$(mktemp)
"$python_bin" "interop/$agent" "$port" >"$log" 2>&1 &
agent_pid=$!
cleanup() {
  kill "$agent_pid" 2>/dev/null || true
  wait "$agent_pid" 2>/dev/null || true
  rm -f "$log"
}
trap cleanup EXIT
for _ in $(seq 1 60); do
  if ! kill -0 "$agent_pid" 2>/dev/null; then
    cat "$log" >&2
    exit 1
  fi
  if curl --silent --fail --max-time 1 "$url/.well-known/agent-card.json" >/dev/null; then
    if ! dune exec "interop/$client.exe" -- "$url"; then
      cat "$log" >&2
      exit 1
    fi
    exit 0
  fi
  sleep 0.5
done
cat "$log" >&2
echo 'Agent did not become ready' >&2
exit 1

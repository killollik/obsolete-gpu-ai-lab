#!/usr/bin/env bash
# Measure concurrency scaling on an OpenAI-compatible endpoint.
# Fires N identical requests simultaneously and reports each latency.
#
#   LLAMA_HOST   default http://127.0.0.1:8080
#   MODEL        model alias (required)
#   API_KEY_FILE optional
#   MAX_N        highest concurrency to test (default 4)
#
# NOTE: the server's --parallel setting caps real concurrency. To reproduce a
# scaling curve, restart the server at each --parallel value and re-run with
# the matching N. Requests beyond the slot count queue instead of running.
set -u
LLAMA_HOST="${LLAMA_HOST:-http://127.0.0.1:8080}"
MODEL="${MODEL:?set MODEL to your model alias}"
API_KEY_FILE="${API_KEY_FILE:-}"
MAX_N="${MAX_N:-4}"
PROMPT="${PROMPT:-Write 500 words on PCIe bandwidth.}"
MAXTOK="${MAXTOK:-700}"

AUTH=()
[ -n "$API_KEY_FILE" ] && [ -r "$API_KEY_FILE" ] && AUTH=(-H "Authorization: Bearer $(cat "$API_KEY_FILE")")

fire() {
  curl -s "${AUTH[@]}" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"$PROMPT\"}],\"max_tokens\":$MAXTOK}" \
    -o /dev/null -w "%{time_total}\n" "$LLAMA_HOST/v1/chat/completions"
}

echo "warming up..."; fire >/dev/null

for n in $(seq 1 "$MAX_N"); do
  echo "=== concurrency $n ==="
  tmp=$(mktemp)
  for _ in $(seq 1 "$n"); do fire >>"$tmp" & done
  wait
  awk -v n="$n" '{s+=$1; if($1>m) m=$1} END{
    printf "  slowest: %.1fs   mean: %.1fs   throughput: %.2fx\n", m, s/NR, n*(FIRST?FIRST:1)/m
  }' FIRST="${BASE:-}" "$tmp"
  [ "$n" -eq 1 ] && BASE=$(awk '{print $1}' "$tmp")
  rm -f "$tmp"
done
echo
echo "throughput = N x (solo latency) / (slowest of N). >1 means real parallelism."

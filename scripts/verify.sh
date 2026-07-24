#!/usr/bin/env bash
# Health check for a llama.cpp + Docker LLM stack.
# Rootless. Exit 0 = all green. Configure via env or edit the block below.
#
#   LLAMA_HOST      base URL of the main model server   (default http://127.0.0.1:8080)
#   EMBED_HOST      base URL of the embedding server    (optional)
#   MODEL_ALIAS     alias the main server should report
#   API_KEY_FILE    file containing the API key
#   MAIN_GPUS       comma-separated GPU indices the model should occupy, e.g. 0,1,3
#   EXCLUDED_GPUS   GPU indices that must stay idle (faulty/reserved), e.g. 2
#   PUBLIC_PORTS    ports intentionally LAN-exposed,   e.g. 3000,3001
#   PRIVATE_PORTS   ports that must stay on loopback,  e.g. 3002,9090
#   CONTAINERS      space-separated container names to check
set -u

LLAMA_HOST="${LLAMA_HOST:-http://127.0.0.1:8080}"
EMBED_HOST="${EMBED_HOST:-}"
MODEL_ALIAS="${MODEL_ALIAS:-}"
API_KEY_FILE="${API_KEY_FILE:-}"
MAIN_GPUS="${MAIN_GPUS:-}"
EXCLUDED_GPUS="${EXCLUDED_GPUS:-}"
PUBLIC_PORTS="${PUBLIC_PORTS:-}"
PRIVATE_PORTS="${PRIVATE_PORTS:-}"
CONTAINERS="${CONTAINERS:-}"
EXPECT_CC="${EXPECT_CC:-}"          # e.g. 6.1 — warns if a GPU differs

PASS=0; FAIL=0
ok(){  printf '\033[32mPASS\033[0m  %s\n' "$1"; PASS=$((PASS+1)); }
bad(){ printf '\033[31mFAIL\033[0m  %s\n' "$1"; FAIL=$((FAIL+1)); }
skip(){ printf '      (skip) %s\n' "$1"; }

KEY=""
[ -n "$API_KEY_FILE" ] && [ -r "$API_KEY_FILE" ] && KEY="$(cat "$API_KEY_FILE")"
AUTH=(); [ -n "$KEY" ] && AUTH=(-H "Authorization: Bearer $KEY")

echo "== GPUs =="
if command -v nvidia-smi >/dev/null 2>&1; then
  if timeout 15 nvidia-smi >/dev/null 2>&1; then
    ok "nvidia-smi responds"
  else
    bad "nvidia-smi hung or failed — possible wedged CUDA context (reboot territory)"
  fi
  if [ -n "$EXCLUDED_GPUS" ]; then
    for g in ${EXCLUDED_GPUS//,/ }; do
      used=$(nvidia-smi --query-gpu=index,memory.used --format=csv,noheader,nounits 2>/dev/null \
             | awk -F', ' -v g="$g" '$1==g{print $2}')
      [ "${used:-9999}" -lt 500 ] \
        && ok "GPU $g idle as intended (${used} MiB)" \
        || bad "GPU $g in use (${used} MiB) — should be excluded"
    done
  fi
  if [ -n "$MAIN_GPUS" ]; then
    total=$(nvidia-smi --query-gpu=index,memory.used --format=csv,noheader,nounits 2>/dev/null \
            | awk -F', ' -v list=",${MAIN_GPUS//,/,}," '{ if (index(list, ","$1",")) s+=$2 } END{print s+0}')
    [ "${total:-0}" -gt 2000 ] \
      && ok "model GPU-resident (${total} MiB on GPUs ${MAIN_GPUS})" \
      || bad "model NOT on GPU (${total} MiB) — CPU fallback?"
  fi
else
  skip "nvidia-smi not found"
fi

echo "== inference =="
curl -fsS -m 5 "$LLAMA_HOST/health" >/dev/null 2>&1 \
  && ok "main server /health" || bad "main server unreachable at $LLAMA_HOST"

if [ -n "$MODEL_ALIAS" ]; then
  curl -fsS -m 10 "${AUTH[@]}" "$LLAMA_HOST/v1/models" 2>/dev/null | grep -q "$MODEL_ALIAS" \
    && ok "model '$MODEL_ALIAS' registered" || bad "model '$MODEL_ALIAS' not in /v1/models"
fi

if [ -n "$EMBED_HOST" ]; then
  curl -fsS -m 5 "$EMBED_HOST/health" >/dev/null 2>&1 \
    && ok "embedding server /health" || bad "embedding server unreachable"
fi

echo "== completion (reasoning-model aware) =="
if [ -n "$MODEL_ALIAS" ]; then
  # generous max_tokens: reasoning models spend a small budget entirely on thinking
  R=$(curl -fsS -m 120 "${AUTH[@]}" -H 'Content-Type: application/json' \
      -d "{\"model\":\"$MODEL_ALIAS\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the single word VERIFIED.\"}],\"max_tokens\":600}" \
      "$LLAMA_HOST/v1/chat/completions" 2>/dev/null)
  FR=$(printf '%s' "$R" | jq -r '.choices[0].finish_reason' 2>/dev/null)
  CT=$(printf '%s' "$R" | jq -r '.choices[0].message.content // .choices[0].message.reasoning_content // ""' 2>/dev/null)
  { [ "$FR" = "stop" ] || [ "$FR" = "length" ]; } && [ -n "$CT" ] \
    && ok "completion round-trip (finish=$FR)" || bad "completion failed (finish=${FR:-none})"
else
  skip "MODEL_ALIAS unset"
fi

echo "== containers =="
if command -v docker >/dev/null 2>&1 && [ -n "$CONTAINERS" ]; then
  for c in $CONTAINERS; do
    [ "$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null)" = "running" ] \
      && ok "container $c running" || bad "container $c not running"
  done
else
  skip "docker or CONTAINERS unset"
fi

echo "== exposure =="
# private ports MUST be loopback-only
if [ -n "$PRIVATE_PORTS" ]; then
  pat=$(echo "$PRIVATE_PORTS" | tr ',' '|')
  if ss -tln 2>/dev/null | awk '{print $4}' | grep -E ":(${pat})$" | grep -qv '^127\.0\.0\.1'; then
    bad "a PRIVATE port is listening beyond loopback"
  else
    ok "private ports loopback-only"
  fi
fi
# public ports SHOULD be exposed — catches an accidental revert
if [ -n "$PUBLIC_PORTS" ]; then
  for p in ${PUBLIC_PORTS//,/ }; do
    ss -tln 2>/dev/null | grep -qE "0\.0\.0\.0:${p}\b|\[::\]:${p}\b" \
      && ok "port $p LAN-exposed (intended)" || bad "port $p not exposed as intended"
  done
fi

echo "----"
command -v nvidia-smi >/dev/null 2>&1 && \
  nvidia-smi --query-gpu=index,memory.used,temperature.gpu --format=csv,noheader
echo "===================="
printf 'PASS=%d  FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

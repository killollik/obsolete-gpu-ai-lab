# Status page

A single-file traffic light for a shared llama.cpp server. Answers "is it free right now?" so users don't mistake a queue for a broken service.

- 🟢 **free** — no active requests
- 🟠 **busy** — generating, yours will start shortly
- 🔴 **queued** — requests are waiting
- ⚫ **down** — server unreachable

Reads `llamacpp:requests_processing` and `llamacpp:requests_deferred` from the server's `/metrics`. Polling happens server-side, so **the API key is never sent to a browser**.

## Run

```bash
LLAMA_URL=http://127.0.0.1:8080 \
LLAMA_API_KEY="$(cat /path/to/api-key)" \
PORT=3001 SITE_NAME="lab model status" \
python3 status.py
```

Or in a container:

```bash
docker run -d --name status --restart unless-stopped \
  -p 3001:3001 \
  -e LLAMA_URL=http://host.docker.internal:8080 \
  -e LLAMA_API_KEY="$(cat /path/to/api-key)" \
  -v "$PWD/status.py:/status.py:ro" \
  python:3.12-alpine python /status.py
```

Then link it from your chat UI's banner.

## Notes

- Requires `--metrics` on llama-server.
- Shows **counts, not identities** — llama-server doesn't know who sent a request, and naming colleagues raises a privacy question. "Should I wait?" is the question that matters.
- Python standard library only, no dependencies.

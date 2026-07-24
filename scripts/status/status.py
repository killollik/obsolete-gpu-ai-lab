#!/usr/bin/env python3
"""
Traffic-light status page for a llama.cpp server.

Answers one question for users of a shared machine: "is it free right now?"
Polls the server's /metrics endpoint server-side, so the API key never
reaches a browser.

Environment:
  LLAMA_URL       base URL of llama-server   (default http://127.0.0.1:8080)
  LLAMA_API_KEY   bearer token, if the server requires one
  PORT            port to serve on            (default 3001)
  SITE_NAME       heading shown on the page
"""
import os, re, html, urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

LLAMA = os.environ.get("LLAMA_URL", "http://127.0.0.1:8080")
KEY = os.environ.get("LLAMA_API_KEY", "")
PORT = int(os.environ.get("PORT", "3001"))
SITE = os.environ.get("SITE_NAME", "model status")


def metrics():
    req = urllib.request.Request(
        LLAMA + "/metrics",
        headers={"Authorization": "Bearer " + KEY} if KEY else {},
    )
    with urllib.request.urlopen(req, timeout=5) as r:
        text = r.read().decode()
    out = {}
    for line in text.splitlines():
        if line.startswith("#"):
            continue
        m = re.match(r"^(\S+)\s+([0-9.eE+-]+)$", line.strip())
        if m:
            try:
                out[m.group(1)] = float(m.group(2))
            except ValueError:
                pass
    return out


def state():
    try:
        m = metrics()
    except Exception as e:
        return "down", 0, 0, str(e)
    busy = int(m.get("llamacpp:requests_processing", 0))
    queued = int(m.get("llamacpp:requests_deferred", 0))
    if queued > 0:
        return "queued", busy, queued, ""
    if busy > 0:
        return "busy", busy, queued, ""
    return "free", busy, queued, ""


COLOR = {"free": "#22c55e", "busy": "#f59e0b", "queued": "#ef4444", "down": "#6b7280"}
LABEL = {
    "free": "FREE — go ahead",
    "busy": "IN USE — your request will start shortly",
    "queued": "QUEUED — requests are waiting",
    "down": "SERVER UNREACHABLE",
}
NOTE = {
    "free": "Nobody is using the model right now.",
    "busy": "A request is generating. Yours will start as soon as a slot frees.",
    "queued": "Requests are stacking up. Long documents make this worse — consider waiting.",
    "down": "The inference server is not responding. Contact the maintainer.",
}

PAGE = """<!doctype html><html><head><meta charset="utf-8">
<meta http-equiv="refresh" content="5"><title>{site}</title>
<style>
 body{{font-family:system-ui,sans-serif;background:#0b0f19;color:#e5e7eb;
      display:flex;align-items:center;justify-content:center;height:100vh;margin:0}}
 .card{{text-align:center;padding:2.5rem 3rem;background:#111827;border-radius:16px;
        box-shadow:0 8px 30px rgba(0,0,0,.5);max-width:32rem}}
 .dot{{width:120px;height:120px;border-radius:50%;margin:0 auto 1.5rem;
       background:{color};box-shadow:0 0 40px {color}}}
 h1{{font-size:1.35rem;margin:.2rem 0}} p{{color:#9ca3af;line-height:1.5}}
 .stat{{margin-top:1.2rem;font-size:.85rem;color:#6b7280}}
</style></head><body><div class="card">
<div class="dot"></div><h1>{label}</h1><p>{note}</p>
<div class="stat">generating: <b>{busy}</b> &nbsp;·&nbsp; waiting: <b>{queued}</b>{err}</div>
<div class="stat">auto-refreshes every 5s · please be considerate with very long documents</div>
</div></body></html>"""


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        s, busy, queued, err = state()
        body = PAGE.format(
            site=html.escape(SITE), color=COLOR[s], label=LABEL[s], note=NOTE[s],
            busy=busy, queued=queued,
            err=("<br>" + html.escape(err[:120])) if err else "",
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    HTTPServer(("0.0.0.0", PORT), Handler).serve_forever()

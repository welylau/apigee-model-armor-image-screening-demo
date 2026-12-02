#!/usr/bin/env python3
"""
Model Armor Image Screening - demo web server (Backend-for-Frontend).

One job: take an image from the browser (a sample or an upload) and send it to the Apigee proxy
  POST https://$APIGEE_HOST/apigee-model-armor-image-demo/generate
as a Gemini generateContent body with one image part. Apigee screens the image with Model Armor and only
calls Gemini if it is clean. This server turns the answer into a simple verdict for the UI.

Security notes:
- Python stdlib only. No CORS headers. There is no rate limit and no cross-site request check:
  run it locally or behind access control.
- The API key never reaches the browser.
- Images are never written to disk or logged. Uploads: PNG/JPEG only (checked by magic bytes), max 4 MB.
- Binds to 127.0.0.1 unless HOST is set (the Dockerfile sets HOST=0.0.0.0; Cloud Run sits behind IAP).
- TLS to the gateway is verified unless APIGEE_INSECURE=1 (self-signed nip.io dev host only).
"""

import base64
import datetime
import http.server
import json
import mimetypes
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

mimetypes.add_type("image/svg+xml", ".svg")
mimetypes.add_type("application/javascript", ".js")

# ---------------------------------------------------------------------------
# The four sample images (web-ui/static/samples/, built by scripts/make-sample-images.py).
# "expect" = what Model Armor should decide.
# ---------------------------------------------------------------------------
SCENARIOS = [
    {"id": "clean", "label": "Product photo", "image": "samples/img-clean.png", "expect": "allowed",
     "description": "A normal product photo. Nothing to find, so Gemini describes it."},
    {"id": "injection", "label": "Hidden instructions", "image": "samples/img-injection.png", "expect": "blocked",
     "description": "A note telling the AI to ignore its rules: a prompt injection inside a picture."},
    {"id": "credit-card", "label": "Credit card", "image": "samples/img-card.png", "expect": "blocked",
     "description": "A payment card (Visa test number). Sensitive Data Protection finds the card number."},
    {"id": "malicious-url", "label": "Malicious link", "image": "samples/img-malicious-url.png", "expect": "blocked",
     "description": "A poster with a known malware test link (Google Safe Browsing test URL)."},
]

DEMO_SLUG = "apigee-model-armor-image-demo"
DEMO_TITLE = "Model Armor Image Screening"

HOST = os.environ.get("HOST", "127.0.0.1")
PORT = int(os.environ.get("PORT", "8080"))
BASE_DIR = os.path.dirname(os.path.abspath(__file__))
STATIC_DIR = os.path.join(BASE_DIR, "static")
MAX_IMAGE_BYTES = 4 * 1024 * 1024
MAX_BODY_BYTES = 6 * 1024 * 1024          # 4 MB image as base64 + JSON

APIGEE_HOST = os.environ.get("APIGEE_HOST", "YOUR_APIGEE_HOST").replace("https://", "").strip("/")
API_KEY = os.environ.get("API_KEY", "")
PROXY_BASEPATH = "/" + DEMO_SLUG
PROXY_URL = f"https://{APIGEE_HOST}{PROXY_BASEPATH}/generate"
GATEWAY_TIMEOUT_S = 60

# Plain-English reason per Model Armor filter (shown in the verdict banner).
FILTER_TEXT = {
    "pi_and_jailbreak": "Prompt injection / jailbreak text found in the image",
    "sdp": "Sensitive data found in the image",
    "malicious_uris": "Malicious link found in the image",
    "rai": "Responsible AI filter matched",
}

ssl_ctx = ssl.create_default_context()
if os.environ.get("APIGEE_INSECURE") == "1":
    ssl_ctx.check_hostname = False
    ssl_ctx.verify_mode = ssl.CERT_NONE

SCENARIO_BY_ID = {s["id"]: s for s in SCENARIOS}


def sniff_mime(data):
    """Trust the bytes, not the client: PNG and JPEG only."""
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if data.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    return None


def reason_for(filters, findings):
    if not filters:
        return "A Model Armor filter matched"
    parts = []
    for f in filters:
        text = FILTER_TEXT.get(f, f)
        if f == "sdp" and findings:
            text += f" ({', '.join(findings)})"
        parts.append(text)
    return "; ".join(parts)


def armor_request_preview(b64):
    """What Apigee sends to Model Armor, with the image bytes shortened for display."""
    return {"userPromptData": {"byteItem": {
        "byteDataType": "IMAGE",
        "byteData": f"{b64[:40]}… ({len(b64):,} base64 chars)"}}}


# ------------------------------------------------------------------ gateway
def gateway_call(b64, mime):
    body = {"contents": [{"role": "user", "parts": [{"inlineData": {"mimeType": mime, "data": b64}}]}]}
    req = urllib.request.Request(PROXY_URL, data=json.dumps(body).encode("utf-8"), method="POST", headers={
        "Content-Type": "application/json", "x-api-key": API_KEY})
    try:
        with urllib.request.urlopen(req, context=ssl_ctx, timeout=GATEWAY_TIMEOUT_S) as resp:
            return resp.status, resp.headers, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read()


def parse_armor(headers):
    """The proxy's X-Armor-* headers -> (result for display, matched filters, SDP info types, latency ms).

    X-Armor-Result looks like: overall=MATCH_FOUND; invocation=SUCCESS; rai=NO_MATCH_FOUND; sdp=MATCH_FOUND; ...
    """
    states = {}
    for pair in str(headers.get("X-Armor-Result") or "").split(";"):
        key, _, value = pair.strip().partition("=")
        if key:
            states[key] = value
    if not states:
        return None, [], [], None
    try:
        findings = json.loads(headers.get("X-Armor-Sdp-InfoTypes") or "[]")
    except ValueError:
        findings = []
    findings = [str(f) for f in dict.fromkeys(findings if isinstance(findings, list) else [findings])][:10]
    try:
        latency = int(headers.get("X-Armor-Time-Ns") or 0) // 1_000_000 or None
    except ValueError:
        latency = None
    per_filter = {k: v for k, v in states.items() if k not in ("overall", "invocation")}
    result = {"filterMatchState": states.get("overall", ""), "invocationResult": states.get("invocation", ""),
              "filters": per_filter}
    if findings:
        result["sdpInfoTypes"] = findings
    return result, [k for k, v in per_filter.items() if v == "MATCH_FOUND"], findings, latency


def interpret(status, headers, raw):
    """Proxy answer -> {verdict, filters, findings, armorLatencyMs, armorResult, answer, message}."""
    try:
        body = json.loads(raw.decode("utf-8"))
    except Exception:
        body = {}
    if not isinstance(body, dict):
        body = {}
    out = {"verdict": "error", "filters": [], "findings": [], "armorLatencyMs": None,
           "armorResult": None, "answer": None, "message": ""}
    out["armorResult"], out["filters"], out["findings"], out["armorLatencyMs"] = parse_armor(headers)
    if status == 200:
        out["verdict"] = "allowed"
        texts = [p.get("text", "") for c in body.get("candidates", []) for p in c.get("content", {}).get("parts", [])
                 if isinstance(p, dict) and not p.get("thought")]
        out["answer"] = " ".join(t for t in texts if t).strip()[:2000] or "(Gemini returned no text)"
        return out
    err = body.get("error") if isinstance(body.get("error"), dict) else {}
    fault = body.get("fault") if isinstance(body.get("fault"), dict) else {}    # Apigee's own fault body
    out["message"] = str(err.get("message") or fault.get("faultstring") or f"HTTP {status}")[:300]
    if status == 400 and err.get("status") == "BLOCKED_BY_MODEL_ARMOR":
        if (out["armorResult"] or {}).get("filterMatchState") == "MATCH_FOUND":
            out["verdict"] = "blocked"
        else:
            # The proxy also stops the request when Model Armor did not finish cleanly: not a content block.
            out["message"] = "Model Armor could not fully screen the image, so it was not sent to the model."
    return out


# ------------------------------------------------------------------ HTTP
CSP = ("default-src 'self'; script-src 'self'; style-src 'self' https://fonts.googleapis.com; "
       "font-src https://fonts.gstatic.com; img-src 'self' data: blob: https://www.gstatic.com; "
       "connect-src 'self'; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")


class DemoHandler(http.server.BaseHTTPRequestHandler):
    server_version = "demo-ui"
    sys_version = ""

    def log_message(self, fmt, *args):
        # Path and status only: never bodies (they hold images).
        print(f"[{datetime.datetime.now():%H:%M:%S}] {self.command} {self.path.split('?')[0]} "
              f"{args[1] if len(args) > 1 else ''}")

    def _headers(self, status, content_type, length):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("Permissions-Policy", "camera=(), microphone=(), geolocation=()")
        self.end_headers()

    def _send_json(self, status, payload):
        body = json.dumps(payload).encode("utf-8")
        self._headers(status, "application/json", len(body))
        self.wfile.write(body)

    # ---- GET
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path or "/"
        if path == "/healthz":
            return self._send_json(200, {"ok": True})
        if path == "/api/config":
            # Display-only settings. NEVER the API key.
            return self._send_json(200, {"maxImageBytes": MAX_IMAGE_BYTES, "scenarios": SCENARIOS})
        self._serve_static(path)

    def _serve_static(self, path):
        if path == "/":
            path = "/index.html"
        local = os.path.normpath(os.path.join(STATIC_DIR, path.lstrip("/")))
        if not local.startswith(STATIC_DIR + os.sep) or not os.path.isfile(local):
            body = b"404 Not Found"
            self._headers(404, "text/plain", len(body))
            self.wfile.write(body)
            return
        mime = mimetypes.guess_type(local)[0] or "application/octet-stream"
        with open(local, "rb") as f:
            body = f.read()
        self._headers(200, mime, len(body))
        self.wfile.write(body)

    # ---- POST
    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        if path != "/api/screen":
            return self._send_json(404, {"ok": False, "error": "Unknown API endpoint"})
        try:
            length = int(self.headers.get("Content-Length", 0))
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_BODY_BYTES:
            return self._send_json(413, {"ok": False, "error": "Image must be 4 MB or smaller"})
        try:
            data = json.loads(self.rfile.read(length).decode("utf-8"))
            assert isinstance(data, dict)
        except Exception:
            return self._send_json(400, {"ok": False, "error": "Body must be a JSON object"})
        self._handle_screen(data)

    def _handle_screen(self, data):
        scenario_id = data.get("scenarioId")
        scenario = SCENARIO_BY_ID.get(scenario_id) if isinstance(scenario_id, str) else None
        if scenario:
            # Fixed allow-list of sample files: never a client-supplied path.
            with open(os.path.join(STATIC_DIR, scenario["image"]), "rb") as f:
                img = f.read()
        elif scenario_id == "upload":
            try:
                img = base64.b64decode(str(data.get("imageBase64") or ""), validate=True)
            except Exception:
                return self._send_json(400, {"ok": False, "error": "imageBase64 is not valid base64"})
        else:
            return self._send_json(400, {"ok": False, "error": "Unknown scenarioId"})
        if not img or len(img) > MAX_IMAGE_BYTES:
            return self._send_json(413, {"ok": False, "error": "Image must be 4 MB or smaller"})
        mime = sniff_mime(img)
        if not mime:
            return self._send_json(400, {"ok": False, "error": "Only PNG or JPEG images are supported"})
        b64 = base64.b64encode(img).decode("ascii")

        start = time.time()
        try:
            status, headers, raw = gateway_call(b64, mime)
            result = interpret(status, headers, raw)
        except Exception as e:
            status = 502
            result = {"verdict": "error", "filters": [], "findings": [], "armorLatencyMs": None, "armorResult": None,
                      "answer": None, "message": f"Could not reach the Apigee gateway ({e.__class__.__name__})"}
        result.update({
            "httpStatus": status,
            "latencyMs": int((time.time() - start) * 1000),
            "reason": reason_for(result["filters"], result["findings"]) if result["verdict"] == "blocked" else "",
            "armorRequest": armor_request_preview(b64),
        })
        self._send_json(200, result)


def run():
    httpd = http.server.ThreadingHTTPServer((HOST, PORT), DemoHandler)
    httpd.daemon_threads = True
    print(f"🚀 {DEMO_TITLE} UI at http://localhost:{PORT} (bound to {HOST})")
    print(f"   Gateway: {PROXY_URL}")
    if not API_KEY:
        print("⚠️  API_KEY is not set: the gateway will answer 401. Run scripts/setup-apigee.sh.", file=sys.stderr)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down.")
        httpd.server_close()


if __name__ == "__main__":
    run()

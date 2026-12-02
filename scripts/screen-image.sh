#!/usr/bin/env bash
# ==============================================================================
# Screen one image through the Apigee proxy with curl: the whole integration in one call.
#
#   ./scripts/screen-image.sh web-ui/static/samples/img-injection.png
#   ./scripts/screen-image.sh my-photo.jpg
#
# Reads API_KEY and APIGEE_HOST from web-ui/.env (written by scripts/setup-apigee.sh).
# -k is used automatically for *.nip.io (self-signed) or APIGEE_INSECURE=1.
# ==============================================================================
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
[ -f "$ROOT/web-ui/.env" ] && { set -a; . "$ROOT/web-ui/.env"; set +a; }

IMG="${1:?usage: screen-image.sh <image.png|image.jpg>}"
[ -f "$IMG" ] || { echo "❌ no such file: $IMG" >&2; exit 1; }
: "${API_KEY:?API_KEY not set: run scripts/setup-apigee.sh}"
APIGEE_HOST="${APIGEE_HOST:-YOUR_APIGEE_HOST}"; APIGEE_HOST="${APIGEE_HOST#https://}"; APIGEE_HOST="${APIGEE_HOST%/}"
URL="https://${APIGEE_HOST}/apigee-model-armor-image-demo/generate"

case "$(printf '%s' "$IMG" | tr 'A-Z' 'a-z')" in
  *.png) MIME=image/png ;;
  *.jpg|*.jpeg) MIME=image/jpeg ;;
  *) echo "❌ PNG or JPEG only" >&2; exit 1 ;;
esac
K=(); case "$APIGEE_HOST" in *.nip.io) K=(-k) ;; esac; [ "${APIGEE_INSECURE:-0}" = 1 ] && K=(-k)

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
# The request is a normal Gemini generateContent body with one image part.
printf '{"contents":[{"role":"user","parts":[{"inlineData":{"mimeType":"%s","data":"%s"}}]}]}' \
  "$MIME" "$(base64 < "$IMG" | tr -d '\n')" > "$TMP/req.json"

echo "→ POST $URL  ($(basename "$IMG"), $MIME)"
STATUS=$(curl -sS "${K[@]+"${K[@]}"}" --max-time 60 -D "$TMP/headers" -o "$TMP/body" -w '%{http_code}' \
  -X POST "$URL" -H "Content-Type: application/json" -H "x-api-key: ${API_KEY}" --data @"$TMP/req.json")

echo "← HTTP $STATUS"
grep -i '^x-armor-' "$TMP/headers" | tr -d '\r' | sed 's/^/  /' || true
python3 - "$TMP/body" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print(open(sys.argv[1]).read()[:500]); sys.exit()
if "error" in d:
    e = d["error"]
    print(f"  {e.get('status')}: {e.get('message')}")
elif "fault" in d:
    print(f"  Apigee fault: {d['fault'].get('faultstring')}")
else:
    text = " ".join(p.get("text", "") for c in d.get("candidates", []) for p in c.get("content", {}).get("parts", []))
    print(f"  Gemini: {text.strip()[:400]}")
PY

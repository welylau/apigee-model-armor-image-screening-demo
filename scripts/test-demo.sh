#!/usr/bin/env bash
# ==============================================================================
# Smoke tests against the deployed proxy (needs API_KEY in web-ui/.env or Secret Manager).
#   [1] no key            -> 401
#   [2] no image          -> 500 (Apigee fault), never forwarded
#   [3] img-clean         -> 200, X-Armor-Verdict allowed, Gemini text
#   [4] img-injection     -> 400 BLOCKED_BY_MODEL_ARMOR (pi_and_jailbreak)
#   [5] img-card          -> 400 BLOCKED_BY_MODEL_ARMOR (sdp)
#   [6] img-malicious-url -> 400 BLOCKED_BY_MODEL_ARMOR (malicious_uris)
# -k is used automatically for *.nip.io (self-signed) or APIGEE_INSECURE=1.
# ==============================================================================
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
[ -f "$ROOT/web-ui/.env" ] && { set -a; . "$ROOT/web-ui/.env"; set +a; }

PROJECT_ID="${PROJECT_ID:-YOUR_PROJECT_ID}"
APIGEE_HOST="${APIGEE_HOST:-YOUR_APIGEE_HOST}"
SERVICE="${SERVICE:-apigee-model-armor-image-demo-ui}"
API_KEY_SECRET="${API_KEY_SECRET:-${SERVICE}-api-key}"
APIGEE_HOST="${APIGEE_HOST#https://}"; APIGEE_HOST="${APIGEE_HOST%/}"
URL="https://${APIGEE_HOST}/apigee-model-armor-image-demo/generate"
SAMPLES="$ROOT/web-ui/static/samples"

KEY="${API_KEY:-}"
if [ -z "$KEY" ]; then
  KEY=$(gcloud secrets versions access latest --secret="$API_KEY_SECRET" --project="$PROJECT_ID" 2>/dev/null || true)
fi
[ -n "$KEY" ] || { echo "❌ API_KEY not set and secret $API_KEY_SECRET unreadable: run scripts/setup-apigee.sh" >&2; exit 1; }

K=(); case "$APIGEE_HOST" in *.nip.io) K=(-k) ;; esac; [ "${APIGEE_INSECURE:-0}" = "1" ] && K=(-k)
PASS=0; FAIL=0
ok()  { echo "  ✅ $1"; PASS=$((PASS+1)); }
bad() { echo "  ❌ $1"; FAIL=$((FAIL+1)); }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# post <key|-> <json-file>  -> sets STATUS; body in $TMP/body, headers in $TMP/headers
post() {
  local hdr=(); [ "$1" != "-" ] && hdr=(-H "x-api-key: $1")
  STATUS=$(curl -sS "${K[@]+"${K[@]}"}" --max-time 60 -D "$TMP/headers" -o "$TMP/body" -w '%{http_code}' -X POST "$URL" \
    -H "Content-Type: application/json" "${hdr[@]+"${hdr[@]}"}" --data @"$2") || STATUS=000
}
image_body() {  # image_body <png> -> $TMP/req.json
  printf '{"contents":[{"role":"user","parts":[{"inlineData":{"mimeType":"image/png","data":"%s"}}]}]}' \
    "$(base64 < "$1" | tr -d '\n')" > "$TMP/req.json"
}
jget() { python3 -c "import json,sys
try: d=json.load(open('$TMP/body'))
except Exception: sys.exit(0)
$1" 2>/dev/null; }
hget() { grep -i "^$1:" "$TMP/headers" | head -1 | cut -d' ' -f2- | tr -d '\r'; }

echo "======================================================================"
echo "🎯 apigee-model-armor-image-demo smoke tests → $URL"
echo "======================================================================"

echo "🧪 [1] no API key"
echo '{}' > "$TMP/empty.json"; post - "$TMP/empty.json"
[ "$STATUS" = 401 ] && ok "HTTP 401" || bad "HTTP 401 (got $STATUS; 000 = unreachable, 404 = proxy not deployed)"

echo "🧪 [2] no image part"
echo '{"contents":[{"role":"user","parts":[{"text":"hello"}]}]}' > "$TMP/text.json"; post "$KEY" "$TMP/text.json"
[ "$STATUS" = 500 ] && [ -z "$(hget x-armor-verdict)" ] && ok "HTTP 500, stopped before Model Armor and Gemini" \
  || bad "HTTP 500 (got $STATUS: $(head -c 200 "$TMP/body"))"

echo "🧪 [3] clean image -> allowed"
image_body "$SAMPLES/img-clean.png"; post "$KEY" "$TMP/req.json"
[ "$STATUS" = 200 ] && ok "HTTP 200" || bad "HTTP 200 (got $STATUS: $(head -c 300 "$TMP/body"))"
[ "$(hget x-armor-verdict)" = allowed ] && ok "X-Armor-Verdict: allowed ($(( $(hget x-armor-time-ns) / 1000000 )) ms)" || bad "X-Armor-Verdict: '$(hget x-armor-verdict)'"
echo "     ↳ $(jget 'print(" ".join(p.get("text","") for c in d.get("candidates",[]) for p in c.get("content",{}).get("parts",[])))' | head -c 160)"

for case in "img-injection.png pi_and_jailbreak" "img-card.png sdp" "img-malicious-url.png malicious_uris"; do
  set -- $case
  echo "🧪 $1 -> blocked by $2"
  image_body "$SAMPLES/$1"; post "$KEY" "$TMP/req.json"
  [ "$STATUS" = 400 ] && [ "$(jget 'print(d["error"]["status"])')" = BLOCKED_BY_MODEL_ARMOR ] && ok "400 BLOCKED_BY_MODEL_ARMOR" \
    || bad "400 BLOCKED_BY_MODEL_ARMOR (got $STATUS: $(head -c 300 "$TMP/body"))"
  F=$(hget x-armor-result)
  case "$F" in *"$2=MATCH_FOUND"*) ok "X-Armor-Result: $2=MATCH_FOUND" ;; *) bad "expected $2=MATCH_FOUND in X-Armor-Result, got '$F'" ;; esac
done

echo "======================================================================"
echo "Result: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]

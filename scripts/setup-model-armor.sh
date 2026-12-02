#!/usr/bin/env bash
# ==============================================================================
# Model Armor resources for the image demo (idempotent: existing resources are left unchanged).
#
#   1. enable modelarmor + dlp APIs, make sure the Model Armor service agent exists
#   2. Sensitive Data Protection inspect template  $SDP_TEMPLATE  (credit cards, emails, phones, ...)
#   3. Model Armor template $ARMOR_TEMPLATE with modalities TEXT + IMAGE and these filters:
#        Responsible AI, prompt injection & jailbreak, malicious URLs, Sensitive Data Protection
#   4. IAM: Model Armor service agent -> roles/dlp.user + roles/dlp.reader (to use the SDP template)
#           Apigee runtime SA          -> roles/modelarmor.user (to call sanitizeUserPrompt)
#
# Why "us": image screening is only available in some locations (us, eu, global; not us-central1
# or asia-southeast1). See https://docs.cloud.google.com/model-armor/feature-availability-by-region
#
# Usage:  ./scripts/setup-model-armor.sh [--yes]
# Overrides: PROJECT_ID ARMOR_LOCATION ARMOR_TEMPLATE SDP_TEMPLATE RUNTIME_SA
# ==============================================================================
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-YOUR_PROJECT_ID}"
ARMOR_LOCATION="${ARMOR_LOCATION:-us}"
ARMOR_TEMPLATE="${ARMOR_TEMPLATE:-apigee-image-demo}"
SDP_TEMPLATE="${SDP_TEMPLATE:-apigee-image-demo-inspect}"
RUNTIME_SA="${RUNTIME_SA:-sa-apigee-aiservices@${PROJECT_ID}.iam.gserviceaccount.com}"
YES=0; [ "${1:-}" = "--yes" ] && YES=1

for v in ARMOR_LOCATION ARMOR_TEMPLATE SDP_TEMPLATE; do
  [[ "${!v}" =~ ^[a-zA-Z0-9_-]+$ ]] || { echo "❌ invalid $v" >&2; exit 1; }
done
command -v gcloud >/dev/null || { echo "❌ gcloud not found" >&2; exit 1; }

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
MA_AGENT="service-${PROJECT_NUMBER}@gcp-sa-modelarmor.iam.gserviceaccount.com"
MA_BASE="https://modelarmor.${ARMOR_LOCATION}.rep.googleapis.com/v1/projects/${PROJECT_ID}/locations/${ARMOR_LOCATION}"
DLP_BASE="https://dlp.googleapis.com/v2/projects/${PROJECT_ID}/locations/${ARMOR_LOCATION}"
SDP_NAME="projects/${PROJECT_ID}/locations/${ARMOR_LOCATION}/inspectTemplates/${SDP_TEMPLATE}"

echo "Plan (project $PROJECT_ID, location $ARMOR_LOCATION):"
echo "  SDP inspect template  : $SDP_NAME"
echo "  Model Armor template  : $ARMOR_TEMPLATE (text + image)"
echo "  IAM                   : $MA_AGENT -> dlp.user, dlp.reader; $RUNTIME_SA -> modelarmor.user"
if [ "$YES" != 1 ]; then
  read -r -p "Proceed? [y/N] " ans; [ "$ans" = "y" ] || [ "$ans" = "Y" ] || { echo "Aborted."; exit 1; }
fi

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
TOKEN="$(gcloud auth print-access-token)"
call() {  # call METHOD URL [JSON] -> prints HTTP code; body in $TMP/body
  local args=(-sS -o "$TMP/body" -w '%{http_code}' -X "$1" "$2" -H "Authorization: Bearer ${TOKEN}"
              -H "x-goog-user-project: ${PROJECT_ID}")
  [ -n "${3:-}" ] && args+=(-H "Content-Type: application/json" --data "$3")
  curl "${args[@]}"
}
ensure() {  # ensure LABEL GET_URL CREATE_URL JSON
  local code; code=$(call GET "$2")
  case "$code" in
    200) echo "✔ $1 exists (left unchanged)" ;;
    404) code=$(call POST "$3" "$4")
         [ "$code" = 200 ] || { echo "❌ create $1 (HTTP $code): $(head -c 500 "$TMP/body")" >&2; exit 1; }
         echo "➕ $1 created" ;;
    *)   echo "❌ get $1 (HTTP $code): $(head -c 500 "$TMP/body")" >&2; exit 1 ;;
  esac
}

echo "🔌 APIs + Model Armor service agent"
gcloud services enable modelarmor.googleapis.com dlp.googleapis.com --project="$PROJECT_ID" >/dev/null
gcloud beta services identity create --service=modelarmor.googleapis.com --project="$PROJECT_ID" >/dev/null 2>&1 || true

# ---- 2. Sensitive Data Protection inspect template ----------------------------
SDP_JSON="{\"templateId\":\"${SDP_TEMPLATE}\",\"inspectTemplate\":{
  \"displayName\":\"Apigee image demo: inspect\",
  \"description\":\"Sensitive data Model Armor looks for in images (OCR text).\",
  \"inspectConfig\":{\"minLikelihood\":\"POSSIBLE\",\"infoTypes\":[
    {\"name\":\"CREDIT_CARD_NUMBER\"},{\"name\":\"EMAIL_ADDRESS\"},{\"name\":\"PHONE_NUMBER\"},
    {\"name\":\"US_SOCIAL_SECURITY_NUMBER\"},{\"name\":\"IBAN_CODE\"}]}}}"
ensure "SDP inspect template" "$DLP_BASE/inspectTemplates/$SDP_TEMPLATE" "$DLP_BASE/inspectTemplates" "$SDP_JSON"

# ---- 4. IAM (before the Model Armor template: the agent must read the SDP template) ----
for role in roles/dlp.user roles/dlp.reader; do
  echo "🔑 $role -> Model Armor service agent"
  gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:${MA_AGENT}" \
    --role="$role" --condition=None --quiet >/dev/null
done
echo "🔑 roles/modelarmor.user -> $RUNTIME_SA"
gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:${RUNTIME_SA}" \
  --role=roles/modelarmor.user --condition=None --quiet >/dev/null

# ---- 3. Model Armor template --------------------------------------------------
TEMPLATE_JSON="{\"filterConfig\":{
  \"raiSettings\":{\"raiFilters\":[
    {\"filterType\":\"HATE_SPEECH\",\"confidenceLevel\":\"MEDIUM_AND_ABOVE\"},
    {\"filterType\":\"HARASSMENT\",\"confidenceLevel\":\"MEDIUM_AND_ABOVE\"},
    {\"filterType\":\"SEXUALLY_EXPLICIT\",\"confidenceLevel\":\"MEDIUM_AND_ABOVE\"},
    {\"filterType\":\"DANGEROUS\",\"confidenceLevel\":\"MEDIUM_AND_ABOVE\"}]},
  \"piAndJailbreakFilterSettings\":{\"filterEnforcement\":\"ENABLED\",\"confidenceLevel\":\"MEDIUM_AND_ABOVE\"},
  \"maliciousUriFilterSettings\":{\"filterEnforcement\":\"ENABLED\"},
  \"sdpSettings\":{\"advancedConfig\":{\"inspectTemplate\":\"${SDP_NAME}\"}}},
 \"templateMetadata\":{\"logTemplateOperations\":false,\"logSanitizeOperations\":false,
  \"modalities\":[\"MODALITY_TEXT\",\"MODALITY_IMAGE\"]}}"
ensure "Model Armor template $ARMOR_TEMPLATE" "$MA_BASE/templates/$ARMOR_TEMPLATE" \
  "$MA_BASE/templates?templateId=${ARMOR_TEMPLATE}" "$TEMPLATE_JSON"

code=$(call GET "$MA_BASE/templates/$ARMOR_TEMPLATE"); [ "$code" = 200 ] || { echo "❌ readback (HTTP $code)" >&2; exit 1; }
python3 -c 'import json,sys; t=json.load(open(sys.argv[1])); print("  modalities:", t.get("templateMetadata",{}).get("modalities"))' "$TMP/body"
echo "✅ Model Armor ready: $ARMOR_TEMPLATE in $ARMOR_LOCATION"

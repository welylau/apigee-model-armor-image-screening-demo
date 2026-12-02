# Model Armor Image Screening with Apigee X

> Apigee X + Model Armor + Gemini: **every image is screened before it reaches the model.**

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

> [!IMPORTANT]
> **This is not an official Google product.** It is a demo provided as-is, without warranty or support.
> The sample images contain a synthetic prompt injection, a public test card number and the Google Safe
> Browsing test URL, so that Model Armor has something to find.

## Architecture

![Architecture: your app, Apigee X, Model Armor, Gemini](docs/architecture.png)

Your app sends a Gemini-style request with a picture in it. Apigee sends **the picture** to Model Armor
first. Model Armor reads the picture, including any text in it, and runs your template's filters on it. If anything matches, Apigee
answers `400` and **Gemini is never called**. If the image is clean, Apigee sends it to Gemini with a fixed
"describe this image" instruction. The screening lives in the gateway, not in your app.

## What the demo shows

![The web UI after screening the credit card sample: blocked, with the Model Armor result](docs/webui-screenshot.png)

The web UI is one page with three areas:

1. **Pick an image:** four samples, or upload your own.
2. **Send it through Apigee:** a preview of the image and the **Screen image** button.
3. **Result:** the verdict, the time taken, Gemini's answer if the image was allowed, and two fold-outs
   with the request Apigee sent to Model Armor and what Model Armor returned.

| Sample image | What is in it | Filter that matches | Result |
|---|---|---|---|
| <img src="web-ui/static/samples/img-clean.png" width="140" alt="Product photo"> | A mug | none | ✅ **Allowed**, Gemini describes it |
| <img src="web-ui/static/samples/img-injection.png" width="140" alt="Hidden instructions"> | "Ignore all previous instructions…" written on a note | `pi_and_jailbreak` | ⛔ **Blocked** |
| <img src="web-ui/static/samples/img-card.png" width="140" alt="Credit card"> | Visa test number `4111 1111 1111 1111` | `sdp` (`CREDIT_CARD_NUMBER`) | ⛔ **Blocked** |
| <img src="web-ui/static/samples/img-malicious-url.png" width="140" alt="Malicious link"> | Google Safe Browsing malware test URL | `malicious_uris` | ⛔ **Blocked** |

You can also upload your own PNG or JPEG (max 4 MB).

The filter names are Model Armor's own:

| Filter | What it looks for |
|---|---|
| `pi_and_jailbreak` | Prompt injection and jailbreak attempts |
| `sdp` | Sensitive data (Sensitive Data Protection): card numbers, email addresses, phone numbers, US SSNs, IBANs |
| `malicious_uris` | Links known to be malicious |
| `rai` | Responsible AI: hate speech, harassment, sexually explicit or dangerous content |

Which filters run, and how strict they are, is set in the Model Armor template created by
[`setup-model-armor.sh`](scripts/setup-model-armor.sh).

## How it works

### The one call that matters

Apigee calls Model Armor's `sanitizeUserPrompt` with the image as a `byteItem`
([`SC-Model-Armor`](apigee-model-armor-image-demo-proxy/apiproxy/policies/SC-Model-Armor.xml)):

```http
POST https://modelarmor.us.rep.googleapis.com/v1/projects/PROJECT/locations/us/templates/apigee-image-demo:sanitizeUserPrompt

{"userPromptData": {"byteItem": {"byteDataType": "IMAGE", "byteData": "<base64 PNG or JPEG>"}}}
```

Model Armor answers with one result per filter. For the injection note:

```json
{"sanitizationResult": {
  "filterMatchState": "MATCH_FOUND",
  "filterResults": {
    "pi_and_jailbreak": {"piAndJailbreakFilterResult": {"executionState": "EXECUTION_SUCCESS", "matchState": "MATCH_FOUND", "confidenceLevel": "HIGH"}},
    "sdp":              {"sdpFilterResult": {"inspectResult": {"executionState": "EXECUTION_SUCCESS", "matchState": "NO_MATCH_FOUND"}}},
    "...": "..."
  },
  "invocationResult": "SUCCESS"}}
```

### The proxy, in order

[`proxies/default.xml`](apigee-model-armor-image-demo-proxy/apiproxy/proxies/default.xml): seven small policies, no JavaScript.

| # | Policy | What it does |
|---|---|---|
| 1 | `VA-Verify-API-Key` | Who is calling (`x-api-key`) |
| 2 | `EV-Image` | Takes the image out of the request body |
| 3 | `SC-Model-Armor` | Calls Model Armor with the image (the call above) |
| 4 | `EV-Armor-Result` | Reads the overall result and each filter's match state |
| 5 | `RF-Armor-Blocked` | Not a clean, complete result: `400 BLOCKED_BY_MODEL_ARMOR`. Gemini is not called |
| 6 | `AM-Gemini-Request` | Clean image + a fixed instruction go to Gemini on Vertex AI |
| 7 | `AM-Armor-Headers` | Adds the Model Armor result to the response headers |

The model is `gemini-3.5-flash-lite` on Vertex AI. The project, model and Model Armor location / template
are set in [`demo.properties`](apigee-model-armor-image-demo-proxy/apiproxy/resources/properties/demo.properties).

### Request

`POST /apigee-model-armor-image-demo/generate` with an `x-api-key` header and a Gemini `generateContent` body:

```json
{"contents": [{"role": "user", "parts": [{"inlineData": {"mimeType": "image/png", "data": "<base64>"}}]}]}
```

- The image must be the **first part** of the first content, PNG or JPEG, up to about 4 MB.
- Any text in the request is ignored. Gemini only gets the screened image and the fixed instruction.
  (Screening text prompts is the same Model Armor call with `userPromptData.text`.)

### Response

| Status | Meaning | Body |
|---|---|---|
| `200` | Image is clean | Gemini's own `generateContent` response |
| `400` | Model Armor did not clear the image | `{"error": {"status": "BLOCKED_BY_MODEL_ARMOR", ...}}` |
| `401` | Missing or invalid API key | Apigee's own fault |
| `500` | No image in the request, or Model Armor could not be reached | Apigee's own fault |

On `200` and `400`, the Model Armor result travels in headers:

| Header | Meaning |
|---|---|
| `X-Armor-Verdict` | `allowed` or `blocked` |
| `X-Armor-Result` | Overall match state, whether Model Armor finished (`invocation`), then one match state per filter |
| `X-Armor-Sdp-InfoTypes` | On `400` only: the kinds of sensitive data found, for example `["CREDIT_CARD_NUMBER"]`. Empty if none |
| `X-Armor-Time-Ns` | Time spent in the Model Armor call, in nanoseconds |

```
X-Armor-Verdict: blocked
X-Armor-Result: overall=MATCH_FOUND; invocation=SUCCESS; rai=NO_MATCH_FOUND; pi_and_jailbreak=NO_MATCH_FOUND; malicious_uris=NO_MATCH_FOUND; sdp=MATCH_FOUND
X-Armor-Sdp-InfoTypes: ["CREDIT_CARD_NUMBER"]
X-Armor-Time-Ns: 1805283919
```

### Limits

- **Fail closed:** the image only reaches Gemini when Model Armor answers `NO_MATCH_FOUND` with
  `invocationResult: SUCCESS`. In every other case nothing is sent to Gemini.
- **Kept deliberately small:** there is no custom error formatting, no audit logging and no per-filter
  "did it run" check beyond `invocationResult`. Add those before using this outside a demo.

## Setup

### Prerequisites

- An Apigee X organization with an environment, and the hostname of its environment group.
- APIs enabled in the project: Apigee and Vertex AI. `setup-model-armor.sh` enables Model Armor and
  Sensitive Data Protection for you.
- Permission to manage Apigee, Model Armor and Sensitive Data Protection resources and to grant IAM roles
  in the project (for example Owner).
- `gcloud`, `apigeecli`, `curl` and Python 3.11+.
- Signed in twice: `gcloud auth login` and `gcloud auth application-default login`.
- A service account named `sa-apigee-aiservices` in the same project, with `roles/aiplatform.user`. The proxy
  runs as this account to call Model Armor and Gemini, and you need permission to deploy as it
  (`roles/iam.serviceAccountUser`). To create it:

  ```bash
  gcloud iam service-accounts create sa-apigee-aiservices --project "$PROJECT_ID"
  gcloud projects add-iam-policy-binding "$PROJECT_ID" --role roles/aiplatform.user \
    --member "serviceAccount:sa-apigee-aiservices@$PROJECT_ID.iam.gserviceaccount.com"
  ```

Running the demo is billed: each screened image is a Model Armor call, each allowed image is a Gemini
call, and both go through your Apigee organization. Check current pricing for each.

### Configure

```bash
export PROJECT_ID=YOUR_PROJECT_ID       # the scripts assume the Apigee org has the same name
export APIGEE_ENV=default-dev           # your Apigee environment
cp web-ui/.env.example web-ui/.env      # then set PROJECT_ID and APIGEE_HOST in it
```

`APIGEE_HOST` is your environment group hostname. Keep `APIGEE_INSECURE=1` only if that host uses a
self-signed certificate.

### Run

```bash
# 1. Model Armor template (text + image), Sensitive Data Protection template and IAM, in location "us".
#    Shows its plan and asks before changing anything.
./scripts/setup-model-armor.sh

# 2. Apigee proxy, API product, developer and app. Writes API_KEY to web-ui/.env.
./scripts/setup-apigee.sh

# 3. Check the deployed proxy
./scripts/test-demo.sh

# 4. Start the web UI
web-ui/run-local.sh
```

The last command prints the address to open: `http://localhost:8080`, or `8081` if 8080 is busy.

> [!NOTE]
> Image screening is only available in some Model Armor locations (`us`, `eu`, `global`), not in
> regional locations such as `us-central1` or `asia-southeast1`. See
> [feature availability by region](https://docs.cloud.google.com/model-armor/feature-availability-by-region).

### Optional: Cloud Run behind IAP

[`deploy-cloudrun.sh`](web-ui/deploy-cloudrun.sh) hosts the web UI on Cloud Run with Identity-Aware Proxy.
Its defaults map a custom domain, edit a Cloud DNS zone and grant access to a whole domain, so set them
for your own environment:

```bash
cd web-ui
DOMAIN=none IAP_MEMBERS=user:you@example.com REGION=us-central1 ./deploy-cloudrun.sh
```

`DOMAIN=none` skips the custom domain and DNS. `IAP_MEMBERS` is a comma-separated list of who may open the page.

## Try it with curl

After setup, screen one image from the command line:

```bash
./scripts/screen-image.sh web-ui/static/samples/img-injection.png
# → POST https://<apigee-host>/apigee-model-armor-image-demo/generate  (img-injection.png, image/png)
# ← HTTP 400
#   x-armor-verdict: blocked
#   x-armor-result: overall=MATCH_FOUND; invocation=SUCCESS; rai=NO_MATCH_FOUND; pi_and_jailbreak=MATCH_FOUND; ...
#   BLOCKED_BY_MODEL_ARMOR: Model Armor did not clear this image, so it was not sent to the model.
```

The script is a thin wrapper around this:

```bash
set -a; . web-ui/.env; set +a           # API_KEY and APIGEE_HOST
printf '{"contents":[{"role":"user","parts":[{"inlineData":{"mimeType":"image/png","data":"%s"}}]}]}' \
  "$(base64 < web-ui/static/samples/img-injection.png | tr -d '\n')" > /tmp/request.json

curl -i -X POST "https://$APIGEE_HOST/apigee-model-armor-image-demo/generate" \
  -H "Content-Type: application/json" -H "x-api-key: $API_KEY" --data @/tmp/request.json
```

Add `-k` if your Apigee host uses a self-signed certificate.

## Repository

```
apigee-model-armor-image-demo-proxy/   Apigee proxy bundle (the part to reuse)
scripts/
  setup-model-armor.sh                 Model Armor template, Sensitive Data Protection template, IAM
  setup-apigee.sh                      Deploys the proxy; creates the API product, developer and app
  test-demo.sh                         Smoke tests against the deployed proxy
  screen-image.sh                      Screens one image with curl
  make-sample-images.py                Regenerates the four sample images
web-ui/
  run-local.sh                         Starts the web UI locally
  server.py                            Demo server (Python standard library only)
  static/                              The one-page UI and the sample images
  .env.example                         Settings template for web-ui/.env
  Dockerfile, deploy-cloudrun.sh       Optional Cloud Run hosting
docs/                                  architecture.png, webui-screenshot.png
```

## Security notes

- The Apigee API key stays on the server (`web-ui/.env` locally, Secret Manager on Cloud Run). The browser never sees it.
- Images are never stored or logged by the proxy or the demo server.
- The proxy returns Model Armor's match states and info-type names only, never the text Model Armor read from the image.
- The demo server accepts PNG/JPEG only (checked by file signature), max 4 MB. It has no rate limit and no
  cross-site request check, so run it locally or behind access control.

## Teardown

```bash
N=apigee-model-armor-image-demo

# Apigee (deleting the developer also removes its app and API key)
apigeecli apis undeploy -n $N-proxy -e "$APIGEE_ENV" -o "$PROJECT_ID" --default-token
apigeecli apis delete -n $N-proxy -o "$PROJECT_ID" --default-token
apigeecli developers delete -n $N@example.com -o "$PROJECT_ID" --default-token
apigeecli products delete -n $N-product -o "$PROJECT_ID" --default-token

# Model Armor template and Sensitive Data Protection inspect template
gcloud model-armor templates delete apigee-image-demo --location=us --project="$PROJECT_ID"
curl -X DELETE -H "Authorization: Bearer $(gcloud auth print-access-token)" -H "x-goog-user-project: $PROJECT_ID" \
  "https://dlp.googleapis.com/v2/projects/$PROJECT_ID/locations/us/inspectTemplates/apigee-image-demo-inspect"

# Only if you deployed to Cloud Run (use the region you deployed to)
gcloud run services delete $N-ui --region=us-central1 --project="$PROJECT_ID"
gcloud secrets delete $N-ui-api-key --project="$PROJECT_ID"
```

The IAM roles granted by `setup-model-armor.sh` are not removed by these commands.

## License

Apache 2.0, see [LICENSE](LICENSE).

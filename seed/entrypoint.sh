#!/usr/bin/env bash
# In-cluster bootstrap: waits for Keycloak + Postgres, seeds realm/clients/
# users/databases. Passwords are randomized and stored in the bdp-credentials
# Secret on the FIRST run only; later runs keep whatever is live (delete the
# secret to force a rotation).
# Required env (injected by the chart):
#   KEYCLOAK_URL, KEYCLOAK_ADMIN, KEYCLOAK_ADMIN_PASSWORD,
#   POSTGRES_HOST, POSTGRES_PORT, POSTGRES_USER, POSTGRES_PASSWORD,
#   SERVER_IP (external domain), NAMESPACE
set -euo pipefail

echo "Waiting for Keycloak at $KEYCLOAK_URL ..."
until curl -sf "$KEYCLOAK_URL/realms/master" >/dev/null; do sleep 5; done
echo "Waiting for Postgres at $POSTGRES_HOST:$POSTGRES_PORT ..."
until pg_isready -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" >/dev/null 2>&1; do sleep 5; done

node /seed/setup-server.js \
  || { echo "ERROR: setup-server.js failed (see the Summary above) -- not touching passwords"; exit 1; }

# Credential-neutral re-runs: when bdp-credentials already holds both
# passwords, keep them — rotating on every upgrade breaks saved logins and
# mails a fresh live credential each time. New passwords are generated only
# when the secret is missing or incomplete (first install, or an operator
# deleted it to force a rotation).
SA=/var/run/secrets/kubernetes.io/serviceaccount
KAPI="https://kubernetes.default.svc"
TOKEN=$(cat $SA/token)
# Only a 404 means "no secret yet". Any other failure (403, 5xx, API not
# reachable) must stop the seed: treating it as "missing" would silently
# generate and publish new passwords over the live ones.
resp=$(curl -s --cacert $SA/ca.crt -H "Authorization: Bearer $TOKEN" -w '\n%{http_code}' \
  "$KAPI/api/v1/namespaces/$NAMESPACE/secrets/bdp-credentials") \
  || { echo "ERROR: Kubernetes API not reachable -- refusing to rotate passwords"; exit 1; }
code=${resp##*$'\n'}
existing=${resp%$'\n'*}
case "$code" in
  200) ;;
  404) existing='' ;;
  *) echo "ERROR: reading secret bdp-credentials returned HTTP $code -- refusing to rotate passwords"; exit 1 ;;
esac
BDP_ADMIN_PASS=$(printf '%s' "$existing" | jq -r '.data["admin-password"] // empty' | base64 -d 2>/dev/null || true)
ENGINEER_PASS=$(printf '%s' "$existing" | jq -r '.data["engineer-password"] // empty' | base64 -d 2>/dev/null || true)
if [ -n "$BDP_ADMIN_PASS" ] && [ -n "$ENGINEER_PASS" ]; then
  echo "bdp-credentials exists -- keeping the published passwords (no rotation)"
  ROTATED=false
else
  BDP_ADMIN_PASS=$(openssl rand -hex 12)
  ENGINEER_PASS=$(openssl rand -hex 12)
  ROTATED=true
fi

# Nothing below is needed on a credential-neutral re-run: setup-server.js no
# longer touches an existing user's password, so whatever is live in Keycloak
# (the published pair, or one an operator changed) stays. To force a rotation,
# delete the bdp-credentials secret and re-run the seed.
if [ "$ROTATED" = false ]; then
  echo "Seed complete (credentials unchanged). Retrieve them: kubectl get secret bdp-credentials -n $NAMESPACE"
  exit 0
fi

KC_TOKEN=$(curl -s -X POST "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" \
  -d client_id=admin-cli -d "username=$KEYCLOAK_ADMIN" \
  --data-urlencode "password=$KEYCLOAK_ADMIN_PASSWORD" -d grant_type=password | jq -r .access_token)
[ -n "$KC_TOKEN" ] && [ "$KC_TOKEN" != "null" ] \
  || { echo "ERROR: could not obtain Keycloak admin token"; exit 1; }

# A password reset that fails silently leaves Keycloak and the published
# secret out of sync — the generated passwords are unrecoverable. Fail hard.
set_pass() {
  uid=$(curl -s -H "Authorization: Bearer $KC_TOKEN" \
    "$KEYCLOAK_URL/admin/realms/bdp/users?username=$1&exact=true" | jq -r '.[0].id')
  [ -n "$uid" ] && [ "$uid" != "null" ] \
    || { echo "ERROR: user $1 not found in realm bdp"; exit 1; }
  code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT \
    -H "Authorization: Bearer $KC_TOKEN" -H "Content-Type: application/json" \
    "$KEYCLOAK_URL/admin/realms/bdp/users/$uid/reset-password" \
    -d "{\"type\":\"password\",\"value\":\"$2\",\"temporary\":false}")
  [ "$code" = "204" ] || { echo "ERROR: reset-password for $1 returned HTTP $code"; exit 1; }
}
set_pass admin    "$BDP_ADMIN_PASS"
set_pass engineer "$ENGINEER_PASS"

# Publish the newly generated credentials as a Secret via the API
# (SA, KAPI and TOKEN were set during the reuse check above).
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
BODY="{
    \"apiVersion\":\"v1\",\"kind\":\"Secret\",
    \"metadata\":{\"name\":\"bdp-credentials\"},
    \"data\":{
      \"admin-password\":\"$(b64 "$BDP_ADMIN_PASS")\",
      \"engineer-password\":\"$(b64 "$ENGINEER_PASS")\"
    }}"
# A rotation just reset the Keycloak passwords, so the secret must be
# brought in sync — create it, or patch it when it already exists
# (exists-but-incomplete is how a forced rotation arrives here).
curl -sf --cacert $SA/ca.crt -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" -X POST \
  "$KAPI/api/v1/namespaces/$NAMESPACE/secrets" -d "$BODY" >/dev/null \
  || curl -sf --cacert $SA/ca.crt -H "Authorization: Bearer $TOKEN" \
      -H "Content-Type: application/strategic-merge-patch+json" -X PATCH \
      "$KAPI/api/v1/namespaces/$NAMESPACE/secrets/bdp-credentials" -d "$BODY" >/dev/null \
  || { echo "ERROR: could not create or patch bdp-credentials"; exit 1; }

echo "Seed complete. Retrieve credentials: kubectl get secret bdp-credentials -n $NAMESPACE"

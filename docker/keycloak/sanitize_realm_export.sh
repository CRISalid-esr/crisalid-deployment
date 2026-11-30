#!/usr/bin/env bash
# Turn a realm exported with `kc.sh export` into the realm template rendered by configure_keycloak.sh.
# - removes the realm keys (org.keycloak.keys.KeyProvider): each instance must generate its own on import
# - puts back the placeholders substituted by configure_keycloak.sh (realm name, URLs, client and IdP secrets)
# - refuses to write a file that still holds a private key or a secret that is not a placeholder
#
# Usage: keycloak/sanitize_realm_export.sh <exported-realm.json> [output-file]
#        output-file defaults to keycloak/config/crisalid-inst.json.template
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GLOBAL_ENV_FILE="$ROOT_DIR/.env"
TEMPLATE_FILE="$ROOT_DIR/keycloak/config/crisalid-inst.json.template"

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "Usage: $0 <exported-realm.json> [output-file]" >&2
  exit 1
fi
EXPORT_FILE="$1"
OUTPUT_FILE="${2:-$TEMPLATE_FILE}"

command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }
[ -f "$EXPORT_FILE" ] || { echo "Exported realm not found: $EXPORT_FILE" >&2; exit 1; }

# The URLs of the exported instance, to turn back into placeholders
if [ -f "$GLOBAL_ENV_FILE" ]; then
  set -a
  source "$GLOBAL_ENV_FILE"
  set +a
else
  echo ".env file not found at $GLOBAL_ENV_FILE" >&2
  exit 1
fi
# An empty URL (service not deployed) is skipped
SOVISUPLUS_URL="${SOVISUPLUS_URL:-}"
OPENWEBUI_URL="${OPENWEBUI_URL:-}"

SOURCE_REALM="$(jq -r '.realm' "$EXPORT_FILE")"
TMP_FILE="$(mktemp)"
trap 'rm -f "$TMP_FILE"' EXIT

# 1. Sanitize
jq --indent 2 \
  --arg realm "$SOURCE_REALM" \
  --arg sovisuplus_url "$SOVISUPLUS_URL" \
  --arg openwebui_url "$OPENWEBUI_URL" '
  def replace_literal($from; $to): if ($from | length) > 0 then split($from) | join($to) else . end;

  del(.components."org.keycloak.keys.KeyProvider")
  | .realm = "${KEYCLOAK_REALM}"
  | (.clients[]? | select(.clientId == "sovisuplus") | .secret) = "${SOVISUPLUS_KEYCLOAK_CLIENT_SECRET}"
  | (.clients[]? | select(.clientId == "crisalid-agents") | .secret) = "${CRISALID_AGENTS_KEYCLOAK_CLIENT_SECRET}"
  | (.clients[]? | select(.clientId == "open-webui") | .secret) = "${OPENWEBUI_KEYCLOAK_CLIENT_SECRET}"
  | (.identityProviders[]? | select(.alias == "orcid") | .config) |=
      (.clientId = "${ORCID_CLIENT_ID}" | .clientSecret = "${ORCID_CLIENT_SECRET}")
  | walk(if type == "string" then
      replace_literal("/realms/\($realm)/"; "/realms/${KEYCLOAK_REALM}/")
      | replace_literal("/admin/\($realm)/"; "/admin/${KEYCLOAK_REALM}/")
      | replace_literal("default-roles-\($realm)"; "default-roles-${KEYCLOAK_REALM}")
      | replace_literal($sovisuplus_url; "${SOVISUPLUS_URL}")
      | replace_literal($openwebui_url; "${OPENWEBUI_URL}")
    else . end)
' "$EXPORT_FILE" > "$TMP_FILE"

# 2. Security checks: no key material, no secret that is not a placeholder
LEAKS="$(jq -r '
  [paths as $p
    | select(($p[-1] | type) == "string" and ($p[-1] | test("^(secret|clientSecret|privateKey)$")))
    | {path: ($p | map(tostring) | join(".")), value: getpath($p)}
    | select([.value] | flatten | any(type != "string" or (test("^\\$\\{[A-Z_]+\\}$") | not)))
    | .path]
  + (if .components."org.keycloak.keys.KeyProvider" then ["components.org.keycloak.keys.KeyProvider"] else [] end)
  | .[]' "$TMP_FILE")"
if [ -n "$LEAKS" ]; then
  echo "Refusing to write $OUTPUT_FILE: key material or secrets left at:" >&2
  echo "$LEAKS" | sed 's/^/  /' >&2
  echo "Replace them with a placeholder (and add it to configure_keycloak.sh) or remove them." >&2
  exit 1
fi

# 3. Consistency checks (warnings): placeholders of the current template, leftovers of the source instance
if [ -f "$TEMPLATE_FILE" ]; then
  MISSING="$(comm -23 \
    <(grep -oE '\$\{[A-Z_]+\}' "$TEMPLATE_FILE" | sort -u) \
    <(grep -oE '\$\{[A-Z_]+\}' "$TMP_FILE" | sort -u))"
  if [ -n "$MISSING" ]; then
    echo "Warning: placeholders of the current template missing from the result:" >&2
    echo "$MISSING" | sed 's/^/  /' >&2
  fi
fi
for leftover in "$SOURCE_REALM" "$SOVISUPLUS_URL" "$OPENWEBUI_URL"; do
  if [ -n "$leftover" ] && grep -qF -- "$leftover" "$TMP_FILE"; then
    echo "Warning: '$leftover' (source instance) still appears in the result:" >&2
    grep -nF -- "$leftover" "$TMP_FILE" | cut -c1-160 | sed 's/^/  /' >&2
  fi
done

cat "$TMP_FILE" > "$OUTPUT_FILE"
echo "Sanitized realm written to $OUTPUT_FILE"

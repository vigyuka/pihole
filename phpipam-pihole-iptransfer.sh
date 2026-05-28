#!/bin/bash

set -euo pipefail

#########################################
# LOAD ENV
#########################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/.env"

#########################################
# SAFETY CHECK
#########################################

REQUIRED_VARS=(
  PHPIPAM_URL APP_ID APP_KEY SUBNET_ID
  PIHOLE_URL PIHOLE_PASSWORD
)

for v in "${REQUIRED_VARS[@]}"; do
  if [[ -z "${!v:-}" ]]; then
    echo "[ERROR] Missing env var: $v"
    exit 1
  fi
done

#########################################
# TEMP FILES
#########################################

TMP_DIR="${TMP_DIR:-/tmp/phpipam-sync}"

RAW_FILE="${TMP_DIR}/phpipam.json"
DESIRED_FILE="${TMP_DIR}/desired.txt"
CURRENT_FILE="${TMP_DIR}/current.txt"

mkdir -p "$TMP_DIR"

LOCK_FILE="/tmp/phpipam-pihole.lock"

#########################################
# LOCK (no parallel runs)
#########################################

if [[ -f "$LOCK_FILE" ]]; then
  echo "[INFO] Already running, exit"
  exit 0
fi

touch "$LOCK_FILE"
trap 'rm -f "$LOCK_FILE"' EXIT

#########################################
# AUTH PIHOLE
#########################################

echo "[1/6] Authenticating to Pi-hole..."

SID=$(curl -sk -X POST \
  "${PIHOLE_URL}/api/auth" \
  -H 'accept: application/json' \
  -H 'content-type: application/json' \
  -d "{\"password\":\"${PIHOLE_PASSWORD}\"}" \
  | jq -r '.session.sid')

if [[ -z "$SID" || "$SID" == "null" ]]; then
  echo "[ERROR] Pi-hole authentication failed"
  exit 1
fi

#########################################
# FETCH PHPIPAM
#########################################

echo "[2/6] Fetching phpIPAM data..."

curl -sk \
  -H "token: ${APP_KEY}" \
  "${PHPIPAM_URL}/${APP_ID}/subnets/${SUBNET_ID}/addresses/" \
  > "$RAW_FILE"

if ! jq empty "$RAW_FILE" 2>/dev/null; then
  echo "[ERROR] Invalid phpIPAM JSON"
  cat "$RAW_FILE"
  exit 1
fi

#########################################
# GENERATE DESIRED STATE
#########################################

echo "[3/6] Generating desired state..."

jq -r --arg now "$(date -u +%s)" '
.data[]
| select(.hostname != null and .hostname != "")
| select(.hostname != "-- autodiscovered --")
| select(
    .availability == "Up"
    or (
        .lastSeen != null
        and (
            ($now | tonumber)
            - (.lastSeen | sub(" "; "T") + "Z" | fromdateiso8601)
        ) < 7200
    )
)
| "\(.ip) \(.hostname).homelab.local"
' "$RAW_FILE" \
| sort -u > "$DESIRED_FILE"

#########################################
# FETCH CURRENT PIHOLE STATE
#########################################

echo "[4/6] Fetching current Pi-hole DNS state..."

curl -sk \
  "${PIHOLE_URL}/api/config/dns/hosts?sid=${SID}" \
| jq -r '
.config.dns.hosts[]
| select(type=="string")
| select(test("^[0-9]"))
| capture("^(?<ip>[0-9.]+) (?<host>.+)$")
| "\(.ip) \(.host)"
' \
| sort -u > "$CURRENT_FILE"

#########################################
# SAFETY CHECK (avoid wipe)
#########################################

if [[ ! -s "$CURRENT_FILE" ]]; then
  echo "[ERROR] Current state empty -> abort to prevent DNS wipe"
  exit 1
fi

#########################################
# DIFF CHECK LIMIT
#########################################

CHANGES=$(comm -3 "$DESIRED_FILE" "$CURRENT_FILE" | wc -l)

if [[ "$CHANGES" -gt 20 ]]; then
  echo "[ERROR] Too many changes ($CHANGES) -> abort safety trigger"
  exit 1
fi

#########################################
# ADD MISSING
#########################################

echo "[5/6] Adding missing DNS entries..."

comm -23 "$DESIRED_FILE" "$CURRENT_FILE" | while read -r IP HOST; do

  ENTRY="${IP}%20${HOST}"

  echo "  [+] ADD: $IP $HOST"

  curl -sk -X PUT \
    "${PIHOLE_URL}/api/config/dns/hosts/${ENTRY}?sid=${SID}" \
    > /dev/null
done

#########################################
# REMOVE STALE
#########################################

echo "[6/6] Removing stale DNS entries..."

comm -13 "$DESIRED_FILE" "$CURRENT_FILE" | while read -r IP HOST; do

  ENTRY="${IP}%20${HOST}"

  echo "  [-] DEL: $IP $HOST"

  curl -sk -X DELETE \
    "${PIHOLE_URL}/api/config/dns/hosts/${ENTRY}?sid=${SID}" \
    > /dev/null
done

echo
echo "[DONE] Sync completed successfully."

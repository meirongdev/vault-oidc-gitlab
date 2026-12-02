#!/usr/bin/env bash
# Scan a local image with Trivy (vulnerabilities + secrets) and write a CycloneDX SBOM.
# Fails on HIGH/CRITICAL findings that have a fix available.
source "$(dirname "$0")/lib.sh"
require docker

IMAGE="${1:?usage: scan-image.sh IMAGE}"
TRIVY_IMAGE="aquasec/trivy:0.77.0"
REPORT_DIR="$ROOT_DIR/reports"
mkdir -p "$REPORT_DIR"
tar="$(mktemp -d)/image.tar"
trap 'rm -rf "$(dirname "$tar")"' EXIT

log "Scanning $IMAGE with Trivy"
docker save "$IMAGE" -o "$tar"
docker run --rm -v "$(dirname "$tar")":/in:ro -v trivy-cache:/root/.cache/ "$TRIVY_IMAGE" \
  image --quiet --input /in/image.tar --scanners vuln,secret \
  --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1
docker run --rm -v "$(dirname "$tar")":/in:ro -v trivy-cache:/root/.cache/ "$TRIVY_IMAGE" \
  image --quiet --input /in/image.tar --format cyclonedx >"$REPORT_DIR/${IMAGE%%:*}.cdx.json"
ok "No fixable HIGH/CRITICAL findings; SBOM at reports/${IMAGE%%:*}.cdx.json"

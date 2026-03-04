#!/bin/bash
# Monica CardDAV UID Preservation Fix
# Fixes duplicate contacts when syncing via CardDAV from iOS/macOS
#
# Usage:
#   MONICA_DB_PASS="your-db-password" bash apply-patches.sh
#
# Optional env vars:
#   MONICA_CONTAINER  - Docker container name (default: monica)
#   MONICA_DB_CONTAINER - DB container name (default: monica-db)
#   MONICA_DB_USER    - DB username (default: monica)
#   MONICA_DB_NAME    - DB name (default: monica)
#   MONICA_URL        - URL to reach Monica (default: http://127.0.0.1:8080)

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONTAINER="${MONICA_CONTAINER:-monica}"
DB_CONTAINER="${MONICA_DB_CONTAINER:-monica-db}"
DB_USER="${MONICA_DB_USER:-monica}"
DB_NAME="${MONICA_DB_NAME:-monica}"
MONICA_URL="${MONICA_URL:-http://127.0.0.1:8080}"

if [ -z "$MONICA_DB_PASS" ]; then
    echo "ERROR: MONICA_DB_PASS environment variable is required"
    echo "Usage: MONICA_DB_PASS=\"your-password\" bash $0"
    exit 1
fi

echo "=== Monica CardDAV UID Fix ==="
echo "Container: ${CONTAINER}"
echo "DB Container: ${DB_CONTAINER}"
echo ""

# Check containers are running
if ! docker ps --format '{{.Names}}' | grep -q "^${CONTAINER}$"; then
    echo "ERROR: Container '${CONTAINER}' is not running"
    exit 1
fi
if ! docker ps --format '{{.Names}}' | grep -q "^${DB_CONTAINER}$"; then
    echo "ERROR: Container '${DB_CONTAINER}' is not running"
    exit 1
fi

# 1. Apply DB schema change (idempotent)
echo "[1/5] Updating uuid column to varchar(255)..."
docker exec "$DB_CONTAINER" sh -c "mysql -u '${DB_USER}' -p'${MONICA_DB_PASS}' '${DB_NAME}' -e \
    \"ALTER TABLE contacts MODIFY COLUMN uuid VARCHAR(255) NULL DEFAULT NULL;\" 2>/dev/null"
echo "  Done"

# 2. Copy patched PHP files
echo "[2/6] Copying patched ImportVCard.php..."
docker cp "${SCRIPT_DIR}/patches/ImportVCard.php" \
    "${CONTAINER}:/var/www/html/app/Services/VCard/ImportVCard.php"

echo "[3/6] Copying patched CreateContact.php..."
docker cp "${SCRIPT_DIR}/patches/CreateContact.php" \
    "${CONTAINER}:/var/www/html/app/Services/Contact/Contact/CreateContact.php"

echo "[4/6] Copying patched UpdateContact.php..."
docker cp "${SCRIPT_DIR}/patches/UpdateContact.php" \
    "${CONTAINER}:/var/www/html/app/Services/Contact/Contact/UpdateContact.php"

echo "[5/6] Copying patched UpdateVCard.php..."
docker cp "${SCRIPT_DIR}/patches/UpdateVCard.php" \
    "${CONTAINER}:/var/www/html/app/Jobs/Dav/UpdateVCard.php"

# Fix permissions
docker exec "$CONTAINER" chown www-data:www-data \
    /var/www/html/app/Services/VCard/ImportVCard.php \
    /var/www/html/app/Services/Contact/Contact/CreateContact.php \
    /var/www/html/app/Services/Contact/Contact/UpdateContact.php \
    /var/www/html/app/Jobs/Dav/UpdateVCard.php

# Ensure log file is writable
docker exec "$CONTAINER" sh -c 'touch /var/www/html/storage/logs/laravel-$(date +%Y-%m-%d).log && chown www-data:www-data /var/www/html/storage/logs/laravel-*.log' 2>/dev/null || true

# 3. Clear OPcache from web context (CLI opcache_reset doesn't affect Apache)
echo "[6/6] Clearing PHP OPcache..."
docker exec "$CONTAINER" bash -c 'cat > /var/www/html/public/_opcache_reset.php << "INNEREOF"
<?php opcache_reset(); echo "OK";
INNEREOF'
curl -sf "${MONICA_URL}/_opcache_reset.php" > /dev/null 2>&1 || echo "  Warning: Could not reset OPcache via HTTP. You may need to restart Apache."
docker exec "$CONTAINER" rm -f /var/www/html/public/_opcache_reset.php
echo "  Done"

echo ""
echo "=== Patches applied successfully ==="
echo ""

# Verify
echo "Verification:"
IMPORT_OK=$(docker exec "$CONTAINER" grep -c -E 'makeUuid|Uuid::isValid' \
    /var/www/html/app/Services/VCard/ImportVCard.php 2>/dev/null) || IMPORT_OK=0
CREATE_OK=$(docker exec "$CONTAINER" grep -c 'Uuid::isValid' \
    /var/www/html/app/Services/Contact/Contact/CreateContact.php 2>/dev/null) || CREATE_OK=0
UPDATE_OK=$(docker exec "$CONTAINER" grep -c 'uriUuid' \
    /var/www/html/app/Jobs/Dav/UpdateVCard.php 2>/dev/null) || UPDATE_OK=0
COL_TYPE=$(docker exec "$DB_CONTAINER" sh -c "mysql -u '${DB_USER}' -p'${MONICA_DB_PASS}' '${DB_NAME}' -N -e \
    \"SELECT COLUMN_TYPE FROM information_schema.COLUMNS WHERE TABLE_NAME='contacts' AND COLUMN_NAME='uuid';\" 2>/dev/null" | tr -d '[:space:]')

UPDATEC_OK=$(docker exec "$CONTAINER" grep -c 'Uuid::isValid' \
    /var/www/html/app/Services/Contact/Contact/UpdateContact.php 2>/dev/null) || UPDATEC_OK=0

echo "  ImportVCard.php   - Uuid::isValid/makeUuid refs: ${IMPORT_OK} (expected: 0)"
echo "  CreateContact.php - Uuid::isValid refs: ${CREATE_OK} (expected: 0)"
echo "  UpdateContact.php - Uuid::isValid refs: ${UPDATEC_OK} (expected: 0)"
echo "  UpdateVCard.php   - uriUuid override refs: ${UPDATE_OK} (expected: 3+)"
echo "  uuid column type: ${COL_TYPE} (expected: varchar(255))"

if [ "$IMPORT_OK" = "0" ] && [ "$CREATE_OK" = "0" ] && [ "$UPDATEC_OK" = "0" ] && [ "$UPDATE_OK" -ge 1 ] && echo "$COL_TYPE" | grep -q "varchar(255)"; then
    echo ""
    echo "All checks passed!"
else
    echo ""
    echo "WARNING: Some checks failed - review output above"
    exit 1
fi

#!/bin/sh
set -eu

MINIO_INTERNAL_URL="${MINIO_INTERNAL_URL:-http://minio:9000}"
test "${MINIO_INTERNAL_URL}" = http://minio:9000 || {
    echo "Bucket initialization only supports the local MinIO Compose service." >&2
    exit 1
}
MINIO_ROOT_USER="${MINIO_ROOT_USER:?MINIO_ROOT_USER must be set}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:?MINIO_ROOT_PASSWORD must be set}"

BUCKETS="${S3_SEGMENTS_BUCKET:-segments} ${S3_BACKUPS_BUCKET:-backups} ${S3_EXPORTS_BUCKET:-exports}"

# Chainguard minio-client runs as non-root; point mc config to writable /tmp.
MC_CONFIG_DIR="${MC_CONFIG_DIR:-/tmp/.mc}"
export MC_CONFIG_DIR

attempt=0
until mc alias set local "${MINIO_INTERNAL_URL}" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  if [ "${attempt}" -ge 30 ]; then
    echo "Timed out waiting for MinIO at ${MINIO_INTERNAL_URL}" >&2
    exit 1
  fi
  sleep 1
done

for bucket in ${BUCKETS}; do
  mc mb --ignore-existing "local/${bucket}"
  # Explicitly enforce private bucket policy (no anonymous read/write/list).
  mc anonymous set none "local/${bucket}"
done

echo "MinIO private local buckets ready: ${BUCKETS}"

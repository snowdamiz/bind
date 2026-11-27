#!/bin/sh
set -eu

MINIO_INTERNAL_URL="${MINIO_INTERNAL_URL:-http://minio:9000}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:?MINIO_ROOT_USER must be set}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:?MINIO_ROOT_PASSWORD must be set}"

BUCKETS="${S3_SEGMENTS_BUCKET:-segments} ${S3_BACKUPS_BUCKET:-backups} ${S3_EXPORTS_BUCKET:-exports}"

# Chainguard minio-client runs as non-root; point mc config to writable /tmp.
MC_CONFIG_DIR="${MC_CONFIG_DIR:-/tmp/.mc}"
export MC_CONFIG_DIR

mc alias set local "${MINIO_INTERNAL_URL}" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null

for bucket in ${BUCKETS}; do
  mc mb --ignore-existing "local/${bucket}"
  # Explicitly enforce private bucket policy (no anonymous read/write/list).
  mc anonymous set none "local/${bucket}"
done

echo "MinIO private local buckets ready: ${BUCKETS}"

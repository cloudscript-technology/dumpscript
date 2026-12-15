#!/bin/bash

# Storage Utilities - Unified storage abstraction using rclone
# Supports S3-compatible storage (AWS, MinIO) and Azure Blob Storage
#
# Required environment variables:
#   STORAGE_BACKEND - "s3" (default) or "azure"
#
# S3 backend variables:
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY - static credentials (optional: without them the default
#     AWS chain is used - IRSA / EKS Pod Identity / instance profile)
#   AWS_REGION - AWS region
#   S3_BUCKET - S3 bucket name
#   S3_PREFIX - S3 key prefix
#   AWS_S3_ENDPOINT_URL (optional) - Custom S3 endpoint for MinIO/compatible
#   AWS_SESSION_TOKEN (optional) - Temporary session token
#
# Azure backend variables:
#   AZURE_STORAGE_ACCOUNT - Storage account name
#   AZURE_STORAGE_KEY - Storage account access key (or use SAS token)
#   AZURE_STORAGE_SAS_TOKEN (optional) - SAS token (alternative to key)
#   AZURE_STORAGE_CONTAINER - Blob container name
#   AZURE_STORAGE_PREFIX - Blob key prefix
#
# Optional tuning variables:
#   STORAGE_UPLOAD_CUTOFF - Threshold for multipart upload (default: "200M")
#   STORAGE_CHUNK_SIZE - Chunk size for multipart upload (default: "100M")
#   STORAGE_UPLOAD_CONCURRENCY - Parallel upload threads (default: "4")
#   S3_SSE - Server-side encryption for uploads: "AES256" or "aws:kms" (default: bucket default)
#   S3_SSE_KMS_KEY_ID - KMS key ARN/ID when S3_SSE=aws:kms (default: AWS managed key)

# Configuration
STORAGE_MAX_RETRIES=3
STORAGE_INITIAL_BACKOFF=5
STORAGE_MAX_BACKOFF=300

# Tuning defaults
STORAGE_UPLOAD_CUTOFF="${STORAGE_UPLOAD_CUTOFF:-200M}"
STORAGE_CHUNK_SIZE="${STORAGE_CHUNK_SIZE:-100M}"
STORAGE_UPLOAD_CONCURRENCY="${STORAGE_UPLOAD_CONCURRENCY:-4}"

# Logging
storage_log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [storage] $1" >&2
}

# Exponential backoff calculation
storage_calculate_backoff() {
    local attempt=$1
    local backoff=$((STORAGE_INITIAL_BACKOFF * (2 ** (attempt - 1))))
    if [ $backoff -gt $STORAGE_MAX_BACKOFF ]; then
        backoff=$STORAGE_MAX_BACKOFF
    fi
    echo $backoff
}

# Get the effective storage backend
storage_get_backend() {
    echo "${STORAGE_BACKEND:-s3}"
}

# Get the bucket/container name
storage_get_container() {
    case "$(storage_get_backend)" in
        s3)    echo "$S3_BUCKET" ;;
        azure) echo "$AZURE_STORAGE_CONTAINER" ;;
    esac
}

# Get the prefix
storage_get_prefix() {
    case "$(storage_get_backend)" in
        s3)    echo "$S3_PREFIX" ;;
        azure) echo "${AZURE_STORAGE_PREFIX:-$S3_PREFIX}" ;;
    esac
}

# Export credentials for rclone through environment variables instead of command-line
# flags, so they never show up in /proc/<pid>/cmdline, `ps` or runtime-security argv logs.
# Called right before every rclone invocation.
_storage_export_credentials() {
    case "$(storage_get_backend)" in
        s3)
            if [ -n "${AWS_ACCESS_KEY_ID:-}" ] && [ -n "${AWS_SECRET_ACCESS_KEY:-}" ]; then
                # Static keys (S3-compatible providers, GCS HMAC, explicit AWS keys)
                export RCLONE_S3_ENV_AUTH=false
                export RCLONE_S3_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID"
                export RCLONE_S3_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"
                if [ -n "${AWS_SESSION_TOKEN:-}" ]; then
                    export RCLONE_S3_SESSION_TOKEN="$AWS_SESSION_TOKEN"
                else
                    unset RCLONE_S3_SESSION_TOKEN
                fi
            else
                # Default AWS credential chain: IRSA (AWS_ROLE_ARN + AWS_WEB_IDENTITY_TOKEN_FILE), EKS Pod
                # Identity, instance profile. The SDK inside rclone assumes and refreshes the role itself, so
                # no token or temporary key ever goes through the environment or the command line.
                export RCLONE_S3_ENV_AUTH=true
                unset RCLONE_S3_ACCESS_KEY_ID RCLONE_S3_SECRET_ACCESS_KEY RCLONE_S3_SESSION_TOKEN
                if [ -n "${AWS_ROLE_ARN:-}" ] && [ -z "${AWS_WEB_IDENTITY_TOKEN_FILE:-}" ] \
                   && [ -f /var/run/secrets/eks.amazonaws.com/serviceaccount/token ]; then
                    export AWS_WEB_IDENTITY_TOKEN_FILE=/var/run/secrets/eks.amazonaws.com/serviceaccount/token
                fi
            fi
            ;;
        azure)
            if [ -n "${AZURE_STORAGE_SAS_TOKEN:-}" ]; then
                export RCLONE_AZUREBLOB_SAS_URL="$AZURE_STORAGE_SAS_TOKEN"
                unset RCLONE_AZUREBLOB_KEY
            elif [ -n "${AZURE_STORAGE_KEY:-}" ]; then
                export RCLONE_AZUREBLOB_KEY="$AZURE_STORAGE_KEY"
                unset RCLONE_AZUREBLOB_SAS_URL
            fi
            ;;
    esac
}

# Build rclone flags for the configured backend
_storage_rclone_flags() {
    local backend=$(storage_get_backend)

    case "$backend" in
        s3)
            local provider="AWS"
            local endpoint_flag=""

            if [ -n "$AWS_S3_ENDPOINT_URL" ]; then
                # Detectar GCS pelo endpoint
                if echo "$AWS_S3_ENDPOINT_URL" | grep -q "googleapis.com"; then
                    # GCS via S3-compat (HMAC): provider=GCS respeita --s3-endpoint,
                    # usa path-style por padrão e assinatura v4. --s3-no-check-bucket
                    # evita CreateBucket (bucket já existe, namespace global do GCS).
                    provider="GCS"
                    endpoint_flag="--s3-endpoint=$AWS_S3_ENDPOINT_URL --s3-no-check-bucket"
                else
                    provider="Other"
                    endpoint_flag="--s3-endpoint=$AWS_S3_ENDPOINT_URL --s3-force-path-style=true"
                fi
            fi

            echo "--s3-provider=$provider"
            echo "--s3-region=${AWS_REGION:-us-east-1}"
            # credentials are exported as RCLONE_S3_* by _storage_export_credentials (never on argv)
            if [ -n "$endpoint_flag" ]; then
                echo "$endpoint_flag"
            fi
            ;;
        azure)
            echo "--azureblob-account=${AZURE_STORAGE_ACCOUNT}"
            # credentials are exported as RCLONE_AZUREBLOB_* by _storage_export_credentials (never on argv)
            ;;
        *)
            storage_log "ERROR: Unknown storage backend: $backend"
            return 1
            ;;
    esac
}

# Build rclone upload tuning flags for the configured backend
_storage_upload_flags() {
    local backend=$(storage_get_backend)

    case "$backend" in
        s3)
            echo "--s3-upload-cutoff=$STORAGE_UPLOAD_CUTOFF"
            echo "--s3-chunk-size=$STORAGE_CHUNK_SIZE"
            echo "--s3-upload-concurrency=$STORAGE_UPLOAD_CONCURRENCY"
            if [ -n "${S3_STORAGE_CLASS:-}" ]; then
                echo "--s3-storage-class=${S3_STORAGE_CLASS}"
            fi
            # Server-side encryption requested explicitly instead of relying on the bucket default:
            # S3_SSE=AES256 or aws:kms (+ S3_SSE_KMS_KEY_ID for a customer managed key)
            if [ -n "${S3_SSE:-}" ]; then
                echo "--s3-server-side-encryption=${S3_SSE}"
            fi
            if [ -n "${S3_SSE_KMS_KEY_ID:-}" ]; then
                echo "--s3-sse-kms-key-id=${S3_SSE_KMS_KEY_ID}"
            fi
            ;;
        azure)
            echo "--azureblob-upload-cutoff=$STORAGE_UPLOAD_CUTOFF"
            echo "--azureblob-chunk-size=$STORAGE_CHUNK_SIZE"
            echo "--azureblob-upload-concurrency=$STORAGE_UPLOAD_CONCURRENCY"
            ;;
    esac
}

# Build the rclone remote path for a given relative path
_storage_remote_path() {
    local relative_path="$1"
    local backend=$(storage_get_backend)

    case "$backend" in
        s3)    echo ":s3:${S3_BUCKET}/${relative_path}" ;;
        azure) echo ":azureblob:${AZURE_STORAGE_CONTAINER}/${relative_path}" ;;
    esac
}

# Build the rclone remote root (bucket/container only, for list operations)
_storage_remote_root() {
    local backend=$(storage_get_backend)

    case "$backend" in
        s3)    echo ":s3:${S3_BUCKET}" ;;
        azure) echo ":azureblob:${AZURE_STORAGE_CONTAINER}" ;;
    esac
}

# Validate that the required environment variables are set for the configured backend
storage_validate_config() {
    local backend=$(storage_get_backend)

    case "$backend" in
        s3)
            if [ -z "$S3_BUCKET" ]; then
                storage_log "ERROR: S3_BUCKET is required for s3 backend"
                return 1
            fi
            ;;
        azure)
            if [ -z "$AZURE_STORAGE_ACCOUNT" ]; then
                storage_log "ERROR: AZURE_STORAGE_ACCOUNT is required for azure backend"
                return 1
            fi
            if [ -z "$AZURE_STORAGE_KEY" ] && [ -z "$AZURE_STORAGE_SAS_TOKEN" ]; then
                storage_log "ERROR: AZURE_STORAGE_KEY or AZURE_STORAGE_SAS_TOKEN is required for azure backend"
                return 1
            fi
            if [ -z "$AZURE_STORAGE_CONTAINER" ]; then
                storage_log "ERROR: AZURE_STORAGE_CONTAINER is required for azure backend"
                return 1
            fi
            ;;
        *)
            storage_log "ERROR: Unknown STORAGE_BACKEND: $backend (must be 's3' or 'azure')"
            return 1
            ;;
    esac

    storage_log "Storage configuration validated (backend: $backend)"
    return 0
}

# Validate that a local file exists and is not empty
storage_validate_file() {
    local file_path="$1"

    if [ ! -f "$file_path" ]; then
        storage_log "ERROR: File not found: $file_path"
        return 1
    fi

    if [ ! -s "$file_path" ]; then
        storage_log "ERROR: File is empty: $file_path"
        return 1
    fi

    local file_size=$(stat -c%s "$file_path")
    storage_log "File validated: $file_path (size: $file_size bytes)"
    return 0
}

# Upload a local file to remote storage
# Usage: storage_upload <local_file> <remote_relative_path>
storage_upload() {
    local file_path="$1"
    local remote_path="$2"
    local attempt=1

    if ! storage_validate_file "$file_path"; then
        return 1
    fi

    local remote=$(_storage_remote_path "$remote_path")
    local rclone_flags=$(_storage_rclone_flags)
    local upload_flags=$(_storage_upload_flags)
    local file_size=$(stat -c%s "$file_path")
    local backend=$(storage_get_backend)

    storage_log "Starting upload to $backend storage"
    storage_log "File: $file_path ($file_size bytes)"
    storage_log "Destination: $remote"

    while [ $attempt -le $STORAGE_MAX_RETRIES ]; do
        storage_log "Upload attempt $attempt of $STORAGE_MAX_RETRIES"

        _storage_export_credentials
        # shellcheck disable=SC2086
        if rclone copyto "$file_path" "$remote" \
            --config="" \
            --no-check-dest \
            --log-level=INFO \
            $rclone_flags \
            $upload_flags; then
            storage_log "Upload completed successfully: $remote"
            return 0
        fi
        storage_log "Upload failed (attempt $attempt)"

        if [ $attempt -lt $STORAGE_MAX_RETRIES ]; then
            local backoff=$(storage_calculate_backoff $attempt)
            storage_log "Waiting $backoff seconds before next attempt..."
            sleep $backoff
        fi

        attempt=$((attempt + 1))
    done

    storage_log "ERROR: Upload failed after $STORAGE_MAX_RETRIES attempts"
    return 1
}

# Download a file from remote storage
# Usage: storage_download <remote_relative_path> <local_file>
storage_download() {
    local remote_path="$1"
    local local_file="$2"

    local remote=$(_storage_remote_path "$remote_path")
    local rclone_flags=$(_storage_rclone_flags)
    local backend=$(storage_get_backend)

    storage_log "Downloading from $backend storage"
    storage_log "Source: $remote"
    storage_log "Destination: $local_file"

    _storage_export_credentials
    # shellcheck disable=SC2086
    if rclone copyto "$remote" "$local_file" \
        --config="" \
        --log-level=INFO \
        $rclone_flags; then
        storage_log "Download completed successfully: $local_file"
        return 0
    else
        storage_log "ERROR: Download failed"
        return 1
    fi
}

# List objects in remote storage (outputs JSON lines via rclone lsjson)
# Usage: storage_list <remote_relative_prefix>
# Output format (one per line): DATE SIZE PATH
#   DATE: YYYY-MM-DD HH:MM:SS
#   SIZE: size in bytes
#   PATH: full key/path relative to bucket/container
storage_list() {
    local prefix="$1"

    local remote_root=$(_storage_remote_root)
    local rclone_flags=$(_storage_rclone_flags)
    local backend=$(storage_get_backend)

    storage_log "Listing objects in $backend storage at: $prefix"

    # Use rclone lsjson for structured output, then normalize with jq
    _storage_export_credentials
    # shellcheck disable=SC2086
    rclone lsjson "$remote_root/$prefix" \
        --config="" \
        --recursive \
        --log-level=ERROR \
        $rclone_flags \
    | jq -r '.[] | select(.IsDir == false) | "\(.ModTime | split(".")[0] | gsub("T"; " "))  \(.Size)  '"$prefix"'\(.Path)"'

    return ${PIPESTATUS[0]:-$?}
}

# Delete a file from remote storage
# Usage: storage_delete <remote_relative_path>
storage_delete() {
    local remote_path="$1"

    local remote=$(_storage_remote_path "$remote_path")
    local rclone_flags=$(_storage_rclone_flags)
    local backend=$(storage_get_backend)

    storage_log "Deleting from $backend storage: $remote"

    _storage_export_credentials
    # shellcheck disable=SC2086
    if rclone deletefile "$remote" \
        --config="" \
        --log-level=INFO \
        $rclone_flags; then
        storage_log "Delete completed successfully: $remote"
        return 0
    else
        storage_log "ERROR: Delete failed: $remote"
        return 1
    fi
}

# Get a human-readable display path for logging
# Usage: storage_display_path <relative_path>
storage_display_path() {
    local relative_path="$1"
    local backend=$(storage_get_backend)

    case "$backend" in
        s3)    echo "s3://${S3_BUCKET}/${relative_path}" ;;
        azure) echo "azure://${AZURE_STORAGE_CONTAINER}/${relative_path}" ;;
    esac
}

# ---------------------------------------------------------------------------
# Integrity: SHA-256 sidecar (<object>.sha256) next to every dump
# ---------------------------------------------------------------------------

# Upload "<sha256>  <file name>" as <remote_relative_path>.sha256
# Usage: storage_upload_checksum <local_file> <remote_relative_path>
storage_upload_checksum() {
    local file_path="$1"
    local remote_path="$2"
    local sidecar="${file_path}.sha256"

    if ! sha256sum "$file_path" | awk -v n="${file_path##*/}" '{print $1 "  " n}' > "$sidecar"; then
        storage_log "ERROR: Unable to compute SHA-256 of $file_path"
        rm -f "$sidecar"
        return 1
    fi
    storage_log "SHA-256: $(awk '{print $1}' "$sidecar")"
    if ! storage_upload "$sidecar" "${remote_path}.sha256"; then
        rm -f "$sidecar"
        return 1
    fi
    rm -f "$sidecar"
}

# Verify a downloaded dump against <remote_relative_path>.sha256.
# Returns 0 = verified, 1 = mismatch or error, 2 = no sidecar in the storage (dumps taken before it existed)
# Usage: storage_verify_checksum <remote_relative_path> <local_file>
storage_verify_checksum() {
    local remote_path="$1"
    local local_file="$2"
    local sidecar="${local_file}.sha256"
    local expected actual

    # rclone copyto exits 0 when the source object does not exist: check the local file too
    rm -f "$sidecar"
    if ! storage_download "${remote_path}.sha256" "$sidecar" >/dev/null 2>&1 || [ ! -s "$sidecar" ]; then
        rm -f "$sidecar"
        return 2
    fi
    expected=$(awk 'NR==1 {print $1}' "$sidecar")
    rm -f "$sidecar"
    if ! [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        storage_log "ERROR: Malformed checksum file ${remote_path}.sha256"
        return 1
    fi
    actual=$(sha256sum "$local_file" | awk '{print $1}')
    if [ "$actual" != "$expected" ]; then
        storage_log "ERROR: SHA-256 mismatch for $remote_path (expected $expected, got $actual)"
        return 1
    fi
    storage_log "SHA-256 verified: $actual"
    return 0
}

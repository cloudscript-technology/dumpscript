#!/bin/bash
set -e

# Script to send notifications to Slack via webhook
# Requires the following environment variables:
# SLACK_WEBHOOK_URL - Slack webhook URL
# SLACK_CHANNEL (optional) - Specific channel to send the message
# SLACK_USERNAME (optional) - Username that will appear as sender

# Append helper for environment info blocks
append_env_info() {
    local label="$1"
    local value="$2"

    if [ -n "$value" ]; then
        if [ -n "$env_info" ]; then
            env_info="${env_info}\n"
        fi
        env_info="${env_info}${label}: ${value}"
    fi
}

# Function to send failure notification
send_failure_notification() {
    local error_message="$1"
    local context="$2"
    local timestamp=$(date -u +"%Y-%m-%d %H:%M:%S UTC")
    local ts_epoch=$(date +%s)
    local hostname=$(hostname)
    
    if [ -z "$SLACK_WEBHOOK_URL" ]; then
        echo "Warning: SLACK_WEBHOOK_URL not configured. Skipping Slack notification."
        return 0
    fi
    
    # Prepare context data
    local env_info=""
    append_env_info "Database Type" "$DB_TYPE"
    # Internal hostnames stay out of Slack unless SLACK_INCLUDE_DB_HOST=true
    [ "${SLACK_INCLUDE_DB_HOST:-false}" = "true" ] && append_env_info "Database Host" "$DB_HOST"
    append_env_info "Database Name" "$DB_NAME"
    append_env_info "Backup Frequency" "$PERIODICITY"
    append_env_info "S3 Bucket" "$S3_BUCKET"
    
    # Construir payload JSON
    local payload
    payload=$(jq -n \
        --arg channel "${SLACK_CHANNEL:-#alerts}" \
        --arg username "${SLACK_USERNAME:-DumpScript Bot}" \
        --arg error "$error_message" \
        --arg context "$context" \
        --arg env "$env_info" \
        --arg timestamp "$timestamp" \
        --arg hostname "$hostname" \
        --argjson ts "$ts_epoch" \
        '{
            channel: $channel,
            username: $username,
            icon_emoji: ":warning:",
            attachments: [
                {
                    color: "danger",
                    fallback: ("Database Backup Failed: " + $error),
                    title: ":exclamation: Database Backup Failure",
                    fields: [
                        {title: "Error", value: $error, short: false},
                        {title: "Context", value: $context, short: false},
                        {title: "Environment Details", value: ($env // ""), short: false},
                        {title: "Timestamp", value: $timestamp, short: true},
                        {title: "Hostname", value: $hostname, short: true}
                    ],
                    footer: "DumpScript Monitoring",
                    ts: $ts
                }
            ]
        }'
    )
    
    echo "Sending Slack notification..."
    
    # Send to Slack
    if printf 'url = "%s"\n' "$SLACK_WEBHOOK_URL" | curl -s -K - -X POST \
        -H 'Content-type: application/json' \
        --data "$payload" > /dev/null; then
        echo "Slack notification sent successfully."
    else
        echo "Failed to send Slack notification."
        return 1
    fi
}

# Function to send success notification (optional)
send_success_notification() {
    local s3_path="$1"
    local dump_size="$2"
    local timestamp=$(date -u +"%Y-%m-%d %H:%M:%S UTC")
    local ts_epoch=$(date +%s)
    local hostname=$(hostname)
    
    if [ -z "$SLACK_WEBHOOK_URL" ]; then
        echo "Warning: SLACK_WEBHOOK_URL not configured. Skipping Slack notification."
        return 0
    fi
    
    # Only send success notification if SLACK_NOTIFY_SUCCESS is enabled
    if [ "$SLACK_NOTIFY_SUCCESS" != "true" ]; then
        return 0
    fi
    
    # Prepare context data
    local env_info=""
    append_env_info "Database Type" "$DB_TYPE"
    # Internal hostnames stay out of Slack unless SLACK_INCLUDE_DB_HOST=true
    [ "${SLACK_INCLUDE_DB_HOST:-false}" = "true" ] && append_env_info "Database Host" "$DB_HOST"
    append_env_info "Database Name" "$DB_NAME"
    append_env_info "Backup Frequency" "$PERIODICITY"
    
    # Construir payload JSON
    local payload
    payload=$(jq -n \
        --arg channel "${SLACK_CHANNEL:-#alerts}" \
        --arg username "${SLACK_USERNAME:-DumpScript Bot}" \
        --arg s3_path "$s3_path" \
        --arg dump_size "$dump_size" \
        --arg env "$env_info" \
        --arg timestamp "$timestamp" \
        --arg hostname "$hostname" \
        --argjson ts "$ts_epoch" \
        '{
            channel: $channel,
            username: $username,
            icon_emoji: ":white_check_mark:",
            attachments: [
                {
                    color: "good",
                    fallback: "Database Backup Completed Successfully",
                    title: ":heavy_check_mark: Database Backup Completed",
                    fields: [
                        {title: "S3 Location", value: $s3_path, short: false},
                        {title: "Backup Size", value: ($dump_size + " bytes"), short: true},
                        {title: "Environment Details", value: ($env // ""), short: false},
                        {title: "Timestamp", value: $timestamp, short: true},
                        {title: "Hostname", value: $hostname, short: true}
                    ],
                    footer: "DumpScript Monitoring",
                    ts: $ts
                }
            ]
        }'
    )
    
    echo "Sending Slack success notification..."
    
    # Send to Slack
    if printf 'url = "%s"\n' "$SLACK_WEBHOOK_URL" | curl -s -K - -X POST \
        -H 'Content-type: application/json' \
        --data "$payload" > /dev/null; then
        echo "Slack success notification sent successfully."
    else
        echo "Failed to send Slack success notification."
        return 1
    fi
}

# Allow the script to be used as a function or executed directly
case "$1" in
    "failure")
        send_failure_notification "$2" "$3"
        ;;
    "success")
        send_success_notification "$2" "$3"
        ;;
    *)
        echo "Usage: $0 {failure|success} <message> [context]"
        echo "  failure: Send failure notification with error message and context"
        echo "  success: Send success notification with S3 path and dump size"
        exit 1
        ;;
esac 

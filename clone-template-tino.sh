#!/bin/bash

# Clone WordPress sites on Tino stack (path: /home/<domain>/public_html)
#
# Usage:
#   ./clone-template-tino.sh <domain1> [domain2 ...]
#   ./clone-template-tino.sh --file backup.wpress <domain1> [domain2 ...]
#   ./clone-template-tino.sh <domain1> [domain2 ...] backup.wpress
#
# Prerequisites per domain:
#   - Site already exists at /home/<domain>/public_html
#   - wp-config.php present at /home/<domain>/public_html/wp-config.php
#   - all-in-one-wp-migration-url-extension.zip in the same directory as this script

set -o pipefail

SCRIPT_DIR="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"
EXTENSION_ZIP="$SCRIPT_DIR/all-in-one-wp-migration-url-extension.zip"
WP_CLI="/usr/local/bin/wp"
WPRESS_FILE=""
BACKUP_SOURCE=""
DOMAINS=()
SUCCESS_DOMAINS=()
FAILED_DOMAINS=()

usage() {
    cat <<EOF
Usage:
  $0 <domain1> [domain2 ...]
  $0 --file backup.wpress <domain1> [domain2 ...]
  $0 <domain1> [domain2 ...] backup.wpress

Examples:
  $0 site1.com site2.com site3.com
  $0 --file template.wpress site1.com site2.com
  $0 site1.com template.wpress

Notes:
  - If no backup file is provided, the script auto-detects a .wpress file
    in the script directory (prompts if multiple found).
  - The same backup is restored to every domain listed.
  - Sites must already exist with wp-config.php in place.
EOF
}

error_exit() {
    echo "Error: $1"
    exit 1
}

is_domain() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}

is_wpress_arg() {
    local value="$1"
    [[ "$value" == *.wpress ]] || [ -f "$value" ] || [ -f "$SCRIPT_DIR/$value" ]
}

parse_args() {
    if [ "$#" -lt 1 ]; then
        usage
        exit 1
    fi

    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            -f|--file|--wpress)
                shift
                [ -n "$1" ] || error_exit "Missing .wpress file after --file"
                WPRESS_FILE="$1"
                ;;
            --)
                shift
                while [ "$#" -gt 0 ]; do
                    DOMAINS+=("$1")
                    shift
                done
                break
                ;;
            -*)
                usage
                error_exit "Unknown option: $1"
                ;;
            *)
                DOMAINS+=("$1")
                ;;
        esac
        shift
    done

    # Check if the last arg looks like a .wpress file (trailing-arg form)
    if [ -z "$WPRESS_FILE" ] && [ "${#DOMAINS[@]}" -gt 1 ]; then
        local last_index=$((${#DOMAINS[@]} - 1))
        local last_arg="${DOMAINS[$last_index]}"
        if is_wpress_arg "$last_arg"; then
            WPRESS_FILE="$last_arg"
            unset "DOMAINS[$last_index]"
            DOMAINS=("${DOMAINS[@]}")
        fi
    fi

    [ "${#DOMAINS[@]}" -gt 0 ] || error_exit "No domain provided"

    local domain
    for domain in "${DOMAINS[@]}"; do
        is_domain "$domain" || error_exit "Invalid domain: $domain"
    done
}

resolve_wpress_file() {
    local candidate="$1"
    if [ -f "$candidate" ]; then
        readlink -f "$candidate"
        return
    fi
    if [ -f "$SCRIPT_DIR/$candidate" ]; then
        readlink -f "$SCRIPT_DIR/$candidate"
        return
    fi
    return 1
}

choose_local_wpress_file() {
    local files=()
    mapfile -t files < <(find "$SCRIPT_DIR" -maxdepth 1 -name "*.wpress" -type f | sort)

    if [ "${#files[@]}" -eq 0 ]; then
        echo "Error: No .wpress file found in $SCRIPT_DIR"
        echo "Please place a .wpress backup file in the script directory or use --file backup.wpress"
        exit 1
    fi

    if [ "${#files[@]}" -eq 1 ]; then
        BACKUP_SOURCE="${files[0]}"
        echo "Found backup file: $(basename "$BACKUP_SOURCE")"
        return
    fi

    if [ ! -t 0 ]; then
        echo "Error: Multiple .wpress files found in $SCRIPT_DIR"
        echo "Please choose one explicitly: $0 --file backup.wpress ${DOMAINS[*]}"
        exit 1
    fi

    echo "Multiple .wpress files found:"
    local index
    for index in "${!files[@]}"; do
        echo "  $((index + 1)). $(basename "${files[$index]}")"
    done

    local choice
    while true; do
        read -rp "Choose backup file [1-${#files[@]}]: " choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#files[@]}" ]; then
            BACKUP_SOURCE="${files[$((choice - 1))]}"
            echo "Selected: $(basename "$BACKUP_SOURCE")"
            return
        fi
        echo "Invalid choice. Enter a number from 1 to ${#files[@]}."
    done
}

prepare_backup_source() {
    if [ -n "$WPRESS_FILE" ]; then
        BACKUP_SOURCE="$(resolve_wpress_file "$WPRESS_FILE")" \
            || error_exit "Backup file not found: $WPRESS_FILE"
        [[ "$BACKUP_SOURCE" == *.wpress ]] \
            || error_exit "Backup file must end with .wpress: $BACKUP_SOURCE"
        echo "Using backup file: $(basename "$BACKUP_SOURCE")"
        return
    fi

    choose_local_wpress_file
}

fail_domain() {
    local domain="$1"
    local message="$2"
    local temp_dir="/tmp/wp-restore-${domain}"
    echo "Error: $message"
    rm -rf "$temp_dir"
    return 1
}

restore_domain() {
    local DOMAIN="$1"
    local BACKUP_FILE="${DOMAIN}.wpress"
    local TEMP_DIR="/tmp/wp-restore-${DOMAIN}"
    local WP_PATH="/home/${DOMAIN}/public_html"
    local UPLOAD_DIR="${WP_PATH}/wp-content/ai1wm-backups"
    local OWNER_GROUP
    local EXT_DIR

    echo ""
    echo "=========================================="
    echo "Restoring domain: $DOMAIN"
    echo "=========================================="

    echo "[1/6] Preparing backup file..."
    rm -rf "$TEMP_DIR"
    mkdir -p "$TEMP_DIR" || return 1
    cp "$BACKUP_SOURCE" "$TEMP_DIR/$BACKUP_FILE" \
        || { fail_domain "$DOMAIN" "Failed to copy backup file to temp dir"; return 1; }
    echo "Backup prepared: $BACKUP_FILE"

    echo "[2/6] Checking WordPress site..."
    if [ ! -d "$WP_PATH" ]; then
        fail_domain "$DOMAIN" "Site docroot not found at $WP_PATH"
        return 1
    fi
    if [ ! -f "$WP_PATH/wp-config.php" ]; then
        fail_domain "$DOMAIN" "wp-config.php not found at $WP_PATH/wp-config.php"
        return 1
    fi
    OWNER_GROUP="$(stat -c "%U:%G" "$WP_PATH")" \
        || { fail_domain "$DOMAIN" "Failed to detect owner of $WP_PATH"; return 1; }
    echo "Site found. Owner: $OWNER_GROUP"

    echo "[3/6] Installing All-in-One WP Migration plugin..."
    cd "$WP_PATH" || { fail_domain "$DOMAIN" "Cannot cd into $WP_PATH"; return 1; }
    $WP_CLI plugin delete --all --allow-root 2>/dev/null || true
    $WP_CLI plugin install all-in-one-wp-migration --activate --allow-root
    if [ $? -ne 0 ]; then
        fail_domain "$DOMAIN" "Failed to install All-in-One WP Migration plugin"
        return 1
    fi
    chown -R "$OWNER_GROUP" "$WP_PATH/wp-content/plugins/all-in-one-wp-migration/"
    chmod -R 755 "$WP_PATH/wp-content/plugins/all-in-one-wp-migration/"

    echo "[4/6] Installing All-in-One WP Migration URL Extension..."
    if [ ! -f "$EXTENSION_ZIP" ]; then
        fail_domain "$DOMAIN" "Extension zip not found: $EXTENSION_ZIP"
        return 1
    fi
    if $WP_CLI plugin is-active all-in-one-wp-migration-url-extension --allow-root 2>/dev/null; then
        $WP_CLI plugin deactivate all-in-one-wp-migration-url-extension --allow-root
    fi
    $WP_CLI plugin delete all-in-one-wp-migration-url-extension --allow-root 2>/dev/null || true
    $WP_CLI plugin install "$EXTENSION_ZIP" --activate --allow-root
    if [ $? -ne 0 ]; then
        fail_domain "$DOMAIN" "Failed to install URL Extension"
        return 1
    fi
    EXT_DIR="$WP_PATH/wp-content/plugins/all-in-one-wp-migration-url-extension/"
    chown -R "$OWNER_GROUP" "$EXT_DIR"
    chmod -R 755 "$EXT_DIR"

    echo "[5/6] Staging backup file..."
    mkdir -p "$UPLOAD_DIR" || { fail_domain "$DOMAIN" "Failed to create $UPLOAD_DIR"; return 1; }
    cp "$TEMP_DIR/$BACKUP_FILE" "$UPLOAD_DIR/" \
        || { fail_domain "$DOMAIN" "Failed to stage backup file"; return 1; }
    chown -R "$OWNER_GROUP" "$UPLOAD_DIR"
    chmod 755 "$UPLOAD_DIR"
    echo "Backup staged at: $UPLOAD_DIR/$BACKUP_FILE"

    echo "[6/6] Restoring WordPress backup..."
    cd "$WP_PATH" || { fail_domain "$DOMAIN" "Cannot cd into $WP_PATH"; return 1; }
    printf 'y\n' | $WP_CLI ai1wm restore "$BACKUP_FILE" --allow-root
    if [ $? -ne 0 ]; then
        fail_domain "$DOMAIN" "wp ai1wm restore failed"
        return 1
    fi
    echo "Restore completed!"

    echo "Cleaning up staged backup..."
    rm -f "$UPLOAD_DIR/$BACKUP_FILE"

    echo "Resetting permissions..."
    chown -R "$OWNER_GROUP" "$WP_PATH"
    find "$WP_PATH" -type d -exec chmod 755 {} +
    find "$WP_PATH" -type f -exec chmod 644 {} +

    echo "Cleaning up temp files..."
    rm -rf "$TEMP_DIR"

    echo ""
    echo "Done: $DOMAIN"
    echo "WordPress admin: https://$DOMAIN/wp-admin"
    echo "(Use http:// if SSL is not configured)"

    return 0
}

# ── Prerequisites check ────────────────────────────────────────────────────────

parse_args "$@"

echo "=========================================="
echo "WordPress Clone Script (Tino stack)"
echo "Domains: ${DOMAINS[*]}"
echo "Mode: local .wpress backup"
echo "=========================================="

[ -f "$EXTENSION_ZIP" ] \
    || error_exit "URL Extension zip not found: $EXTENSION_ZIP
Please ensure all-in-one-wp-migration-url-extension.zip is in $SCRIPT_DIR"

[ -x "$WP_CLI" ] \
    || error_exit "WP-CLI not found or not executable at $WP_CLI
Install with: ./install-wp-cli.sh"

prepare_backup_source

[ -f "$BACKUP_SOURCE" ] || error_exit "Backup file not readable: $BACKUP_SOURCE"

# ── Main loop ──────────────────────────────────────────────────────────────────

for domain in "${DOMAINS[@]}"; do
    if restore_domain "$domain"; then
        SUCCESS_DOMAINS+=("$domain")
    else
        FAILED_DOMAINS+=("$domain")
    fi
done

# ── Summary ────────────────────────────────────────────────────────────────────

echo ""
echo "=========================================="
echo "RESTORE SUMMARY"
echo "Total: ${#DOMAINS[@]} | Success: ${#SUCCESS_DOMAINS[@]} | Failed: ${#FAILED_DOMAINS[@]}"

if [ "${#SUCCESS_DOMAINS[@]}" -gt 0 ]; then
    printf "Success:"
    for d in "${SUCCESS_DOMAINS[@]}"; do printf " ✓ %s" "$d"; done
    echo ""
fi

if [ "${#FAILED_DOMAINS[@]}" -gt 0 ]; then
    printf "Failed: "
    for d in "${FAILED_DOMAINS[@]}"; do printf " ✗ %s" "$d"; done
    echo ""
fi

echo "=========================================="

[ "${#FAILED_DOMAINS[@]}" -eq 0 ]

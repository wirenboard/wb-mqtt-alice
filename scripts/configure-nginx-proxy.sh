#!/bin/bash
# Script for configuring nginx to work with ATECCx08 on Wiren Board controller
set -e  # exit immediately on first error

PACKET_NAME='wb-mqtt-alice'
SITE_NAME="${PACKET_NAME}-proxy"
SITE_CONFIG="/etc/nginx/sites-available/${SITE_NAME}"
ENABLED_SITE="/etc/nginx/sites-enabled/${SITE_NAME}"
BOARD_REVISION_PATH='/proc/device-tree/wirenboard/board-revision'

ORIGINAL_CERT='/etc/ssl/certs/device_bundle.crt.pem'
TARGET_CERT="/var/lib/${PACKET_NAME}/device_bundle.crt.pem"
CERT_LOCK="/run/${PACKET_NAME}-cert.lock"
CERT_LOCK_TIMEOUT_S=10

NGINX_CONF='/etc/nginx/nginx.conf'
ENGINE_LINE='ssl_engine ateccx08;'
CONFIG_FILE='/usr/share/wb-mqtt-alice/wb-mqtt-alice-server.conf'
CLIENT_CONFIG_FILE='/etc/wb-mqtt-alice-client.conf'

# Global flag to track if any changes were made
CHANGES_MADE='false'
LOG_PREFIX="[${PACKET_NAME} init]"

# WB_ALICE_LOG_LEVEL can be: debug | info | warn | error (or any other value)
# Default: info
WB_ALICE_LOG_LEVEL="${WB_ALICE_LOG_LEVEL:=info}"

log_debug() {
    case "${WB_ALICE_LOG_LEVEL}" in
        debug)
            echo -e "${LOG_PREFIX} ${1}"
        ;;
        *)
            : # silently ignore messages below current log level
        ;;
    esac
}

log_info() {
    case "${WB_ALICE_LOG_LEVEL}" in
        debug|info)
            echo -e "${LOG_PREFIX} ${1}"
        ;;
        *)
            : # silently ignore messages below current log level
        ;;
    esac
}

log_warn() {
    case "${WB_ALICE_LOG_LEVEL}" in
        debug|info|warn)
            echo -e "${LOG_PREFIX} ${1}" >&2
        ;;
        *)
            : # silently ignore messages below current log level
        ;;
    esac
}

# Always print errors regardless of WB_ALICE_LOG_LEVEL to avoid silent failures
log_error() {
    echo -e "${LOG_PREFIX} ${1}" >&2
}

print_bundle_part() {
    awk -v "req_part=${1}" '/BEGIN CERT/{c++} c == req_part { print }'
}

cert_is_valid() {
    (openssl x509 -in "${1}" -noout -subject || true) | grep -q "Production"
}

is_client_enabled() {
    jq -e '.client_enabled == true' "${CLIENT_CONFIG_FILE}" >/dev/null 2>&1
}

# Prepare and validate device certificate bundle for ATECCx08 authentication.
# Creates target certificate by either symlinking to original certificate
# (if valid) or reordering certificate parts for proper chain validation
#
# Parameters:
#   None
#
# Returns:
#   0 - Success (certificate prepared and validated)
# The caller checks that ORIGINAL_CERT exists
prepare_device_cert_bundle() {
    log_debug "Preparing device certificate bundle..."

    mkdir -p "/var/lib/${PACKET_NAME}"

    # Both services prepare the bundle, and the write is not atomic
    exec 9>"${CERT_LOCK}"
    # Waiting forever here would hang the service start, and a held lock means
    # the other service is already preparing the bundle
    if ! flock -w "${CERT_LOCK_TIMEOUT_S}" 9; then
        log_warn 'Another instance is preparing the certificate, skipping'
        exec 9>&-
        return 0
    fi

    # create correct certificate for agent to use
    if [ ! -f "${TARGET_CERT}" ] || ! cert_is_valid "${TARGET_CERT}"; then
        if cert_is_valid "${ORIGINAL_CERT}"; then
            log_debug 'Device cert is OK, reusing it'
            rm -f "${TARGET_CERT}"
            ln -s "${ORIGINAL_CERT}" "${TARGET_CERT}"
        else
            log_info 'Creating new fixed bundle certificate file'
            print_bundle_part 2 < "${ORIGINAL_CERT}" > "${TARGET_CERT}"
            print_bundle_part 1 < "${ORIGINAL_CERT}" >> "${TARGET_CERT}"
        fi
        CHANGES_MADE='true'
    else
        log_debug 'Device cert already valid'
    fi

    exec 9>&-
}

# Add ssl_engine directive to the beginning of nginx.conf main configuration
# file to enable ATECCx08 cryptographic engine support
#
# Parameters:
#   None
#
# Returns:
#   0 - Success (directive added or already exists)
#   1 - Failure (configuration error)
add_ssl_engine_to_nginx() {
    log_debug "Configuring ssl_engine in nginx.conf..."

    local is_nginx_conf_exists=$([ -f "${NGINX_CONF}" ] && echo 'true' || echo 'false')
    if [ "${is_nginx_conf_exists}" = 'false' ]; then
        log_error "File ${NGINX_CONF} not found!"
        return 1
    fi
    
    # Check if directive already exists
    local is_directive_exists=$(grep -q "^ssl_engine ateccx08;" "${NGINX_CONF}" && echo 'true' || echo 'false')
    if [ "${is_directive_exists}" = 'true' ]; then
        log_debug "ssl_engine directive already exists"
        return 0
    fi
    
    # Create backup
    local backup_file="${NGINX_CONF}.backup.$(date +%Y%m%d_%H%M%S)"
    cp "${NGINX_CONF}" "${backup_file}"
    log_debug "Created backup file: ${backup_file}"
    
    # Add directive to the beginning of file
    sed -i "1i ${ENGINE_LINE}" "${NGINX_CONF}"
    log_info "Added ssl_engine directive to ${NGINX_CONF}"

    # Verify configuration
    local is_config_valid=$(nginx -t 2>/dev/null && echo 'true' || echo 'false')
    if [ "${is_config_valid}" = 'false' ]; then
        # Rollback on error
        log_error "nginx configuration error, rolling back..."
        cp "${backup_file}" "${NGINX_CONF}"
        return 1
    fi

    log_info "ssl_engine directive successfully added"
    CHANGES_MADE='true'
    return 0
}

# Setup I2C device permissions for www-data user to allow
# the nginx worker process (www-data) to communicate with the ATECCx08
# cryptographic chip
#
# Parameters:
#   None
#
# Returns:
#   0 - Success (permissions configured correctly)
#   1 - Failure (critical error during configuration)
setup_i2c_permissions() {
    log_debug "Setting up I2C access permissions..."

    # Create group if it doesn't exist
    local is_group_exists=$(getent group hardware-crypto > /dev/null 2>&1 && echo 'true' || echo 'false')
    if [ "${is_group_exists}" = 'false' ]; then
        groupadd hardware-crypto
        CHANGES_MADE='true'
        log_info "Created group hardware-crypto"
    fi

    # Set permissions on I2C devices
    local first_i2c_device=$(ls /dev/i2c-* 2>/dev/null | head -1)
    if [ -z "${first_i2c_device}" ]; then
        log_error "No I2C devices found"
        return 1
    fi
    local current_group=$(stat -c %G "${first_i2c_device}" 2>/dev/null || echo "")
    if [ "${current_group}" != "hardware-crypto" ]; then
        chgrp hardware-crypto /dev/i2c-*
        CHANGES_MADE='true'
        log_info "Set permissions on I2C devices"
    else
        log_debug "I2C devices already have correct group"
    fi

    # Add www-data to group
    local is_user_in_group=$(groups www-data 2>/dev/null | grep -q hardware-crypto && echo 'true' || echo 'false')
    if [ "${is_user_in_group}" = 'false' ]; then
        usermod -a -G hardware-crypto www-data
        log_info "Added user www-data to hardware-crypto group"
        log_warn "nginx restart required for user group changes to take effect"
        CHANGES_MADE='true'
    else
        log_debug "User www-data is already in hardware-crypto group"
    fi

    # Determine I2C bus number based on controller version
    local i2c_bus_number=$(get_i2c_bus_number)
    log_debug "Using I2C bus number: ${i2c_bus_number}"

    # Verify access www-data to I2C
    if sudo -u www-data i2cdetect -y ${i2c_bus_number} &>/dev/null; then
        log_debug "I2C access for www-data verified successfully"
        return 0
    else
        log_warn "Failed to verify I2C access for www-data"
        return 1
    fi
}

# Determine the appropriate I2C bus number based on controller version
# Returns:
#   I2C bus number (2 or 4)
get_i2c_bus_number() {
    # use ATECC path according to device version
    . /usr/lib/wb-utils/wb_env.sh
    wb_source of
    
    # Check if version < 7.0
    if of_machine_match "contactless,imx6ul-wirenboard60"; then
      echo "4"
    else
      echo "2"
    fi
}

# Read server address from configuration file
# Returns server address in format "host:port"
get_server_address_from_conf() {
    if [ ! -f "${CONFIG_FILE}" ]; then
        log_error "Configuration file not found: ${CONFIG_FILE}"
        exit 1
    fi
    
    local server_addr=$(jq -r '.server_address' "${CONFIG_FILE}" 2>/dev/null)
    if [ -z "${server_addr}" ] || [ "${server_addr}" = "null" ]; then
        log_error "Cannot read server_address from ${CONFIG_FILE}"
        log_warn "Dumping full content of ${CONFIG_FILE}:"
        cat "${CONFIG_FILE}" >&2
        exit 1
    fi
    echo "${server_addr}"
}

# Read controller hardware revision from Device Tree
# Returns board revision in format "X.Y" (e.g., "7.4")
get_board_revision() {
    if [ ! -f "${BOARD_REVISION_PATH}" ]; then
        log_error "Board revision file not found: ${BOARD_REVISION_PATH}"
        exit 1
    fi
    
    # Read file content, remove null bytes, extract first two version parts
    local board_revision=$(cat "${BOARD_REVISION_PATH}" | tr -d '\0' | cut -d'.' -f1,2)
    
    if [ -z "${board_revision}" ]; then
        log_error "Cannot read board revision from ${BOARD_REVISION_PATH}"
        exit 1
    fi
    echo "${board_revision}"
}

# Determine the appropriate ATECCx08 key ID based on controller version
# Parameters:
#   $1 - controller version in format "X.Y" (e.g., "7.4")
# Returns:
#   ATECCx08 key ID string
get_key_id() {
    local controller_version="$1"
    local major_version=$(echo "${controller_version}" | cut -d'.' -f1)
    local minor_version=$(echo "${controller_version}" | cut -d'.' -f2)
    
    # Check if version >= 7.0
    if [ "${major_version}" -gt 7 ] || ([ "${major_version}" -eq 7 ] && [ "${minor_version}" -ge 0 ]); then
        echo "ATECCx08:00:02:C0:00"
    else
        echo "ATECCx08:00:04:C0:00"
    fi
}

# Create nginx site configuration block for proxying requests
# to the remote server with client certificate authentication
# using ATECCx08 hardware security module.
#
# Parameters:
#   None
#
# Returns:
#   0 - Success
#   1 - Error occurred
create_site_config() {
    log_debug "Creating site configuration..."

    local controller_version=$(get_board_revision)
    local key_id=$(get_key_id "${controller_version}")

    local server_address=$(get_server_address_from_conf)
    log_info "Server address resolved: ${server_address}"
    if [[ -z "$server_address" ]]; then
        log_error "server_address not set or empty in config"
        return 1
    fi

    # Verify certificate exists
    local cert_path="/var/lib/${PACKET_NAME}/device_bundle.crt.pem"
    if [[ ! -f "$cert_path" ]]; then
        log_error "Certificate not found: $cert_path"
        return 1
    fi

    local server_host=$(echo "${server_address}" | cut -d':' -f1)
    local server_port=$(echo "${server_address}" | cut -d':' -f2)

    # Prepare full config content
    local site_config_content
    site_config_content=$(cat <<EOF
# NGINX configuration for wb-mqtt-alice proxy
# Important official WebSocket proxying reference:
# https://nginx.org/en/docs/http/websocket.html
#
# This config ensures proper handling of WebSocket connections
# and secure client authentication via ATECCx08 hardware key

server {
    # Only the client on this controller uses the proxy
    listen 127.0.0.1:8042;
    server_name localhost;
    access_log /var/log/nginx/${PACKET_NAME}_access.log;
    error_log /var/log/nginx/${PACKET_NAME}_error.log debug;

    location / {
        # Use external DNS to be independent of system settings
        # and prevent problems when there is no internet connection
        resolver 77.88.8.8;

        # Use a variable to prevent NGINX from checking DNS on startup
        set \$alice_host "${server_host}";

        # Required settings - basic proxy configuration
        proxy_pass https://\$alice_host:${server_port};
        proxy_ssl_name \$alice_host;
        proxy_ssl_certificate ${cert_path};
        proxy_ssl_certificate_key engine:ateccx08:${key_id};
        proxy_ssl_server_name on;

        # Specific settings required for WebSocket connections
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";

        # Optional settings - security and performance tuning
        proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
        proxy_ssl_protocols TLSv1.3;
        proxy_ssl_verify on;

        # Max length of the alice.wirenboard.com cert chain that nginx will trust
        # If nginx error log shows "certificate chain too long" - bump this value by 1
        proxy_ssl_verify_depth 2;

        # Off: use hardware key on every TLS handshake
        #      - slower, ~0.7s per handshake
        #      - some old or non-standard servers may work only with "off"
        # On:  reuse TLS session (hardware key only for first handshake)
        #      - faster, ~0.6s per handshake
        #      - reduces chip load and improves stability
        proxy_ssl_session_reuse off;
    }
}
EOF
)

    # If config file does not exist — create it and exit
    if [[ ! -f "${SITE_CONFIG}" ]]; then
        echo "${site_config_content}" > "${SITE_CONFIG}"
        log_info "New site configuration created: ${SITE_CONFIG}"
        CHANGES_MADE='true'
        return 0
    fi

    local tmp_config
    if ! tmp_config=$(mktemp); then
        log_error "Failed to create temporary file"
        return 1
    fi
    echo "${site_config_content}" > "${tmp_config}"

    # Compare existing config with generated one
    # Check - maybe config content (server ip) or syntax changed
    local is_config_different=$(diff -q "${SITE_CONFIG}" "${tmp_config}" >/dev/null && echo 'false' || echo 'true')
    if [[ "${is_config_different}" == 'true' ]]; then
        mv "${tmp_config}" "${SITE_CONFIG}"
        log_info "Existing site configuration updated: ${SITE_CONFIG}"
        CHANGES_MADE='true'
        return 0
    fi
    rm -f "${tmp_config}"

    log_debug "Site configuration is up to date — do nothing"
}

# Enable nginx site by creates symbolic link from sites-available
# to sites-enabled for activate the site configuration
#
# Parameters:
#   None
#
# Returns:
#   0 - Always returns success
enable_site() {
    log_debug "Enabling site..."

    # Check if symlink exists and points to correct target
    if [[ -L "${ENABLED_SITE}" ]] && [[ "$(readlink "${ENABLED_SITE}")" == "${SITE_CONFIG}" ]]; then
        log_debug "Site already enabled and pointing to correct config"
        return 0
    fi

    # Remove old symlink if exists and create new symlink
    rm -f "${ENABLED_SITE}"
    ln -sf "${SITE_CONFIG}" "/etc/nginx/sites-enabled/"
    
    CHANGES_MADE='true'
    log_info "Nginx site enabled"
}

# Disable nginx site by removing it from sites-enabled
#
# Parameters:
#   None
#
# Returns:
#   0 - Always returns success
disable_site() {
    if [[ ! -e "${ENABLED_SITE}" ]] && [[ ! -L "${ENABLED_SITE}" ]]; then
        log_debug "Site already disabled"
        return 0
    fi

    rm -f "${ENABLED_SITE}"
    CHANGES_MADE='true'
    log_info "Nginx site disabled"
}

# Disable the site when the device certificate does not match the ATECCx08 key.
# Such a site breaks the whole nginx configuration, and nginx fails to start
# on the next boot together with the web interface
#
# Parameters:
#   None
#
# Returns:
#   0 - Certificate matches the key or nginx fails for another reason
#   exit 0 - Site was disabled, the client runs without the proxy
disable_site_on_key_mismatch() {
    local test_output
    if test_output=$(nginx -t 2>&1); then
        return 0
    fi
    if ! grep -q 'key values mismatch' <<< "${test_output}"; then
        return 0
    fi

    disable_site
    log_error "Certificate ${TARGET_CERT} does not match the ATECCx08 key, site ${SITE_NAME} disabled:"
    log_error "$(grep 'key values mismatch' <<< "${test_output}")"
    reload_nginx || true
    exit 0
}

# Verify by test configuration and reloads/starts nginx service
# if configuration is valid
#
# Parameters:
#   None
#
# Returns:
#   0 - nginx reloaded successfully
#   1 - Configuration test failed
reload_nginx() {
    log_debug "Checking nginx configuration..."

    local is_config_valid=$(nginx -t 2>/dev/null && echo 'true' || echo 'false')
    if [ "${is_config_valid}" = 'false' ]; then
        log_error "nginx configuration test failed!"
        nginx -t  # Show error to user
        return 1
    fi

    log_info "Nginx configuration is valid, reloading proxy service..."
    local is_nginx_active=$(systemctl is-active nginx >/dev/null 2>&1 && echo 'true' || echo 'false')
    if [ "${is_nginx_active}" = 'true' ]; then
        systemctl reload nginx
        log_info "Nginx reloaded"
    else
        # nginx may have hit its start limit while the configuration was broken
        systemctl reset-failed nginx
        systemctl start nginx
        log_info "Nginx started"
    fi
    return 0
}

main() {
    log_debug "Starting nginx configuration for work with ATECCx08"

    # Check root privileges
    local is_root=$([ "${EUID}" -eq 0 ] && echo 'true' || echo 'false')
    if [ "${is_root}" = 'false' ]; then 
        log_error "This script must be run as root!"
        exit 1
    fi

    # --cert-only prepares the bundle for the config service and leaves nginx alone
    local cert_only='false'
    if [ "${1:-}" = '--cert-only' ]; then
        cert_only='true'
    fi

    # The config service needs the bundle while the integration is still off
    if [ -f "${ORIGINAL_CERT}" ]; then
        prepare_device_cert_bundle
    elif [ "${cert_only}" = 'false' ] && is_client_enabled; then
        log_error 'Cant find device certificate!'
        exit 1
    else
        log_warn 'Cant find device certificate, cloud requests will fail'
    fi

    if [ "${cert_only}" = 'true' ]; then
        exit 0
    fi

    if ! is_client_enabled; then
        log_info "Alice integration is disabled, proxy is not needed"
        # The bundle above is not part of the nginx configuration
        CHANGES_MADE='false'
        disable_site
        if [ "${CHANGES_MADE}" = 'true' ]; then
            reload_nginx || true
        fi
        exit 0
    fi

    if ! add_ssl_engine_to_nginx; then
        log_error "Failed to configure ssl_engine"
        exit 1
    fi

    setup_i2c_permissions
    create_site_config
    enable_site
    disable_site_on_key_mismatch

    # Only reload nginx if any changes were made
    if [ "${CHANGES_MADE}" = 'true' ]; then
        log_info "Detected changes in configuration, applying to Nginx..."
        if ! reload_nginx; then
            exit 1
        fi
    else
        log_debug "No changes made, nginx reload skipped"
        # Still verify configuration is valid
        if ! nginx -t >/dev/null 2>&1; then
            log_warn "nginx configuration test failed, but no changes were made"
        fi
    fi

    log_info "Nginx proxy setup successfully: available at localhost:8042"
}

main "${@}"

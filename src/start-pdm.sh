#!/bin/bash
set -euo pipefail

# ============================================================================
# PDM Multi-Process Entrypoint
# Manages: rsyslog, proxmox-datacenter-privileged-api (root),
#           proxmox-datacenter-api (www-data), and optional VPN daemons
# ============================================================================

cat <<'EOF'
██████╗ ██████╗  ██████╗ ██╗  ██╗███╗   ███╗ ██████╗ ██╗  ██╗
██╔══██╗██╔══██╗██╔═══██╗╚██╗██╔╝████╗ ████║██╔═══██╗╚██╗██╔╝
██████╔╝██████╔╝██║   ██║ ╚███╔╝ ██╔████╔██║██║   ██║ ╚███╔╝
██╔═══╝ ██╔══██╗██║   ██║ ██╔██╗ ██║╚██╔╝██║██║   ██║ ██╔██╗
██║     ██║  ██║╚██████╔╝██╔╝ ██╗██║ ╚═╝ ██║╚██████╔╝██╔╝ ██╗
╚═╝     ╚═╝  ╚═╝ ╚═════╝ ╚═╝  ╚═╝╚═╝     ╚═╝ ╚═════╝ ╚═╝  ╚═╝

██████╗  █████╗ ████████╗ █████╗  ██████╗███████╗███╗   ██╗████████╗███████╗██████╗
██╔══██╗██╔══██╗╚══██╔══╝██╔══██╗██╔════╝██╔════╝████╗  ██║╚══██╔══╝██╔════╝██╔══██╗
██║  ██║███████║   ██║   ███████║██║     █████╗  ██╔██╗ ██║   ██║   █████╗  ██████╔╝
██║  ██║██╔══██║   ██║   ██╔══██║██║     ██╔══╝  ██║╚██╗██║   ██║   ██╔══╝  ██╔══██╗
██████╔╝██║  ██║   ██║   ██║  ██║╚██████╗███████╗██║ ╚████║   ██║   ███████╗██║  ██║
╚═════╝ ╚═╝  ╚═╝   ╚═╝   ╚═╝  ╚═╝ ╚═════╝╚══════╝╚═╝  ╚═══╝   ╚═╝   ╚══════╝╚═╝  ╚═╝

███╗   ███╗ █████╗ ███╗   ██╗ █████╗  ██████╗ ███████╗██████╗
████╗ ████║██╔══██╗████╗  ██║██╔══██╗██╔════╝ ██╔════╝██╔══██╗
██╔████╔██║███████║██╔██╗ ██║███████║██║  ███╗█████╗  ██████╔╝
██║╚██╔╝██║██╔══██║██║╚██╗██║██╔══██║██║   ██║██╔══╝  ██╔══██╗
██║ ╚═╝ ██║██║  ██║██║ ╚████║██║  ██║╚██████╔╝███████╗██║  ██║
╚═╝     ╚═╝╚═╝  ╚═╝╚═╝  ╚═══╝╚═╝  ╚═╝ ╚═════╝ ╚══════╝╚═╝  ╚═╝
EOF

log() { echo "[pdm ($(date '+%Y-%m-%d %H:%M:%S'))] $*"; }
warn() { echo "[pdm ($(date '+%Y-%m-%d %H:%M:%S'))] WARNING: $*"; }

PRIV_API_PID=""
API_PID=""
RSYSLOG_PID=""

cleanup() {
    log "Shutting down PDM services..."

    # Stop in reverse order
    if [[ -n "$API_PID" ]] && kill -0 "$API_PID" 2>/dev/null; then
        log "Stopping proxmox-datacenter-api (PID $API_PID)..."
        kill -TERM "$API_PID" 2>/dev/null || true
    fi

    if [[ -n "$PRIV_API_PID" ]] && kill -0 "$PRIV_API_PID" 2>/dev/null; then
        log "Stopping proxmox-datacenter-privileged-api (PID $PRIV_API_PID)..."
        kill -TERM "$PRIV_API_PID" 2>/dev/null || true
    fi

    if [[ -n "$RSYSLOG_PID" ]] && kill -0 "$RSYSLOG_PID" 2>/dev/null; then
        kill -TERM "$RSYSLOG_PID" 2>/dev/null || true
    fi

    wait
    log "All services stopped."
    exit 0
}

trap cleanup SIGTERM SIGINT

# ============================================================================
# Key Generation (idempotent)
# ============================================================================

KEY_DIR="/etc/proxmox-datacenter-manager/auth"
mkdir -p "$KEY_DIR"

if [[ ! -f "$KEY_DIR/authkey.key" ]]; then
    log "Generating authentication keys..."
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$KEY_DIR/authkey.key" 2>/dev/null
    openssl pkey -in "$KEY_DIR/authkey.key" -pubout -out "$KEY_DIR/authkey.pub" 2>/dev/null
    chmod 640 "$KEY_DIR/authkey.key"
    chmod 644 "$KEY_DIR/authkey.pub"
    chown root:www-data "$KEY_DIR/authkey.key"
    log "Authentication keys generated."
fi

if [[ ! -f "$KEY_DIR/csrf.key" ]]; then
    log "Generating CSRF key..."
    openssl rand -base64 32 > "$KEY_DIR/csrf.key"
    chmod 640 "$KEY_DIR/csrf.key"
    chown root:www-data "$KEY_DIR/csrf.key"
    log "CSRF key generated."
fi

if [[ ! -f "$KEY_DIR/api.key" ]]; then
    log "Generating API key..."
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$KEY_DIR/api.key" 2>/dev/null
    chmod 640 "$KEY_DIR/api.key"
    chown root:www-data "$KEY_DIR/api.key"
    log "API key generated."
fi

if [[ -f "$KEY_DIR/api.key" && ! -f "$KEY_DIR/api.pem" ]]; then
    log "Generating API certificate..."
    openssl req -new -x509 -key "$KEY_DIR/api.key" -out "$KEY_DIR/api.pem" -days 3650 -subj "/CN=Proxmox Datacenter Manager API"
    chmod 640 "$KEY_DIR/api.pem"
    chown root:www-data "$KEY_DIR/api.pem"
    log "API key generated."
fi


# ============================================================================
# Directory Permissions
# ============================================================================

log "Ensuring directory permissions..."
mkdir -p /var/lib/pdm /var/lib/proxmox-datacenter-manager /var/log/proxmox-datacenter-manager /var/log/proxmox-datacenter-manager/api /var/log/proxmox-datacenter-manager/tasks /etc/proxmox-datacenter-manager/access /etc/proxmox-datacenter-manager/acme /etc/proxmox-datacenter-manager/acme/accounts
chown -R www-data:www-data /var/lib/proxmox-datacenter-manager /var/lib/pdm /etc/proxmox-datacenter-manager
chown -R root:www-data /etc/proxmox-datacenter-manager/auth /etc/proxmox-datacenter-manager/access /var/log/proxmox-datacenter-manager /etc/proxmox-datacenter-manager/access
chown -R www-data:www-data /var/log/proxmox-datacenter-manager/api /var/log/proxmox-datacenter-manager/tasks
chown -R root:root /etc/proxmox-datacenter-manager/acme
chmod 1770 /etc/proxmox-datacenter-manager
chmod 750 /etc/proxmox-datacenter-manager/auth /etc/proxmox-datacenter-manager/access
chmod -R 700 /etc/proxmox-datacenter-manager/acme /var/log/proxmox-datacenter-manager/api
chown root:www-data /etc/proxmox-datacenter-manager

# ============================================================================
# Start rsyslog (container logging)
# ============================================================================

log "Starting rsyslog..."
rsyslogd
RSYSLOG_PID=$(cat /var/run/rsyslogd.pid 2>/dev/null || echo "")

# ============================================================================
# Start PDM Services
# ============================================================================

log "Starting proxmox-datacenter-privileged-api..."
/usr/libexec/proxmox/proxmox-datacenter-privileged-api &
PRIV_API_PID=$!

# Wait for the privileged API socket to be ready
log "Waiting for privileged API socket..."
for i in $(seq 1 120); do
    if [[ -S /run/proxmox-datacenter-manager/priv.sock ]]; then
        break
    fi
    sleep 1
done

if [[ ! -S /run/proxmox-datacenter-manager/priv.sock ]]; then
    warn "Privileged API socket not found after 120s, starting API anyway."
fi

log "Starting proxmox-datacenter-api as www-data on port 8443..."
su -s /bin/bash -c "/usr/libexec/proxmox/proxmox-datacenter-api" www-data &
API_PID=$!

log "PDM is running."
log "  Privileged API PID: $PRIV_API_PID"
log "  API PID:            $API_PID"
log "  Web UI:             https://localhost:8443"
log "  Default credentials:"
log "     User:               root"
log "     Password:           pdm"

# ============================================================================
# Wait for processes
# ============================================================================

wait -n "$PRIV_API_PID" "$API_PID" 2>/dev/null || true
log "A PDM process exited unexpectedly. Shutting down..."
cleanup

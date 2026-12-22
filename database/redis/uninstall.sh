#!/bin/bash
# Redis uninstall script (invoked by zap appstore).
# ENV (injected by zapexec): ZAP_PATH ZAPCTL APPS_DIR APP_VERSION
# Option: BACKUP_DATA ("true" backs up then deletes; "false" deletes directly).
set -euo pipefail

source "${ZAP_PATH}/scripts/zap/bash_utils.sh" 2>/dev/null || true
if ! declare -F log_info >/dev/null 2>&1; then
    log_info()  { echo "[info] $*"; }
    log_warn()  { echo "[warn] $*" >&2; }
    log_error() { echo "[error] $*" >&2; }
    log_ok()    { echo "[ok] $*"; }
fi
if ! declare -F is_true >/dev/null 2>&1; then
    is_true() { case "${1:-false}" in true | 1 | yes | on) return 0 ;; *) return 1 ;; esac; }
fi
if ! declare -F ensure_dir >/dev/null 2>&1; then
    ensure_dir() { mkdir -p "$@"; }
fi
if ! declare -F path_under >/dev/null 2>&1; then
    path_under() { case "${1:-}" in "${2:-}"/*) return 0 ;; *) return 1 ;; esac; }
fi
if ! declare -F remove_path >/dev/null 2>&1; then
    remove_path() { [ -n "${1:-}" ] && [ "$1" != "/" ] && rm -rf -- "$1"; }
fi

if [ -z "${APP_VERSION:-}" ] || [ -z "${APPS_DIR:-}" ]; then
    log_error "APP_VERSION / APPS_DIR not injected; cannot determine install dir"
    exit 1
fi

INSTALL_DIR="${APPS_DIR}/redis-${APP_VERSION}"
if ! path_under "${INSTALL_DIR}" "${APPS_DIR}"; then
    log_error "Refusing to remove path outside APPS_DIR: ${INSTALL_DIR}"
    exit 1
fi

log_info "stopping and disabling redis.service"
service_stop_disable redis 2>/dev/null || true
sleep 2

TS="$(date +%Y%m%d%H%M%S)"
BAK_DIR="/root/zap_bak/redis"
if is_true "${BACKUP_DATA:-true}"; then
    log_info "backing up data and config to ${BAK_DIR}"
    if ensure_dir "${BAK_DIR}"; then
        if [ -d /var/lib/redis ]; then
            cp -Rf /var/lib/redis "${BAK_DIR}/data.${TS}" || log_warn "failed to back up /var/lib/redis"
        fi
        if [ -f /etc/redis/redis.conf ]; then
            cp -f /etc/redis/redis.conf "${BAK_DIR}/redis.conf.${TS}" || log_warn "failed to back up redis.conf"
        fi
    else
        log_warn "cannot create ${BAK_DIR}; skipping backup"
    fi
else
    log_info "skip data/config backup (BACKUP_DATA=false)"
fi

# Global symlinks are only removed when they still point into APPS_DIR.
for link in /usr/local/bin/redis-cli /usr/local/bin/redis-server; do
    if [ -L "${link}" ]; then
        target="$(readlink -f "${link}" 2>/dev/null || true)"
        if [ -z "${target}" ] || path_under "${target}" "${APPS_DIR}"; then
            rm -f "${link}"
        else
            log_warn "leaving ${link} -> ${target} (outside APPS_DIR)"
        fi
    fi
done

rm -f /etc/systemd/system/redis.service
if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload 2>/dev/null || true
fi
rm -f /etc/redis/redis.conf
rmdir /etc/redis 2>/dev/null || true

if [ -d /var/lib/redis ]; then
    log_info "removing /var/lib/redis"
    remove_path /var/lib/redis
fi
if [ -d "${INSTALL_DIR}" ]; then
    log_info "removing ${INSTALL_DIR}"
    remove_path "${INSTALL_DIR}"
fi

log_info "removing redis/default credential"
"${ZAPCTL:-/usr/local/zap/zapctl}" cred rm redis default 2>/dev/null || true

log_ok "redis uninstall successful"

#!/bin/bash
# Redis Install Script
# ENV (injected by zapexec): ZAP_PATH ZAPCTL APPS_DIR PKG_PATH APP_PATH
#   APP_VERSION MAJOR_VERSION MINOR_VERSION BUILD_PATH CPU_NUM
# Options: BIND_ADDRESS PORT APPENDONLY MAXMEMORY SET_DEFAULT
set -euo pipefail

# Redis only needs a C compiler and make; avoid pulling in the full web build toolchain.
export ZAP_UBUNTU_DEPS="${ZAP_UBUNTU_DEPS:-build-essential}"
export ZAP_RH_DEPS="${ZAP_RH_DEPS:-gcc make}"
export ZAP_ALPINE_DEPS="${ZAP_ALPINE_DEPS:-build-base}"

source "${ZAP_PATH}/scripts/zap/bash_utils.sh"

is_true() {
    case "${1:-false}" in
        true | 1 | yes | on) return 0 ;;
        *) return 1 ;;
    esac
}

BIND_ADDRESS="${BIND_ADDRESS:-127.0.0.1}"
PORT="${PORT:-6379}"
APPENDONLY="${APPENDONLY:-true}"
MAXMEMORY="${MAXMEMORY:-0}"
SET_DEFAULT="${SET_DEFAULT:-false}"

# Values are written straight into redis.conf; reject anything that could inject a directive.
case "${BIND_ADDRESS}" in
    '' | *[!0-9A-Za-z.:*_-]*) log_error "Invalid BIND_ADDRESS: ${BIND_ADDRESS}"; exit 1 ;;
esac
case "${PORT}" in
    '' | *[!0-9]*) log_error "Invalid PORT: ${PORT}"; exit 1 ;;
esac
if [ "${PORT}" -lt 1 ] || [ "${PORT}" -gt 65535 ]; then
    log_error "PORT must be between 1 and 65535 (got ${PORT})"
    exit 1
fi
case "${MAXMEMORY}" in
    '' | *[!0-9A-Za-z.]*) log_error "Invalid MAXMEMORY: ${MAXMEMORY}"; exit 1 ;;
esac

if app_install_complete; then
    log_error "redis already installed (info.yaml present); uninstall it first"
    exit 1
fi

case "${BUILD_PATH}" in
    "${ZAP_PATH}/data/appstore/runs/"*"/build") ;;
    *) log_error "Abnormal BUILD_PATH (${BUILD_PATH:-unset}); refusing to continue"; exit 1 ;;
esac

prepare_install_env redis || { log_error "failed to prepare install environment"; exit 1; }
if ! command -v make >/dev/null 2>&1; then
    log_error "make not found; install build tools and retry"
    exit 1
fi
if ! command -v cc >/dev/null 2>&1 && ! command -v gcc >/dev/null 2>&1; then
    log_error "no C compiler found; install gcc/build-essential and retry"
    exit 1
fi

INSTALL_DIR="${APPS_DIR}/redis-${APP_VERSION}"
if ! path_under "${INSTALL_DIR}" "${APPS_DIR}"; then
    log_error "Refusing to use install dir outside APPS_DIR: ${INSTALL_DIR}"
    exit 1
fi
if [ -e "${INSTALL_DIR}" ]; then
    # Data lives in /var/lib/redis, so a leftover install tree is safe to replace.
    log_warn "leftover install dir ${INSTALL_DIR}; cleaning up (data in /var/lib/redis is preserved)"
    remove_path "${INSTALL_DIR}"
fi

# ── fetch source: mirror first, then official / GitHub as fallback ──
SRC_TAR="redis-${APP_VERSION}.tar.gz"
cd "${PKG_PATH}"
if [ ! -f "${SRC_TAR}" ]; then
    log_info "downloading redis source: ${SRC_TAR}"
    if ! fetch_file "$(pkg_mirror)/redis/${SRC_TAR}" "${SRC_TAR}" 2; then
        log_warn "mirror download failed; trying download.redis.io"
        if ! fetch_file "https://download.redis.io/releases/${SRC_TAR}" "${SRC_TAR}" 2; then
            log_warn "official download failed; trying GitHub tag archive"
            fetch_file "https://github.com/redis/redis/archive/refs/tags/${APP_VERSION}.tar.gz" "${SRC_TAR}" 2 \
                || { log_error "redis source download failed: ${SRC_TAR}"; exit 1; }
        fi
    fi
fi

BUILD_SRC="${BUILD_PATH}/redis-${APP_VERSION}"
if [ ! -x "${BUILD_SRC}/src/redis-server" ]; then
    remove_path "${BUILD_SRC}"
    extract_archive "${SRC_TAR}" "${BUILD_PATH}" || { log_error "failed to extract ${SRC_TAR}"; exit 1; }
fi
if [ ! -d "${BUILD_SRC}/src" ]; then
    log_error "unexpected source layout: ${BUILD_SRC}/src not found"
    exit 1
fi

# ── build & install ──
# libc malloc avoids vendored jemalloc build issues on musl / unusual toolchains.
log_info "building redis-${APP_VERSION} (MALLOC=libc, BUILD_TLS=no)"
cd "${BUILD_SRC}"
make -j "${CPU_NUM:-$(cpu_count)}" MALLOC=libc BUILD_TLS=no
make install PREFIX="${INSTALL_DIR}" MALLOC=libc BUILD_TLS=no
if [ ! -x "${INSTALL_DIR}/bin/redis-server" ]; then
    log_error "make install did not produce ${INSTALL_DIR}/bin/redis-server"
    exit 1
fi
log_ok "redis binaries installed: ${INSTALL_DIR}"

# ── runtime dirs ──
# /run/redis is normally created by systemd's RuntimeDirectory; create it here too
# so a manual start still works on hosts without systemd.
ensure_dir /etc/redis /var/lib/redis /var/log/redis /run/redis
chown -R redis:redis /var/lib/redis /var/log/redis /run/redis
chmod 0750 /var/lib/redis /var/log/redis

# ── credential (stored encrypted by zapctl, never printed to the log) ──
ZAPCTL_BIN="${ZAPCTL:-/usr/local/zap/zapctl}"
get_or_gen_cred() {
    if ! "${ZAPCTL_BIN}" cred exists redis default >/dev/null 2>&1; then
        log_info "generating and storing redis/default credential" >&2
        "${ZAPCTL_BIN}" cred gen redis default >/dev/null \
            || { log_error "failed to generate redis/default credential" >&2; return 1; }
    fi
    local pass
    pass="$("${ZAPCTL_BIN}" cred show redis default)" \
        || { log_error "failed to read redis/default credential" >&2; return 1; }
    if [ -z "${pass}" ]; then
        log_error "redis/default credential is empty" >&2
        return 1
    fi
    printf '%s' "${pass}"
}
REDIS_PASSWORD="$(get_or_gen_cred)" || exit 1

# ── config: root-owned, readable only by root and the redis service account ──
APPENDONLY_VALUE="no"
if is_true "${APPENDONLY}"; then APPENDONLY_VALUE="yes"; fi
cat > /etc/redis/redis.conf <<EOF
# Generated by ZAP AppStore for redis-${APP_VERSION}
bind ${BIND_ADDRESS}
protected-mode yes
port ${PORT}
unixsocket /run/redis/redis.sock
unixsocketperm 700
daemonize no
supervised no

dir /var/lib/redis
dbfilename dump.rdb
appendonly ${APPENDONLY_VALUE}
appendfilename "appendonly.aof"
save 900 1
save 300 10
save 60 10000

loglevel notice
logfile /var/log/redis/redis-server.log
databases 16
maxclients 10000
maxmemory ${MAXMEMORY}
maxmemory-policy noeviction

requirepass ${REDIS_PASSWORD}
EOF
chown root:redis /etc/redis/redis.conf
chmod 0640 /etc/redis/redis.conf

# ── systemd unit (install dir substituted so upgrades never collide) ──
if command -v systemctl >/dev/null 2>&1; then
    sed "s|__INSTALL_DIR__|${INSTALL_DIR}|g" "${PKG_PATH}/redis.service" > /etc/systemd/system/redis.service
    chmod 0644 /etc/systemd/system/redis.service
    if grep -q '__INSTALL_DIR__' /etc/systemd/system/redis.service; then
        log_error "failed to render redis.service (placeholder not replaced)"
        exit 1
    fi
else
    log_warn "systemd not detected; panel start/stop will be unavailable for this instance"
fi

if is_true "${SET_DEFAULT}"; then
    log_info "creating global symlinks for redis-cli / redis-server"
    ln -sf "${INSTALL_DIR}/bin/redis-cli" /usr/local/bin/redis-cli
    ln -sf "${INSTALL_DIR}/bin/redis-server" /usr/local/bin/redis-server
fi

if command -v systemctl >/dev/null 2>&1; then
    log_info "enabling and starting redis.service"
    systemctl daemon-reload
    systemctl enable redis.service >/dev/null 2>&1 || true
    if ! systemctl start redis.service; then
        log_error "systemctl start redis.service failed; diagnostics:"
        systemctl status redis.service --no-pager -n 20 2>/dev/null || true
        tail -n 30 /var/log/redis/redis-server.log 2>/dev/null || true
        exit 1
    fi

    log_info "waiting for redis readiness (max 60s)"
    READY=0
    for _ in $(seq 1 60); do
        if REDISCLI_AUTH="${REDIS_PASSWORD}" "${INSTALL_DIR}/bin/redis-cli" -s /run/redis/redis.sock ping 2>/dev/null | grep -q PONG; then
            READY=1
            break
        fi
        sleep 1
    done
    if [ "${READY}" -ne 1 ]; then
        log_error "redis did not become ready within 60s; last log lines:"
        tail -n 30 /var/log/redis/redis-server.log 2>/dev/null || true
        exit 1
    fi
fi

# ── register the instance for the panel ──
ensure_dir "${APP_PATH}"
cat > "${APP_PATH}/info.yaml" <<EOF
svc_name: redis
instance: redis-${APP_VERSION}
install_dir: ${INSTALL_DIR}
version: ${APP_VERSION}
config_file: /etc/redis/redis.conf
config_files:
  - path: /etc/redis/redis.conf
    label: redis.conf
log_files:
  - /var/log/redis/redis-server.log
expose:
  - tcp:${BIND_ADDRESS}:${PORT}
  - unix:/run/redis/redis.sock
tags:
  - database
  - cache
  - kv
EOF

log_ok "redis-${APP_VERSION} install complete (${INSTALL_DIR})"

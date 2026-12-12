#!/usr/bin/env bash
set -Eeuo pipefail

CUR_USER=${SUDO_USER:-$(whoami)}
HOME_PATH=$(getent passwd "${CUR_USER}" | cut -d: -f6)
CUR_GROUP=$(id -gn "${CUR_USER}")
SCRIPT_PATH=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
SCRIPT_NAME=$(basename "$(readlink -f "${BASH_SOURCE[0]}")")
HOSTNAME=$(hostname)
source "${SCRIPT_PATH}/../logging.sh"

TEMPLATE=${SCRIPT_PATH}/xray_config.json
XRAY_CONFIG_PATH=/usr/local/etc/xray
XRAY_CONFIG=${XRAY_CONFIG_PATH}/config.json
XRAY_LOG_PATH=/var/log/xray
XRAY=/usr/local/bin/xray
SERVICE_OVERRIDE_DIR=/etc/systemd/system/xray.service.d
SERVICE_OVERRIDE=${SERVICE_OVERRIDE_DIR}/20-run-as-current-user.conf
INSTALLER=https://github.com/XTLS/Xray-install/raw/main/install-release.sh

function help() {
    log_error "Usage: ${SCRIPT_NAME} install SITE_NAME | uninstall"
    exit 1
}

function uninstall_xray() {
    if [[ ! -x ${XRAY} ]]; then
        log_info "xray is not installed yet"
        return 0
    fi

    log_info "uninstalling xray..."
    command -v curl > /dev/null 2>&1 || log_fatal "curl is required to uninstall xray"

    local tmp
    tmp=$(mktemp)
    trap 'rm -f "${tmp}"' EXIT
    curl -fsSL "${INSTALLER}" -o "${tmp}"
    log_exec "bash \"${tmp}\" remove"
    log_info "xray uninstallation completed successfully"
}

if [[ ${EUID} -ne 0 ]]; then
    exec sudo -E bash "${BASH_SOURCE[0]}" "$@"
fi

if [[ $# -eq 1 && ${1} == uninstall ]]; then
    log_info "stopping xray service..."
    systemctl disable --now xray > /dev/null 2>&1 || true

    log_info "removing xray service user override..."
    rm -f "${SERVICE_OVERRIDE}"
    systemctl daemon-reload

    uninstall_xray
    exit 0
fi

if [[ $# -ne 2 || ${1} != install ]]; then
    help
fi

SITE_NAME=${2}
CERT_FILE=${HOME_PATH}/cert/${SITE_NAME}.fullchain.pem
KEY_FILE=${HOME_PATH}/cert/${SITE_NAME}.privkey.pem

log_info "checking xray installation requirements..."
if [[ ! -s ${CERT_FILE} || ! -s ${KEY_FILE} ]]; then
    log_fatal "Missing TLS certificate or private key: ${CERT_FILE}, ${KEY_FILE}"
fi

for dependency in curl openssl python3; do
    if ! command -v "${dependency}" > /dev/null 2>&1; then
        log_fatal "Required command not found: ${dependency}"
    fi
done

### Install xray
log_info "installing xray..."
if [[ ! -x ${XRAY} ]]; then
    tmp=$(mktemp)
    trap 'rm -f "${tmp}"' EXIT
    log_info "Downloading Xray installation script..."
    curl -fsSL "${INSTALLER}" -o "${tmp}"
    log_exec "bash \"${tmp}\" install"
fi

### Generate xray credentials
log_info "generating xray credentials..."
UUID=$("${XRAY}" uuid)
read -p "Enter uuid: " UUID
KEYS=$("${XRAY}" x25519)
KEYS="PrivateKey: EPucbry6-4FxxZJaO5vLuwid10DL9fRB_kuzo5qHD2Y
Password (PublicKey): eQCpXqhLVmsgJ_i0p3Pgj_zoX8IZkFMe2EVwnTzj6WI
Hash32: z0nMshWRy_9nTH2ZKdlWIaOb8XhW23jLrIFvmAWbebY"
PRIVATE=$(awk -F': *' '/^PrivateKey:/ {print $2; exit}' <<< "${KEYS}")
PUBLIC=$(grep -oP '\(PublicKey\):\s*\K\S+' <<< "${KEYS}")
SHORT_ID=$(openssl rand -hex 8)
SHORT_ID="2041f65d02122ad8"
HY2_PASSWORD=$(openssl rand -hex 24)
HY2_PREFIX="$(echo ${UUID} | sed 's|-||g')"
HY2_PASSWORD="${HY2_PREFIX}${SHORT_ID}"

if [[ -z ${PRIVATE} || -z ${PUBLIC} ]]; then
    log_fatal "Xray x25519 key generation failed"
fi

### Configure xray
log_info "configuring xray..."
log_exec "install -d -o \"${CUR_USER}\" -g \"${CUR_GROUP}\" -m 0755 ${XRAY_CONFIG_PATH}"
log_exec "install -d -o \"${CUR_USER}\" -g \"${CUR_GROUP}\" -m 0750 ${XRAY_LOG_PATH}"

export UUID PRIVATE SHORT_ID HY2_PASSWORD CERT_FILE KEY_FILE
python3 - "${TEMPLATE}" "${XRAY_CONFIG}" <<'PY'
import json
import os
import sys

with open(sys.argv[1], encoding="utf-8") as config_file:
    config = json.load(config_file)

replacements = {
    "__UUID__": os.environ["UUID"],
    "__REALITY_PRIVATE_KEY__": os.environ["PRIVATE"],
    "__REALITY_SHORT_ID__": os.environ["SHORT_ID"],
    "__HY2_PASSWORD__": os.environ["HY2_PASSWORD"],
    "__CERT_FILE__": os.environ["CERT_FILE"],
    "__KEY_FILE__": os.environ["KEY_FILE"],
}


def replace_placeholders(value):
    if isinstance(value, dict):
        return {key: replace_placeholders(item) for key, item in value.items()}
    if isinstance(value, list):
        return [replace_placeholders(item) for item in value]
    if isinstance(value, str):
        for placeholder, replacement in replacements.items():
            value = value.replace(placeholder, replacement)
    return value


config = replace_placeholders(config)
with open(sys.argv[2], "w", encoding="utf-8") as config_file:
    json.dump(config, config_file, indent=2)
    config_file.write("\n")
PY

log_exec "chown \"${CUR_USER}:${CUR_GROUP}\" \"${XRAY_CONFIG}\""
log_exec "chmod 0600 \"${XRAY_CONFIG}\""
log_exec "touch ${XRAY_LOG_PATH}/access.log"
log_exec "touch ${XRAY_LOG_PATH}/error.log"
log_exec "chown -R \"${CUR_USER}:${CUR_GROUP}\" ${XRAY_LOG_PATH}"
log_exec "chmod 0600 ${XRAY_LOG_PATH}/access.log"
log_exec "chmod 0600 ${XRAY_LOG_PATH}/error.log"

### Run xray as the current user
log_info "configuring xray service user..."
log_exec "install -d -m 0755 \"${SERVICE_OVERRIDE_DIR}\""

cat > "${SERVICE_OVERRIDE}" <<EOF
[Service]
User=${CUR_USER}
Group=${CUR_GROUP}
EOF

log_exec "chmod 0644 \"${SERVICE_OVERRIDE}\""
log_exec "systemctl daemon-reload"

### Validate and start xray
log_info "validating xray configuration..."
log_exec "${XRAY} run -test -config \"${XRAY_CONFIG}\""
log_exec "systemctl enable xray"
log_exec "systemctl restart xray"
log_info "xray installation completed successfully"

printf '%s\n' "VLESS + REALITY + Vision
  Address: ${SITE_NAME}
  Port: TCP/9990
  UUID: ${UUID}
  SNI: www.microsoft.com
  Public key: ${PUBLIC}
  Short ID: ${SHORT_ID}
  Link: vless://${UUID}@${SITE_NAME}:9990?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.microsoft.com&fp=chrome&pbk=${PUBLIC}&sid=${SHORT_ID}&type=tcp#${HOSTNAME}_VLESS-Reality

Hysteria2
  Address: ${SITE_NAME}
  Port: UDP/9999
  Password: ${HY2_PASSWORD}
  Link: hysteria2://${HY2_PASSWORD}@${SITE_NAME}:9999/?sni=${SITE_NAME}&alpn=h3#${HOSTNAME}_Hysteria2"

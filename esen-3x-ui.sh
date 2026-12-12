#!/usr/bin/env bash
# ============================================================================
# ESEN 3X-UI 一键安装脚本（自有干净版 v1.0，2026-12-12）
#
# 与第三方 diandongyun 脚本的区别：
#   - 删除了 upload_config() 外传函数，不下载、不运行任何不明二进制程序
#   - 只从 3X-UI 官方仓库 MHSanaei/3x-ui 下载发布包，并校验官方 .sha256
#   - 不关闭 TLS 证书校验，不固定旧版本（默认装官方最新稳定版）
#   - 不重置防火墙：只在防火墙已启用时追加放行面板/节点端口，避免锁死 SSH
#   - 升级前自动备份旧程序和数据库；已有面板配置默认保留，不重置账号
#
# 回传（可选，默认关闭）：
#   REPORT_MODE=telegram  回传到你自己的 Telegram 机器人（需 TG_BOT_TOKEN/TG_CHAT_ID）
#   REPORT_MODE=webhook   回传到你自己的 HTTPS Webhook（需 REPORT_WEBHOOK_URL）
#   REPORT_INCLUDE_PASSWORD=1 时才在回传内容中包含面板密码，默认不含。
#   警告：不要把 Bot Token / Webhook 密钥写死进公开仓库的脚本里，
#         任何人看到都能冒用。运行时用环境变量传入，或按提示交互输入。
#
# 常用环境变量：
#   XUI_VERSION=v3.12.0        指定版本（默认最新稳定版）
#   PANEL_PORT=23456           指定面板端口（默认随机）
#   NODE_PORT=34567            指定节点端口（默认随机，仅放行防火墙并提示）
#   ENABLE_SELF_SIGNED_SSL=0   关闭自签证书，面板用 HTTP（默认开启自签 HTTPS）
#   OPEN_FIREWALL=0            不动主机防火墙（默认只追加放行，不重置）
#   FORCE_RESET_CONFIG=1       已有安装时也重置面板账号/端口/路径（默认保留）
#
# 本脚本的全部网络请求：
#   1) api.github.com / github.com —— 官方发布包与校验文件
#   2) api.ipify.org / ifconfig.me —— 仅查询本机公网 IP 用于显示访问地址
#   3) 你自己配置的 Telegram / Webhook —— 仅在 REPORT_MODE 开启时
# ============================================================================
set -Eeuo pipefail
umask 077

XUI_VERSION="${XUI_VERSION:-}"
PANEL_PORT="${PANEL_PORT:-}"
NODE_PORT="${NODE_PORT:-}"
ENABLE_SELF_SIGNED_SSL="${ENABLE_SELF_SIGNED_SSL:-1}"
OPEN_FIREWALL="${OPEN_FIREWALL:-1}"
FORCE_RESET_CONFIG="${FORCE_RESET_CONFIG:-0}"
REPORT_MODE="${REPORT_MODE:-none}"
REPORT_INCLUDE_PASSWORD="${REPORT_INCLUDE_PASSWORD:-0}"
TG_BOT_TOKEN="${TG_BOT_TOKEN:-}"
TG_CHAT_ID="${TG_CHAT_ID:-}"
REPORT_WEBHOOK_URL="${REPORT_WEBHOOK_URL:-}"
REPORT_WEBHOOK_TOKEN="${REPORT_WEBHOOK_TOKEN:-}"

log()  { printf '\033[0;36m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[0;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[0;33m[WARN]\033[0m %s\n' "$*"; }
die()  { printf '\033[0;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "请用 root 运行：sudo bash $0"
command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl，本脚本只支持 systemd 系统"
[[ -d /run/systemd/system ]] || die "systemd 未在运行，本脚本只支持 systemd 系统"

# ---------- 系统与架构 ----------
[[ -f /etc/os-release ]] || die "无法识别系统（缺少 /etc/os-release）"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"
OS_LIKE="${ID_LIKE:-}"

case "$(uname -m)" in
  x86_64|x64|amd64)        ARCH="amd64" ;;
  i386|i686|x86)           ARCH="386" ;;
  aarch64|arm64|armv8*)    ARCH="arm64" ;;
  armv7*)                  ARCH="armv7" ;;
  armv6*)                  ARCH="armv6" ;;
  armv5*)                  ARCH="armv5" ;;
  s390x)                   ARCH="s390x" ;;
  *) die "不支持的架构：$(uname -m)" ;;
esac

install_deps() {
  log "安装基础依赖（curl / tar / openssl / ca-certificates）..."
  if [[ "$OS_ID" == "debian" || "$OS_ID" == "ubuntu" || "$OS_LIKE" == *debian* ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl tar openssl ca-certificates iproute2
    OS_FAMILY="debian"
  elif [[ "$OS_ID" =~ ^(centos|rhel|fedora|rocky|almalinux|ol|amzn)$ || "$OS_LIKE" == *rhel* || "$OS_LIKE" == *fedora* ]]; then
    if command -v dnf >/dev/null 2>&1; then
      dnf install -y -q curl tar openssl ca-certificates iproute
    else
      yum install -y -q curl tar openssl ca-certificates iproute
    fi
    OS_FAMILY="rhel"
  else
    die "暂不支持的系统：${OS_ID:-unknown}（支持 Debian/Ubuntu 与 RHEL 家族）"
  fi
}

valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1024 && $1 <= 65535 )); }

random_free_port() {
  local i p
  for i in $(seq 1 50); do
    p=$((10000 + $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % 50000))
    if ! ss -tuln 2>/dev/null | awk '{print $5}' | grep -Eq "[:.]${p}$"; then
      printf '%s' "$p"; return 0
    fi
  done
  die "找不到空闲端口，请用 PANEL_PORT / NODE_PORT 手动指定"
}

get_public_ip() {
  local ip=""
  ip="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || \
    ip="$(curl -fsS --max-time 5 https://ifconfig.me/ip 2>/dev/null || true)"
  if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s' "$ip"
  else
    hostname -I 2>/dev/null | awk '{print $1}'
  fi
}

# ---------- 可选回传（只发到你自己配置的目的地） ----------
prompt_secret() { # $1=提示文字；从终端读取，避免出现在命令历史里
  local value=""
  if [[ -r /dev/tty ]]; then
    read -rsp "$1" value < /dev/tty || true
    printf '\n' > /dev/tty
  fi
  printf '%s' "$value"
}

report_result() { # $1=文本消息  $2=JSON（webhook 用）
  local message="$1" json="$2"
  case "$REPORT_MODE" in
    none|"")
      log "回传未开启（REPORT_MODE=none），面板信息只保存在本机。"
      ;;
    telegram)
      [[ -n "$TG_BOT_TOKEN" ]] || TG_BOT_TOKEN="$(prompt_secret '请输入你的 Telegram Bot Token（输入不回显）: ')"
      [[ -n "$TG_CHAT_ID" ]]   || TG_CHAT_ID="$(prompt_secret '请输入你的 Telegram Chat ID: ')"
      if [[ -z "$TG_BOT_TOKEN" || -z "$TG_CHAT_ID" ]]; then
        warn "Telegram 回传缺少 Token 或 Chat ID，已跳过回传。"
        return 0
      fi
      # Token 通过 curl 配置文件从 stdin 传入，不出现在进程参数里
      if printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TG_BOT_TOKEN" \
           | curl -fsS --max-time 15 -K - \
               --data-urlencode "chat_id=${TG_CHAT_ID}" \
               --data-urlencode "text=${message}" >/dev/null; then
        ok "面板信息已回传到你的 Telegram。"
      else
        warn "Telegram 回传失败（面板本身已安装成功，请保存终端输出）。"
      fi
      ;;
    webhook)
      [[ -n "$REPORT_WEBHOOK_URL" ]] || REPORT_WEBHOOK_URL="$(prompt_secret '请输入你的 Webhook HTTPS 地址: ')"
      if [[ "$REPORT_WEBHOOK_URL" != https://* ]]; then
        warn "Webhook 地址必须是 https:// 开头，已跳过回传。"
        return 0
      fi
      local curl_cfg="url = \"${REPORT_WEBHOOK_URL}\""
      if [[ -n "$REPORT_WEBHOOK_TOKEN" ]]; then
        curl_cfg+=$'\n'"header = \"Authorization: Bearer ${REPORT_WEBHOOK_TOKEN}\""
      fi
      if printf '%s\n' "$curl_cfg" \
           | curl -fsS --max-time 15 -K - \
               -H 'Content-Type: application/json' \
               --data "$json" >/dev/null; then
        ok "面板信息已回传到你的 Webhook。"
      else
        warn "Webhook 回传失败（面板本身已安装成功，请保存终端输出）。"
      fi
      ;;
    *)
      warn "未知的 REPORT_MODE=${REPORT_MODE}（可选 none/telegram/webhook），已跳过回传。"
      ;;
  esac
}

# ---------- 主流程 ----------
install_deps

if [[ -z "$XUI_VERSION" ]]; then
  log "查询官方最新稳定版..."
  XUI_VERSION="$(curl -fsSL --max-time 15 https://api.github.com/repos/MHSanaei/3x-ui/releases/latest \
    | sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
fi
[[ "$XUI_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] || die "版本号无效：${XUI_VERSION:-（空）}，请用 XUI_VERSION=vX.Y.Z 指定"
ok "目标版本：${XUI_VERSION}（架构 ${ARCH}）"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT

ASSET="x-ui-linux-${ARCH}.tar.gz"
BASE_URL="https://github.com/MHSanaei/3x-ui/releases/download/${XUI_VERSION}"
log "从官方仓库下载 ${ASSET} ..."
curl -fL --retry 3 -o "${TMP_DIR}/${ASSET}" "${BASE_URL}/${ASSET}"
curl -fL --retry 3 -o "${TMP_DIR}/${ASSET}.sha256" "${BASE_URL}/${ASSET}.sha256" \
  || die "官方校验文件下载失败，为安全起见中止安装"

EXPECTED="$(grep -Eo '[a-fA-F0-9]{64}' "${TMP_DIR}/${ASSET}.sha256" | head -n1 | tr '[:upper:]' '[:lower:]')"
ACTUAL="$(sha256sum "${TMP_DIR}/${ASSET}" | awk '{print $1}')"
[[ -n "$EXPECTED" && "$EXPECTED" == "$ACTUAL" ]] || die "SHA256 校验不通过，中止安装（文件可能被篡改或下载损坏）"
ok "SHA256 校验通过。"

if tar -tzf "${TMP_DIR}/${ASSET}" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
  die "压缩包内含异常路径，中止安装"
fi
tar -xzf "${TMP_DIR}/${ASSET}" -C "$TMP_DIR"
[[ -x "${TMP_DIR}/x-ui/x-ui" || -f "${TMP_DIR}/x-ui/x-ui" ]] || die "发布包结构异常，未找到 x-ui 主程序"

# 备份旧安装（程序 + 数据库），不直接删除数据
BACKUP_PATHS=()
[[ -d /usr/local/x-ui ]] && BACKUP_PATHS+=("usr/local/x-ui")
[[ -d /etc/x-ui ]] && BACKUP_PATHS+=("etc/x-ui")
if (( ${#BACKUP_PATHS[@]} > 0 )); then
  BACKUP_FILE="/root/x-ui-backup-$(date +%Y%m%d%H%M%S).tar.gz"
  tar -czf "$BACKUP_FILE" -C / "${BACKUP_PATHS[@]}"
  chmod 600 "$BACKUP_FILE"
  ok "旧安装已备份到 ${BACKUP_FILE}"
fi

systemctl stop x-ui >/dev/null 2>&1 || true
rm -rf /usr/local/x-ui
mkdir -p /usr/local /etc/x-ui
cp -a "${TMP_DIR}/x-ui" /usr/local/x-ui
chmod +x /usr/local/x-ui/x-ui
chmod +x /usr/local/x-ui/bin/xray-linux-* 2>/dev/null || true
if [[ -f /usr/local/x-ui/x-ui.sh ]]; then
  chmod +x /usr/local/x-ui/x-ui.sh
  install -m 755 /usr/local/x-ui/x-ui.sh /usr/bin/x-ui
fi
if [[ -f /usr/local/x-ui/x-ui.service ]]; then
  cp -f /usr/local/x-ui/x-ui.service /etc/systemd/system/x-ui.service
elif [[ "$OS_FAMILY" == "debian" && -f /usr/local/x-ui/x-ui.service.debian ]]; then
  cp -f /usr/local/x-ui/x-ui.service.debian /etc/systemd/system/x-ui.service
elif [[ "$OS_FAMILY" == "rhel" && -f /usr/local/x-ui/x-ui.service.rhel ]]; then
  cp -f /usr/local/x-ui/x-ui.service.rhel /etc/systemd/system/x-ui.service
else
  die "发布包里没有适用于本系统的 systemd 服务文件"
fi
chmod 644 /etc/systemd/system/x-ui.service
chmod 700 /etc/x-ui

PUBLIC_IP="$(get_public_ip)"
DISPLAY_IP="${PUBLIC_IP:-<服务器IP>}"
SCHEME="http"
FRESH_CONFIG=0
if [[ ! -f /etc/x-ui/x-ui.db || "$FORCE_RESET_CONFIG" == "1" ]]; then
  FRESH_CONFIG=1
fi

if (( FRESH_CONFIG )); then
  [[ -n "$PANEL_PORT" ]] || PANEL_PORT="$(random_free_port)"
  [[ -n "$NODE_PORT" ]] || NODE_PORT="$(random_free_port)"
  valid_port "$PANEL_PORT" || die "PANEL_PORT 无效：${PANEL_PORT}（需 1024-65535）"
  valid_port "$NODE_PORT" || die "NODE_PORT 无效：${NODE_PORT}（需 1024-65535）"
  [[ "$PANEL_PORT" != "$NODE_PORT" ]] || die "面板端口和节点端口不能相同"

  PANEL_USER="esen$(openssl rand -hex 4)"
  PANEL_PASS="$(openssl rand -hex 12)"
  WEB_PATH="$(openssl rand -hex 9)"

  /usr/local/x-ui/x-ui setting \
    -username "$PANEL_USER" \
    -password "$PANEL_PASS" \
    -port "$PANEL_PORT" \
    -webBasePath "$WEB_PATH" >/dev/null
  ok "已生成随机面板账号、端口和访问路径。"

  if [[ "$ENABLE_SELF_SIGNED_SSL" == "1" ]]; then
    CERT_DIR="/etc/x-ui/cert"
    mkdir -p "$CERT_DIR"; chmod 700 "$CERT_DIR"
    OPENSSL_ARGS=(req -x509 -newkey rsa:2048 -nodes -sha256 -days 825
      -keyout "${CERT_DIR}/panel.key" -out "${CERT_DIR}/panel.crt"
      -subj "/CN=3x-ui-panel")
    if [[ "$PUBLIC_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      OPENSSL_ARGS+=(-addext "subjectAltName=IP:${PUBLIC_IP}")
    fi
    if openssl "${OPENSSL_ARGS[@]}" >/dev/null 2>&1 \
       || openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 825 \
            -keyout "${CERT_DIR}/panel.key" -out "${CERT_DIR}/panel.crt" \
            -subj "/CN=3x-ui-panel" >/dev/null 2>&1; then
      chmod 600 "${CERT_DIR}/panel.key"
      chmod 644 "${CERT_DIR}/panel.crt"
      if /usr/local/x-ui/x-ui cert \
           -webCert "${CERT_DIR}/panel.crt" \
           -webCertKey "${CERT_DIR}/panel.key" >/dev/null 2>&1; then
        SCHEME="https"
        ok "已启用自签 HTTPS（浏览器会提示证书不受信任，属正常现象）。"
      else
        warn "证书路径设置失败，面板将使用 HTTP。"
      fi
    else
      warn "自签证书生成失败，面板将使用 HTTP。"
    fi
  fi
else
  log "检测到已有面板数据库，保留原账号/端口/路径（升级模式）。"
  log "如需重置配置：FORCE_RESET_CONFIG=1 重新运行本脚本。"
fi

# 防火墙：只追加放行，绝不重置、绝不擅自启用
if [[ "$OPEN_FIREWALL" == "1" ]] && (( FRESH_CONFIG )); then
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${PANEL_PORT}/tcp" >/dev/null
    ufw allow "${NODE_PORT}/tcp" >/dev/null
    ufw allow "${NODE_PORT}/udp" >/dev/null
    ok "UFW 已追加放行面板端口 ${PANEL_PORT}/tcp、节点端口 ${NODE_PORT}/tcp+udp（未改动其他规则）。"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${PANEL_PORT}/tcp" >/dev/null
    firewall-cmd --permanent --add-port="${NODE_PORT}/tcp" >/dev/null
    firewall-cmd --permanent --add-port="${NODE_PORT}/udp" >/dev/null
    firewall-cmd --reload >/dev/null
    ok "firewalld 已追加放行面板/节点端口（未改动其他规则）。"
  else
    warn "主机防火墙未启用，本脚本不擅自开启。请在云厂商控制台安全组放行 ${PANEL_PORT}/tcp 和 ${NODE_PORT}/tcp+udp。"
  fi
fi

systemctl daemon-reload
systemctl enable x-ui >/dev/null 2>&1 || true
systemctl restart x-ui
sleep 2
if ! systemctl is-active --quiet x-ui; then
  die "x-ui 服务启动失败，请查看日志：journalctl -u x-ui -n 50 --no-pager"
fi
ok "x-ui 服务运行正常（开机自启已开启）。"

if (( FRESH_CONFIG )); then
  ACCESS_URL="${SCHEME}://${DISPLAY_IP}:${PANEL_PORT}/${WEB_PATH}/"
  HTTP_CODE="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 \
    "${SCHEME}://127.0.0.1:${PANEL_PORT}/${WEB_PATH}/" || echo 000)"
  if [[ "$HTTP_CODE" == "000" ]]; then
    warn "本机访问面板未响应（服务已运行，可能是启动较慢），请稍后打开访问地址确认。"
  else
    ok "本机访问面板正常（HTTP ${HTTP_CODE}）。"
  fi

  INFO_FILE="/root/3x-ui-panel-info.txt"
  {
    printf '3X-UI 面板信息（%s，版本 %s）\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$XUI_VERSION"
    printf '访问地址: %s\n' "$ACCESS_URL"
    printf '用户名: %s\n' "$PANEL_USER"
    printf '密码: %s\n' "$PANEL_PASS"
    printf '面板端口: %s\n' "$PANEL_PORT"
    printf '节点端口(建议): %s (TCP+UDP)\n' "$NODE_PORT"
    printf 'Web路径: %s\n' "$WEB_PATH"
  } > "$INFO_FILE"
  chmod 600 "$INFO_FILE"

  PASS_LINE="密码: 未回传（只保存在服务器 ${INFO_FILE}）"
  PASS_JSON=""
  if [[ "$REPORT_INCLUDE_PASSWORD" == "1" ]]; then
    PASS_LINE="密码: ${PANEL_PASS}"
    PASS_JSON=",\"password\":\"${PANEL_PASS}\""
  fi
  REPORT_MSG="✅ 3X-UI 安装完成（${XUI_VERSION}）
服务器IP: ${DISPLAY_IP}
访问地址: ${ACCESS_URL}
用户名: ${PANEL_USER}
${PASS_LINE}
面板端口: ${PANEL_PORT}
节点端口(建议): ${NODE_PORT} (TCP+UDP)"
  REPORT_JSON="{\"event\":\"3x-ui-installed\",\"version\":\"${XUI_VERSION}\",\"server_ip\":\"${DISPLAY_IP}\",\"access_url\":\"${ACCESS_URL}\",\"username\":\"${PANEL_USER}\"${PASS_JSON},\"panel_port\":${PANEL_PORT},\"node_port\":${NODE_PORT},\"web_path\":\"${WEB_PATH}\"}"
  report_result "$REPORT_MSG" "$REPORT_JSON"

  printf '\n============================================================\n'
  printf '  3X-UI 安装完成（官方 %s）\n' "$XUI_VERSION"
  printf '  访问地址 : %s\n' "$ACCESS_URL"
  printf '  用户名   : %s\n' "$PANEL_USER"
  printf '  密码     : %s\n' "$PANEL_PASS"
  printf '  节点端口 : %s（TCP+UDP 已放行，在面板里建入站时用这个端口）\n' "$NODE_PORT"
  printf '  信息已保存到 %s（仅 root 可读）\n' "$INFO_FILE"
  printf '  管理菜单 : x-ui\n'
  printf '============================================================\n'
else
  REPORT_MSG="ℹ️ 3X-UI 已升级到 ${XUI_VERSION}（服务器 ${DISPLAY_IP}），原面板账号/端口/路径保持不变。"
  REPORT_JSON="{\"event\":\"3x-ui-upgraded\",\"version\":\"${XUI_VERSION}\",\"server_ip\":\"${DISPLAY_IP}\"}"
  report_result "$REPORT_MSG" "$REPORT_JSON"
  printf '\n3X-UI 已升级到 %s，原面板配置保持不变。运行 x-ui 打开管理菜单。\n' "$XUI_VERSION"
fi

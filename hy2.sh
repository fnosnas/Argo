#!/usr/bin/env bash
# Hysteria2 一键管理脚本 (兼容 Alpine / Debian / Ubuntu)
# 功能: 安装 / 查看信息 / 改端口 / 端口跳跃开关+设置 / Salamander 混淆开关 / 状态诊断 / 卸载 / 自动保活

### ===== 配置参数 =====
WORK_DIR="/usr/local/hysteria"
BIN="${WORK_DIR}/hysteria"
CONF="${WORK_DIR}/config.yaml"
ENV_FILE="${WORK_DIR}/env"
HOP_SH="${WORK_DIR}/hop.sh"
SHA256_FILE="${WORK_DIR}/sha256.txt"
SERVICE_NAME="hy2"
LOG_FILE="/var/log/hy2.log"
SNI="www.bing.com"
MASQ_URL="https://www.bing.com"
DEFAULT_HOP_START=20000
DEFAULT_HOP_END=50000
### =====================

GREEN='\033[32m'
YELLOW='\033[33m'
RED='\033[31m'
NC='\033[0m'

[[ "$(id -u)" != "0" ]] && { echo -e "${RED}❌ 请使用 root 运行${NC}"; exit 1; }

# ---------- 环境判断 ----------
if [ -f /etc/alpine-release ]; then
    OS="alpine"
elif [ -f /etc/debian_version ] || [ -f /etc/lsb-release ]; then
    OS="debian"
else
    echo -e "${RED}❌ 不支持的系统 (仅支持 Alpine / Debian / Ubuntu)${NC}"; exit 1
fi

is_systemd() {
    command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]
}

# ---------- 服务控制 ----------
restart_service() {
    if is_systemd; then
        systemctl restart ${SERVICE_NAME}
    else
        rc-service ${SERVICE_NAME} restart
    fi
}

service_active() {
    if is_systemd; then
        systemctl is-active --quiet ${SERVICE_NAME}
    else
        rc-service ${SERVICE_NAME} status 2>&1 | grep -q started
    fi
}

is_installed() {
    [ -f "$CONF" ] && [ -f "$ENV_FILE" ] && [ -x "$BIN" ]
}

need_installed() {
    if ! is_installed; then
        echo -e "${RED}❌ 请先安装 Hysteria2${NC}"
        return 1
    fi
    return 0
}

pause() {
    echo
    read -rp "按回车返回主菜单..." _
}

# ---------- 状态文件 ----------
load_env() {
    PORT=""; PASS=""; OBFS_ENABLED="0"; OBFS_PASS=""
    HOP_ENABLED="0"; HOP_START="$DEFAULT_HOP_START"; HOP_END="$DEFAULT_HOP_END"
    [ -f "$ENV_FILE" ] && . "$ENV_FILE"
}

save_env() {
    cat > "$ENV_FILE" <<EOF
PORT="${PORT}"
PASS="${PASS}"
OBFS_ENABLED="${OBFS_ENABLED}"
OBFS_PASS="${OBFS_PASS}"
HOP_ENABLED="${HOP_ENABLED}"
HOP_START="${HOP_START}"
HOP_END="${HOP_END}"
EOF
}

gen_config() {
    {
        echo "listen: :${PORT}"
        echo ""
        echo "tls:"
        echo "  cert: ${WORK_DIR}/cert.pem"
        echo "  key: ${WORK_DIR}/key.pem"
        echo ""
        echo "auth:"
        echo "  type: password"
        echo "  password: \"${PASS}\""
        if [ "$OBFS_ENABLED" = "1" ]; then
            echo ""
            echo "obfs:"
            echo "  type: salamander"
            echo "  salamander:"
            echo "    password: \"${OBFS_PASS}\""
        fi
        echo ""
        echo "masquerade:"
        echo "  type: proxy"
        echo "  proxy:"
        echo "    url: ${MASQ_URL}"
        echo "    rewriteHost: true"
    } > "$CONF"
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# ---------- iptables / 端口跳跃 ----------
ensure_iptables() {
    command -v iptables >/dev/null 2>&1 && return 0
    echo -e "${YELLOW}正在安装 iptables...${NC}"
    if [ "$OS" = "alpine" ]; then
        apk add --no-cache iptables ip6tables
    else
        apt update -y && apt install -y iptables
    fi
    command -v iptables >/dev/null 2>&1
}

# 生成跳跃规则脚本 (服务启动时自动应用, 停止时自动清理, 重启后依然生效)
write_hop_script() {
    cat > "$HOP_SH" <<'EOF'
#!/bin/sh
. __ENV__

clear_rules() {
    for c in iptables ip6tables; do
        command -v $c >/dev/null 2>&1 || continue
        while $c -t nat -D PREROUTING -p udp -j HY2_HOP 2>/dev/null; do :; done
        $c -t nat -F HY2_HOP 2>/dev/null
        $c -t nat -X HY2_HOP 2>/dev/null
    done
}

apply_rules() {
    clear_rules
    [ "$HOP_ENABLED" = "1" ] || return 0
    for c in iptables ip6tables; do
        command -v $c >/dev/null 2>&1 || continue
        $c -t nat -N HY2_HOP 2>/dev/null || continue
        $c -t nat -A HY2_HOP -p udp --dport "${HOP_START}:${HOP_END}" -j REDIRECT --to-ports "${PORT}"
        $c -t nat -I PREROUTING -p udp -j HY2_HOP
    done
}

case "$1" in
    apply) apply_rules ;;
    clear) clear_rules ;;
esac
exit 0
EOF
    sed -i "s|__ENV__|${ENV_FILE}|" "$HOP_SH"
    chmod +x "$HOP_SH"
}

# ---------- 获取 IP ----------
get_ips() {
    echo -e "${YELLOW}正在检测公网 IP 地址...${NC}"
    IP4=$(curl -s4 --connect-timeout 5 ip.sb 2>/dev/null || curl -s4 --connect-timeout 5 ifconfig.me 2>/dev/null || echo "")
    IP6=$(curl -s6 --connect-timeout 5 ip.sb 2>/dev/null || curl -s6 --connect-timeout 5 ifconfig.me 2>/dev/null || echo "")
}

# ---------- 显示信息 ----------
show_info() {
    if ! is_installed; then
        echo -e "${RED}❌ Hysteria2 未安装或配置文件不存在${NC}"; return
    fi
    load_env
    SHA256=""
    [ -f "$SHA256_FILE" ] && SHA256=$(cat "$SHA256_FILE")
    get_ips

    local extra=""
    [ "$OBFS_ENABLED" = "1" ] && extra="${extra}&obfs=salamander&obfs-password=${OBFS_PASS}"
    [ "$HOP_ENABLED" = "1" ]  && extra="${extra}&mport=${HOP_START}-${HOP_END}"

    echo -e "\n${GREEN}========== Hysteria2 配置信息 ==========${NC}"
    echo -e "🌐 IPv4地址:   ${YELLOW}${IP4:-不可用}${NC}"
    echo -e "🌐 IPv6地址:   ${YELLOW}${IP6:-不可用}${NC}"
    echo -e "🔐 密码:       ${YELLOW}${PASS}${NC}"
    echo -e "🎲 端口:       ${YELLOW}${PORT}${NC}"
    if [ "$HOP_ENABLED" = "1" ]; then
        echo -e "🦘 端口跳跃:   ${GREEN}已开启${NC} ${YELLOW}${HOP_START}-${HOP_END}${NC}"
    else
        echo -e "🦘 端口跳跃:   ${RED}已关闭${NC}"
    fi
    if [ "$OBFS_ENABLED" = "1" ]; then
        echo -e "🦎 火蜥蜴混淆: ${GREEN}已开启${NC} 混淆密码: ${YELLOW}${OBFS_PASS}${NC}"
    else
        echo -e "🦎 火蜥蜴混淆: ${RED}已关闭${NC}"
    fi
    [ -n "$SHA256" ] && echo -e "🔏 证书SHA256: ${YELLOW}${SHA256}${NC}"

    if [[ -n "$IP4" ]]; then
        echo -e "\n${GREEN}📎 Hysteria2 节点链接 IPv4 (跳过验证):${NC}"
        echo -e "${YELLOW}hysteria2://${PASS}@${IP4}:${PORT}/?sni=${SNI}&insecure=1${extra}#HY2_V4${NC}"
        if [[ -n "$SHA256" ]]; then
            echo -e "${GREEN}📎 Hysteria2 节点链接 IPv4 (SHA256校验):${NC}"
            echo -e "${YELLOW}hysteria2://${PASS}@${IP4}:${PORT}/?sni=${SNI}&pinSHA256=${SHA256}${extra}#HY2_V4_SHA256${NC}"
        fi
    fi
    if [[ -n "$IP6" ]]; then
        echo -e "\n${GREEN}📎 Hysteria2 节点链接 IPv6 (跳过验证):${NC}"
        echo -e "${YELLOW}hysteria2://${PASS}@[${IP6}]:${PORT}/?sni=${SNI}&insecure=1${extra}#HY2_V6${NC}"
        if [[ -n "$SHA256" ]]; then
            echo -e "${GREEN}📎 Hysteria2 节点链接 IPv6 (SHA256校验):${NC}"
            echo -e "${YELLOW}hysteria2://${PASS}@[${IP6}]:${PORT}/?sni=${SNI}&pinSHA256=${SHA256}${extra}#HY2_V6_SHA256${NC}"
        fi
    fi
    echo -e "\n${YELLOW}提示: Hysteria2 使用 UDP, 请在云厂商安全组/防火墙放行 UDP ${PORT}$([ "$HOP_ENABLED" = "1" ] && echo " 及 UDP ${HOP_START}-${HOP_END}")${NC}"
    echo -e "${GREEN}=========================================${NC}\n"
}

# ---------- 修改端口 ----------
change_port() {
    need_installed || return
    load_env
    read -rp "请输入新端口 (10000-65535，回车随机): " NEW_PORT
    [[ -z "$NEW_PORT" ]] && NEW_PORT=$(( ( RANDOM % 50000 ) + 10000 ))
    if ! valid_port "$NEW_PORT"; then
        echo -e "${RED}❌ 端口无效${NC}"; return
    fi
    PORT="$NEW_PORT"
    save_env
    gen_config
    restart_service     # 重启时会自动按新端口重新应用跳跃规则
    sleep 1
    echo -e "${GREEN}✅ 端口已修改为 ${PORT}${NC}"
    show_info
}

# ---------- 端口跳跃开关 ----------
toggle_hop() {
    need_installed || return
    load_env
    if [ "$HOP_ENABLED" = "1" ]; then
        HOP_ENABLED="0"
        save_env
        "$HOP_SH" clear
        echo -e "${YELLOW}端口跳跃已关闭${NC}"
    else
        if ! ensure_iptables; then
            echo -e "${RED}❌ iptables 安装失败, 无法开启端口跳跃${NC}"; return
        fi
        [ -z "$HOP_START" ] && HOP_START="$DEFAULT_HOP_START"
        [ -z "$HOP_END" ] && HOP_END="$DEFAULT_HOP_END"
        HOP_ENABLED="1"
        save_env
        write_hop_script
        "$HOP_SH" apply
        echo -e "${GREEN}✅ 端口跳跃已开启: UDP ${HOP_START}-${HOP_END} -> ${PORT}${NC}"
    fi
    show_info
}

# ---------- 端口跳跃设置 ----------
set_hop() {
    need_installed || return
    load_env
    echo -e "当前跳跃范围: ${YELLOW}${HOP_START}-${HOP_END}${NC}"
    read -rp "起始端口 (回车保持 ${HOP_START}): " S
    read -rp "结束端口 (回车保持 ${HOP_END}): " E
    [ -z "$S" ] && S="$HOP_START"
    [ -z "$E" ] && E="$HOP_END"
    if ! valid_port "$S" || ! valid_port "$E" || [ "$S" -ge "$E" ]; then
        echo -e "${RED}❌ 范围无效 (起始需小于结束, 且在 1-65535 内)${NC}"; return
    fi
    HOP_START="$S"; HOP_END="$E"
    save_env
    if [ "$HOP_ENABLED" = "1" ]; then
        write_hop_script
        "$HOP_SH" apply
        echo -e "${GREEN}✅ 已更新并应用: UDP ${HOP_START}-${HOP_END} -> ${PORT}${NC}"
    else
        echo -e "${GREEN}✅ 范围已保存 (端口跳跃当前为关闭状态, 请在菜单中开启)${NC}"
    fi
    show_info
}

# ---------- 火蜥蜴混淆开关 ----------
toggle_obfs() {
    need_installed || return
    load_env
    if [ "$OBFS_ENABLED" = "1" ]; then
        OBFS_ENABLED="0"
        echo -e "${YELLOW}Salamander 混淆已关闭${NC}"
    else
        OBFS_ENABLED="1"
        [ -z "$OBFS_PASS" ] && OBFS_PASS=$(openssl rand -hex 8)
        echo -e "${GREEN}✅ Salamander 混淆已开启${NC}"
    fi
    save_env
    gen_config
    restart_service
    sleep 1
    echo -e "${YELLOW}注意: 客户端必须同步开启混淆并填写相同的混淆密码, 请重新导入下面的节点链接${NC}"
    show_info
}

# ---------- 安装 ----------
install_hy2() {
    if is_installed; then
        read -rp "检测到已安装, 重新安装会覆盖现有配置, 继续? [y/N]: " yn
        [[ "$yn" =~ ^[Yy]$ ]] || return
    fi

    echo -e "${YELLOW}正在安装依赖...${NC}"
    if [ "$OS" = "alpine" ]; then
        apk add --no-cache curl openssl bash openrc iptables ip6tables ca-certificates iproute2
    else
        apt update -y && apt install -y curl openssl ca-certificates iptables iproute2
    fi

    # 架构判断
    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64)        HY_ARCH="amd64" ;;
        aarch64|arm64) HY_ARCH="arm64" ;;
        armv7l|armv7)  HY_ARCH="arm"   ;;
        *) echo -e "${RED}❌ 不支持的架构: $ARCH${NC}"; return ;;
    esac

    mkdir -p "$WORK_DIR"

    # 下载官方二进制 (静态编译, Alpine/musl 同样可用)
    echo -e "${YELLOW}正在下载 Hysteria2 (${HY_ARCH})...${NC}"
    if ! curl -L --retry 3 -o "$BIN" \
        "https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-${HY_ARCH}"; then
        echo -e "${RED}❌ 下载失败, 请检查网络${NC}"; return
    fi
    chmod +x "$BIN"

    if ! "$BIN" version >/dev/null 2>&1; then
        echo -e "${RED}❌ 二进制文件不可执行（大小: $(wc -c < "$BIN") bytes）${NC}"; return
    fi
    echo -e "${GREEN}版本信息:${NC}"
    "$BIN" version | head -3

    # 随机参数
    PORT=$(( ( RANDOM % 50000 ) + 10000 ))
    PASS=$(openssl rand -hex 8)
    OBFS_ENABLED="0"
    OBFS_PASS=$(openssl rand -hex 8)
    HOP_ENABLED="0"
    HOP_START="$DEFAULT_HOP_START"
    HOP_END="$DEFAULT_HOP_END"

    # 自签证书
    openssl req -x509 -newkey ec \
        -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout "${WORK_DIR}/key.pem" \
        -out    "${WORK_DIR}/cert.pem" \
        -subj "/CN=${SNI}" \
        -days 3650 -nodes 2>/dev/null

    # SHA256 指纹 (去冒号、转小写)
    SHA256=$(openssl x509 -noout -fingerprint -sha256 -in "${WORK_DIR}/cert.pem" 2>/dev/null \
             | sed 's/.*=//;s/://g' | tr '[:upper:]' '[:lower:]')
    echo "$SHA256" > "$SHA256_FILE"

    save_env
    gen_config
    write_hop_script

    # 注册服务 (含自动保活)
    if is_systemd; then
        cat > /etc/systemd/system/${SERVICE_NAME}.service <<EOF
[Unit]
Description=Hysteria2 Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=-${HOP_SH} apply
ExecStart=${BIN} server -c ${CONF}
ExecStopPost=-${HOP_SH} clear
Restart=always
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable ${SERVICE_NAME} >/dev/null 2>&1
    else
        # OpenRC: supervise-daemon 负责崩溃自动拉起
        cat > /etc/init.d/${SERVICE_NAME} <<EOF
#!/sbin/openrc-run
name="${SERVICE_NAME}"
description="Hysteria2 Server"
command="${BIN}"
command_args="server -c ${CONF}"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
output_log="${LOG_FILE}"
error_log="${LOG_FILE}"

depend() {
    need net
    after firewall
}

start_pre() {
    ${HOP_SH} apply >/dev/null 2>&1 || true
}

stop_post() {
    ${HOP_SH} clear >/dev/null 2>&1 || true
}
EOF
        chmod +x /etc/init.d/${SERVICE_NAME}
        rc-update add ${SERVICE_NAME} default >/dev/null 2>&1
    fi

    restart_service
    sleep 2

    if service_active; then
        echo -e "${GREEN}✅ Hysteria2 服务启动成功 (已设置开机自启 + 崩溃自动重启)${NC}"
    else
        echo -e "${RED}❌ Hysteria2 服务启动失败, 错误日志：${NC}"
        if is_systemd; then
            journalctl -u ${SERVICE_NAME} -n 15 --no-pager
        else
            tail -n 15 "$LOG_FILE" 2>/dev/null
        fi
        return
    fi

    show_info
}

# ---------- 状态诊断 ----------
diagnose() {
    need_installed || return
    load_env
    echo -e "\n${GREEN}========== 状态诊断 ==========${NC}"

    echo -ne "服务状态:     "
    if service_active; then echo -e "${GREEN}运行中${NC}"; else echo -e "${RED}未运行${NC}"; fi

    echo -ne "开机自启:     "
    if is_systemd; then
        systemctl is-enabled ${SERVICE_NAME} 2>/dev/null || echo "否"
    else
        rc-update show default 2>/dev/null | grep -q "${SERVICE_NAME}" && echo "是" || echo "否"
    fi

    echo -ne "UDP ${PORT} 监听: "
    if command -v ss >/dev/null 2>&1; then
        ss -ulnp 2>/dev/null | grep -q ":${PORT} " && echo -e "${GREEN}正常${NC}" || echo -e "${RED}未监听${NC}"
    else
        netstat -ulnp 2>/dev/null | grep -q ":${PORT} " && echo -e "${GREEN}正常${NC}" || echo -e "${RED}未监听${NC}"
    fi

    echo -e "端口跳跃:     $([ "$HOP_ENABLED" = "1" ] && echo "开启 ${HOP_START}-${HOP_END}" || echo "关闭")"
    if [ "$HOP_ENABLED" = "1" ]; then
        if iptables -t nat -S HY2_HOP 2>/dev/null | grep -q REDIRECT; then
            echo -e "跳跃规则:     ${GREEN}已生效${NC}"
        else
            echo -e "跳跃规则:     ${RED}未生效 (尝试重启服务: 菜单内重新开关一次跳跃)${NC}"
        fi
    fi
    echo -e "火蜥蜴混淆:   $([ "$OBFS_ENABLED" = "1" ] && echo "开启" || echo "关闭")"

    echo -ne "证书有效期:   "
    openssl x509 -noout -enddate -in "${WORK_DIR}/cert.pem" 2>/dev/null | sed 's/notAfter=//'

    echo -e "\n${YELLOW}最近日志:${NC}"
    if is_systemd; then
        journalctl -u ${SERVICE_NAME} -n 10 --no-pager 2>/dev/null
    else
        tail -n 10 "$LOG_FILE" 2>/dev/null
    fi
    echo -e "${GREEN}==============================${NC}\n"
}

# ---------- 卸载 ----------
uninstall_hy2() {
    read -rp "确认卸载 Hysteria2? [y/N]: " yn
    [[ "$yn" =~ ^[Yy]$ ]] || return
    [ -x "$HOP_SH" ] && "$HOP_SH" clear
    if is_systemd; then
        systemctl stop    ${SERVICE_NAME} 2>/dev/null || true
        systemctl disable ${SERVICE_NAME} 2>/dev/null || true
        rm -f /etc/systemd/system/${SERVICE_NAME}.service
        systemctl daemon-reload
    else
        rc-service ${SERVICE_NAME} stop 2>/dev/null || true
        rc-update del ${SERVICE_NAME}   2>/dev/null || true
        rm -f /etc/init.d/${SERVICE_NAME}
    fi
    rm -rf "$WORK_DIR" "$LOG_FILE"
    echo -e "${GREEN}✅ 已卸载${NC}"
}

# ---------- 主菜单 ----------
menu_status_line() {
    if is_installed; then
        load_env
        local h o
        [ "$HOP_ENABLED" = "1" ] && h="${GREEN}开${NC}" || h="${RED}关${NC}"
        [ "$OBFS_ENABLED" = "1" ] && o="${GREEN}开${NC}" || o="${RED}关${NC}"
        echo -e "状态: 端口跳跃[${h}]  火蜥蜴混淆[${o}]"
    fi
}

while true; do
    clear
    echo -e "${GREEN}Hysteria2 代理管理脚本 (官方内核)${NC}"
    menu_status_line
    echo "1. 安装 Hysteria2"
    echo "2. 查看信息"
    echo "3. 修改端口"
    echo "4. 端口跳跃开关"
    echo "5. 端口跳跃设置"
    echo "6. 火蜥蜴混淆开关 (Salamander)"
    echo "7. 状态诊断"
    echo "8. 卸载"
    echo "0. 退出脚本"
    read -rp "选择: " choice
    case $choice in
        1) install_hy2;   pause ;;
        2) show_info;     pause ;;
        3) change_port;   pause ;;
        4) toggle_hop;    pause ;;
        5) set_hop;       pause ;;
        6) toggle_obfs;   pause ;;
        7) diagnose;      pause ;;
        8) uninstall_hy2; pause ;;
        0) exit 0 ;;
        *) ;;
    esac
done

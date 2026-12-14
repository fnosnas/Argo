#!/bin/sh
# =====================================================================
#  nasfrp —— 通过香港 VPS 中转访问家里 NAS 的一键部署脚本
#
#  组件: frps(内网穿透服务端) + Caddy / Nginx(HTTPS 反向代理) + 进程保活
#  系统: Debian / Ubuntu (systemd)   Alpine (OpenRC)
#  架构: amd64 / arm64 / armv7 / armv6 / 386 / riscv64 / loong64(仅Nginx模式)
#
#  安装: bash nasfrp.sh        (Alpine 没有 bash 时可用: sh nasfrp.sh)
#  管理: nasfrp
# =====================================================================

# ---------- POSIX 引导：确保在 bash 下运行（Alpine 默认没有 bash） ----------
if [ -z "${BASH_VERSION:-}" ]; then
    if ! command -v bash >/dev/null 2>&1; then
        echo "[*] 未检测到 bash，正在安装..."
        if command -v apk >/dev/null 2>&1; then
            apk add --no-cache bash >/dev/null 2>&1
        elif command -v apt-get >/dev/null 2>&1; then
            apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq bash >/dev/null 2>&1
        fi
    fi
    command -v bash >/dev/null 2>&1 || { echo "[x] 安装 bash 失败，请手动安装后重试"; exit 1; }
    exec bash "$0" "$@"
fi

# =====================================================================
#  常量
# =====================================================================
BASE_DIR="/usr/local/nasfrp"
BIN_DIR="$BASE_DIR/bin"
CONF_DIR="/etc/nasfrp"
CONF_FILE="$CONF_DIR/config.env"
FRPS_TOML="$CONF_DIR/frps.toml"
CADDYFILE="$CONF_DIR/Caddyfile"
SSL_DIR="$CONF_DIR/ssl"
CLIENT_DIR="$CONF_DIR/client"
LOG_DIR="/var/log/nasfrp"
CADDY_DATA="/var/lib/nasfrp-caddy"
ACME_WEBROOT="/var/www/nasfrp-acme"
ACME_SH="/root/.acme.sh/acme.sh"
SELF_PATH="/usr/local/bin/nasfrp"
SVC_FRPS="nasfrp-frps"
SVC_CADDY="nasfrp-caddy"
NGINX_CONF_NAME="nasfrp.conf"
FRP_FALLBACK_VER="0.61.1"
CADDY_FALLBACK_VER="2.8.4"
REMOTE_PORT_MIN=15000
REMOTE_PORT_MAX=15999

R='\033[31m'; G='\033[32m'; Y='\033[33m'; B='\033[36m'; W='\033[1m'; N='\033[0m'
info() { echo -e "${G}[✓]${N} $*"; }
step() { echo -e "\n${B}==>${N} ${W}$*${N}"; }
warn() { echo -e "${Y}[!]${N} $*"; }
err()  { echo -e "${R}[✗]${N} $*" >&2; }
die()  { err "$*"; exit 1; }
pause(){ echo; read -rsn1 -p "按任意键返回主菜单..." _; echo; }

# =====================================================================
#  配置读写
# =====================================================================
save_config() {
    mkdir -p "$CONF_DIR"
    cat > "$CONF_FILE" <<EOF
FRPS_PORT="$FRPS_PORT"
TOKEN="$TOKEN"
DOMAIN="$DOMAIN"
NAS_PORT="$NAS_PORT"
NAS_HTTPS="$NAS_HTTPS"
REMOTE_PORT="$REMOTE_PORT"
MODE="$MODE"
HTTPS_PORT="$HTTPS_PORT"
HTTP80_FREE="$HTTP80_FREE"
CF_TOKEN="$CF_TOKEN"
CERT_METHOD="$CERT_METHOD"
NGINX_BIN="$NGINX_BIN"
NGINX_CONF_DIR="$NGINX_CONF_DIR"
PUBLIC_IP="$PUBLIC_IP"
FRP_VER="$FRP_VER"
OPENED_PORTS="$OPENED_PORTS"
EOF
    chmod 600 "$CONF_FILE"
}

load_config() {
    # shellcheck disable=SC1090
    [ -f "$CONF_FILE" ] && . "$CONF_FILE"
}

# =====================================================================
#  环境检测
# =====================================================================
check_root() { [ "$(id -u)" -eq 0 ] || die "请使用 root 用户运行"; }

detect_os() {
    [ -f /etc/os-release ] || die "无法识别系统（缺少 /etc/os-release）"
    # shellcheck disable=SC1091
    . /etc/os-release
    case "$ID" in
        alpine)        OS=alpine ;;
        debian|ubuntu) OS=debian ;;
        *)
            case "${ID_LIKE:-}" in
                *debian*|*ubuntu*) OS=debian ;;
                *) die "不支持的系统: $ID（仅支持 Debian / Ubuntu / Alpine）" ;;
            esac ;;
    esac
    OS_NAME="${PRETTY_NAME:-$ID}"
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        INIT=systemd
    elif command -v openrc-run >/dev/null 2>&1 || [ -x /sbin/openrc-run ]; then
        INIT=openrc
    else
        die "未识别的 init 系统（需要 systemd 或 OpenRC）"
    fi
}

detect_arch() {
    CADDY_ARCH=""
    case "$(uname -m)" in
        x86_64|amd64)   FRP_ARCH=amd64;   CADDY_ARCH=amd64 ;;
        aarch64|arm64)  FRP_ARCH=arm64;   CADDY_ARCH=arm64 ;;
        armv7*|armv8l)  FRP_ARCH=arm;     CADDY_ARCH=armv7 ;;
        armv6*)         FRP_ARCH=arm;     CADDY_ARCH=armv6 ;;
        i386|i486|i586|i686) FRP_ARCH=386; CADDY_ARCH=386 ;;
        riscv64)        FRP_ARCH=riscv64; CADDY_ARCH=riscv64 ;;
        loongarch64)    FRP_ARCH=loong64 ;;
        mips64el)       FRP_ARCH=mips64le ;;
        mips64)         FRP_ARCH=mips64 ;;
        mipsel)         FRP_ARCH=mipsle ;;
        mips)           FRP_ARCH=mips ;;
        *) die "不支持的架构: $(uname -m)" ;;
    esac
}

install_deps() {
    step "安装依赖 ($OS_NAME / $(uname -m) / $INIT)"
    if [ "$OS" = alpine ]; then
        apk update >/dev/null 2>&1
        apk add --no-cache bash curl tar openssl iproute2 ca-certificates coreutils grep sed >/dev/null 2>&1 \
            || die "依赖安装失败"
    else
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq >/dev/null 2>&1
        apt-get install -y -qq curl tar openssl iproute2 ca-certificates procps >/dev/null 2>&1 \
            || die "依赖安装失败"
    fi
    info "依赖安装完成"
}

# =====================================================================
#  工具函数
# =====================================================================
valid_port()   { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
valid_domain() { [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]; }

# 端口是否被监听（TCP）
port_in_use() { ss -ltn 2>/dev/null | awk 'NR>1{print $4}' | grep -qE "[:.]$1\$"; }
# 占用端口的进程名 / PID
port_proc() {
    ss -ltnp 2>/dev/null | awk -v p=":$1\$" 'NR>1 && $4 ~ p' \
        | grep -oE '\(\("[^"]+"' | head -1 | tr -d '("'
}
port_pid() {
    ss -ltnp 2>/dev/null | awk -v p=":$1\$" 'NR>1 && $4 ~ p' \
        | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2
}

get_public_ip() {
    local ip u
    for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me https://api.ip.sb/ip; do
        ip=$(curl -4 -fsS -m 6 "$u" 2>/dev/null | tr -d '[:space:]')
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { echo "$ip"; return 0; }
    done
    return 1
}

# 通过 Cloudflare DoH 查询 A 记录（不依赖 dig/nslookup）
resolve_a() {
    curl -fsS -m 8 -H 'accept: application/dns-json' \
        "https://cloudflare-dns.com/dns-query?name=$1&type=A" 2>/dev/null \
        | grep -oE '"data":"[0-9.]+"' | cut -d'"' -f4
}

pick_remote_port() {
    local p
    for ((p = REMOTE_PORT_MIN; p <= REMOTE_PORT_MAX; p++)); do
        port_in_use "$p" || { echo "$p"; return 0; }
    done
    return 1
}

gh_latest() {   # $1 = owner/repo，输出不带 v 的版本号
    curl -fsSL -m 10 "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
        | grep -oE '"tag_name": *"v[0-9.]+"' | grep -oE '[0-9]+(\.[0-9]+)+'
}

# =====================================================================
#  防火墙（仅处理 ufw / firewalld，云厂商安全组需手动放行）
# =====================================================================
open_port() {
    local p=$1
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "$p/tcp" >/dev/null 2>&1
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="$p/tcp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1
    fi
    [[ " $OPENED_PORTS " == *" $p "* ]] || OPENED_PORTS="$(echo "$OPENED_PORTS $p" | xargs)"
}

close_port() {
    local p=$1
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw delete allow "$p/tcp" >/dev/null 2>&1
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --remove-port="$p/tcp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1
    fi
    OPENED_PORTS="$(echo " $OPENED_PORTS " | sed "s/ $p / /g" | xargs)"
}

# =====================================================================
#  服务管理（systemd / OpenRC 自动适配，崩溃自动重启 = 保活）
# =====================================================================
write_service() {   # name desc cmd args "K=V K2=V2"
    local name=$1 desc=$2 cmd=$3 args=$4 envs=$5
    mkdir -p "$LOG_DIR"
    if [ "$INIT" = systemd ]; then
        local envline=""
        [ -n "$envs" ] && envline="Environment=$envs"
        cat > "/etc/systemd/system/$name.service" <<EOF
[Unit]
Description=$desc
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=$cmd $args
Restart=always
RestartSec=5
LimitNOFILE=1048576
$envline

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
    else
        local sd_args="" e
        for e in $envs; do sd_args="$sd_args --env $e"; done
        cat > "/etc/init.d/$name" <<EOF
#!/sbin/openrc-run
name="$name"
description="$desc"
supervisor="supervise-daemon"
command="$cmd"
command_args="$args"
supervise_daemon_args="$sd_args"
respawn_delay=5
respawn_max=0
output_log="$LOG_DIR/$name.out.log"
error_log="$LOG_DIR/$name.out.log"

depend() {
    need net
    after firewall
}
EOF
        chmod +x "/etc/init.d/$name"
    fi
}

svc_exists() {
    if [ "$INIT" = systemd ]; then [ -f "/etc/systemd/system/$1.service" ]; else [ -f "/etc/init.d/$1" ]; fi
}

svc_enable_start() {
    if [ "$INIT" = systemd ]; then
        systemctl enable "$1" >/dev/null 2>&1
        systemctl restart "$1"
    else
        rc-update add "$1" default >/dev/null 2>&1
        rc-service "$1" restart >/dev/null 2>&1 || rc-service "$1" start >/dev/null 2>&1
    fi
}

svc_restart() {
    svc_exists "$1" || return 0
    if [ "$INIT" = systemd ]; then systemctl restart "$1"; else rc-service "$1" restart >/dev/null 2>&1; fi
}

svc_stop() {
    svc_exists "$1" || return 0
    if [ "$INIT" = systemd ]; then systemctl stop "$1" 2>/dev/null; else rc-service "$1" stop >/dev/null 2>&1; fi
}

svc_remove() {
    svc_exists "$1" || return 0
    if [ "$INIT" = systemd ]; then
        systemctl disable --now "$1" >/dev/null 2>&1
        rm -f "/etc/systemd/system/$1.service"
        systemctl daemon-reload
    else
        rc-service "$1" stop >/dev/null 2>&1
        rc-update del "$1" default >/dev/null 2>&1
        rm -f "/etc/init.d/$1"
    fi
}

svc_active() {
    if [ "$INIT" = systemd ]; then systemctl is-active --quiet "$1"; else rc-service "$1" status >/dev/null 2>&1; fi
}

# =====================================================================
#  frps
# =====================================================================
install_frps() {
    step "安装 frps（内网穿透服务端）"
    mkdir -p "$BIN_DIR" "$LOG_DIR"
    FRP_VER=$(gh_latest fatedier/frp)
    [ -z "$FRP_VER" ] && { warn "获取最新版本失败，使用 v$FRP_FALLBACK_VER"; FRP_VER=$FRP_FALLBACK_VER; }
    local name="frp_${FRP_VER}_linux_${FRP_ARCH}" tmp
    tmp=$(mktemp -d)
    info "下载 frp v$FRP_VER ($FRP_ARCH)..."
    curl -fL -# --retry 3 --connect-timeout 15 -o "$tmp/frp.tar.gz" \
        "https://github.com/fatedier/frp/releases/download/v${FRP_VER}/${name}.tar.gz" || die "下载 frp 失败"
    tar -xzf "$tmp/frp.tar.gz" -C "$tmp" || die "解压 frp 失败"
    install -m 755 "$tmp/$name/frps" "$BIN_DIR/frps"
    rm -rf "$tmp"
    "$BIN_DIR/frps" --version >/dev/null 2>&1 || die "frps 无法运行（架构不匹配？）"
    info "frps v$("$BIN_DIR/frps" --version) 安装完成"
}

write_frps_conf() {
    mkdir -p "$CONF_DIR"
    cat > "$FRPS_TOML" <<EOF
# 由 nasfrp 自动生成
bindAddr = "0.0.0.0"
bindPort = $FRPS_PORT

# 隧道出口只监听本机，外网无法直接访问，只能经过 HTTPS 反代
proxyBindAddr = "127.0.0.1"
allowPorts = [ { start = $REMOTE_PORT_MIN, end = $REMOTE_PORT_MAX } ]

auth.method = "token"
auth.token = "$TOKEN"
transport.tls.force = true
transport.maxPoolCount = 50

log.to = "$LOG_DIR/frps.log"
log.level = "info"
log.maxDays = 3
EOF
    chmod 600 "$FRPS_TOML"
}

setup_frps_service() {
    write_frps_conf
    write_service "$SVC_FRPS" "nasfrp frps server" "$BIN_DIR/frps" "-c $FRPS_TOML" ""
    svc_enable_start "$SVC_FRPS"
}

# =====================================================================
#  NAS 端配置生成
# =====================================================================
write_client_files() {
    mkdir -p "$CLIENT_DIR"
    cat > "$CLIENT_DIR/frpc.toml" <<EOF
# NAS 端 frpc 配置（由 nasfrp 生成）
serverAddr = "$PUBLIC_IP"
serverPort = $FRPS_PORT
loginFailExit = false

auth.method = "token"
auth.token = "$TOKEN"
transport.tls.enable = true
transport.poolCount = 20

[[proxies]]
name = "nas-web"
type = "tcp"
# frpc 用 Docker host 网络模式或直接装在 NAS 上时填 127.0.0.1
# 否则改成 NAS 的局域网 IP，例如 192.168.1.10
localIP = "127.0.0.1"
localPort = $NAS_PORT
remotePort = $REMOTE_PORT
EOF
    cat > "$CLIENT_DIR/docker-compose.yml" <<EOF
services:
  frpc:
    image: fatedier/frpc:v$FRP_VER
    container_name: frpc
    restart: always
    network_mode: host
    command: ["-c", "/etc/frp/frpc.toml"]
    volumes:
      - ./frpc.toml:/etc/frp/frpc.toml:ro
EOF
}

# =====================================================================
#  Caddy（443 空闲 或 使用自定义端口 + Cloudflare DNS 签证书）
# =====================================================================
install_caddy() {
    [ -z "$CADDY_ARCH" ] && die "Caddy 不支持当前架构 $(uname -m)"
    local tmp ver q
    tmp=$(mktemp -d)
    if [ "$MODE" = caddy_dns ]; then
        q="arch=$CADDY_ARCH"
        case "$CADDY_ARCH" in armv7) q="arch=arm&arm=7" ;; armv6) q="arch=arm&arm=6" ;; esac
        info "下载 Caddy（含 Cloudflare DNS 插件，需在线编译，可能稍慢）..."
        curl -fL -# --retry 3 --connect-timeout 20 -o "$tmp/caddy" \
            "https://caddyserver.com/api/download?os=linux&${q}&p=github.com%2Fcaddy-dns%2Fcloudflare" \
            || die "下载 Caddy 失败"
    else
        ver=$(gh_latest caddyserver/caddy)
        [ -z "$ver" ] && ver=$CADDY_FALLBACK_VER
        info "下载 Caddy v$ver ($CADDY_ARCH)..."
        curl -fL -# --retry 3 --connect-timeout 15 -o "$tmp/caddy.tar.gz" \
            "https://github.com/caddyserver/caddy/releases/download/v${ver}/caddy_${ver}_linux_${CADDY_ARCH}.tar.gz" \
            || die "下载 Caddy 失败"
        tar -xzf "$tmp/caddy.tar.gz" -C "$tmp" caddy || die "解压 Caddy 失败"
    fi
    install -m 755 "$tmp/caddy" "$BIN_DIR/caddy"
    rm -rf "$tmp"
    "$BIN_DIR/caddy" version >/dev/null 2>&1 || die "Caddy 无法运行"
    info "Caddy $("$BIN_DIR/caddy" version | awk '{print $1}') 安装完成"
}

write_caddyfile() {
    local site="$DOMAIN" global_extra="" tls_block="" proxy
    [ "$HTTPS_PORT" != 443 ] && site="$DOMAIN:$HTTPS_PORT"

    if [ "$MODE" = caddy_dns ]; then
        global_extra="    auto_https disable_redirects"
        tls_block="    tls {
        dns cloudflare $CF_TOKEN
        resolvers 1.1.1.1 8.8.8.8
    }"
    elif [ "$HTTP80_FREE" != 1 ]; then
        # 80 被别的程序占用：不做跳转，只用 TLS-ALPN 方式签证书
        global_extra="    auto_https disable_redirects"
        tls_block="    tls {
        issuer acme {
            disable_http_challenge
        }
    }"
    fi

    if [ "$NAS_HTTPS" = y ]; then
        proxy="    reverse_proxy https://127.0.0.1:$REMOTE_PORT {
        transport http {
            tls_insecure_skip_verify
        }
    }"
    else
        proxy="    reverse_proxy 127.0.0.1:$REMOTE_PORT"
    fi

    cat > "$CADDYFILE" <<EOF
# 由 nasfrp 自动生成
{
    admin off
$global_extra
    log {
        output file $LOG_DIR/caddy.log {
            roll_size 10mb
            roll_keep 3
        }
    }
}

$site {
$tls_block
$proxy
}
EOF
    chmod 600 "$CADDYFILE"
}

setup_caddy() {
    step "安装 Caddy（HTTPS 反向代理，自动申请证书）"
    install_caddy
    mkdir -p "$CADDY_DATA" "$LOG_DIR"
    write_caddyfile
    if ! XDG_DATA_HOME="$CADDY_DATA" XDG_CONFIG_HOME="$CADDY_DATA" \
        "$BIN_DIR/caddy" validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
        XDG_DATA_HOME="$CADDY_DATA" XDG_CONFIG_HOME="$CADDY_DATA" \
            "$BIN_DIR/caddy" validate --config "$CADDYFILE" --adapter caddyfile
        die "Caddyfile 校验失败"
    fi
    write_service "$SVC_CADDY" "nasfrp Caddy reverse proxy" "$BIN_DIR/caddy" \
        "run --config $CADDYFILE --adapter caddyfile" \
        "XDG_DATA_HOME=$CADDY_DATA XDG_CONFIG_HOME=$CADDY_DATA"
    svc_enable_start "$SVC_CADDY"
    info "Caddy 已启动"
}

# =====================================================================
#  Nginx（443 已被 Nginx 占用：在现有 Nginx 中新增站点，共用 443）
# =====================================================================
detect_nginx() {
    local pid dump d
    pid=$(port_pid 443)
    NGINX_BIN=$(readlink -f "/proc/$pid/exe" 2>/dev/null)
    [ -x "$NGINX_BIN" ] || NGINX_BIN=$(command -v nginx 2>/dev/null)
    [ -x "$NGINX_BIN" ] || return 1
    dump=$("$NGINX_BIN" -T 2>/dev/null)
    for d in /www/server/panel/vhost/nginx /etc/nginx/http.d /etc/nginx/conf.d /etc/nginx/sites-enabled; do
        if [ -d "$d" ] && grep -qE "include[[:space:]]+$d" <<<"$dump"; then
            NGINX_CONF_DIR=$d
            return 0
        fi
    done
    return 1
}

nginx_reload() {
    "$NGINX_BIN" -t >/dev/null 2>&1 || { "$NGINX_BIN" -t; return 1; }
    "$NGINX_BIN" -s reload
}

write_nginx_conf() {   # $1 = http_only | full
    local f="$NGINX_CONF_DIR/$NGINX_CONF_NAME" up_scheme=http ssl_extra="" http_block=""
    if [ "$NAS_HTTPS" = y ]; then
        up_scheme=https
        ssl_extra="        proxy_ssl_verify off;
        proxy_ssl_server_name on;"
    fi
    if [ "$CERT_METHOD" = webroot ]; then
        http_block="server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ {
        root $ACME_WEBROOT;
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}"
    fi

    if [ "$1" = http_only ]; then
        printf '# 由 nasfrp 自动生成（临时，用于申请证书）\n%s\n' "$http_block" > "$f"
        return
    fi

    cat > "$f" <<EOF
# 由 nasfrp 自动生成，请勿手动修改
$http_block

server {
    listen 443 ssl;
    server_name $DOMAIN;

    ssl_certificate     $SSL_DIR/fullchain.pem;
    ssl_certificate_key $SSL_DIR/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;

    client_max_body_size 0;
    proxy_request_buffering off;
    proxy_buffering off;

    location / {
        proxy_pass $up_scheme://127.0.0.1:$REMOTE_PORT;
$ssl_extra
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
EOF
}

install_acme() {
    if [ ! -x "$ACME_SH" ]; then
        info "安装 acme.sh（证书申请与自动续期）..."
        if [ "$OS" = alpine ]; then
            apk add --no-cache socat >/dev/null 2>&1
            rc-update add crond default >/dev/null 2>&1
            rc-service crond start >/dev/null 2>&1
        else
            apt-get install -y -qq cron socat >/dev/null 2>&1
            systemctl enable --now cron >/dev/null 2>&1
        fi
        curl -fsSL https://get.acme.sh | sh >/dev/null 2>&1
        [ -x "$ACME_SH" ] || die "acme.sh 安装失败"
    fi
    "$ACME_SH" --set-default-ca --server letsencrypt >/dev/null 2>&1
}

setup_nginx() {
    step "配置 Nginx 反向代理（与现有站点共用 443）"
    mkdir -p "$SSL_DIR"
    install_acme
    local rc
    if [ "$CERT_METHOD" = webroot ]; then
        mkdir -p "$ACME_WEBROOT"
        write_nginx_conf http_only
        nginx_reload || die "Nginx 配置测试失败"
        info "申请证书（HTTP 验证）..."
        "$ACME_SH" --issue -d "$DOMAIN" -w "$ACME_WEBROOT" --server letsencrypt; rc=$?
    else
        info "申请证书（Cloudflare DNS 验证）..."
        CF_Token="$CF_TOKEN" "$ACME_SH" --issue --dns dns_cf -d "$DOMAIN" --server letsencrypt; rc=$?
    fi
    # acme.sh 返回 2 表示证书仍有效、跳过签发
    [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] || die "证书申请失败，请检查域名是否已灰云解析到 $PUBLIC_IP"
    "$ACME_SH" --install-cert -d "$DOMAIN" \
        --key-file "$SSL_DIR/privkey.pem" \
        --fullchain-file "$SSL_DIR/fullchain.pem" \
        --reloadcmd "$NGINX_BIN -s reload" >/dev/null 2>&1 || die "证书安装失败"
    write_nginx_conf full
    nginx_reload || die "Nginx 配置测试失败，配置文件: $NGINX_CONF_DIR/$NGINX_CONF_NAME"
    info "Nginx 站点已添加: $NGINX_CONF_DIR/$NGINX_CONF_NAME"
}

# =====================================================================
#  交互输入
# =====================================================================
ask_cf_token() {
    echo
    echo -e "  需要 ${W}Cloudflare API Token${N} 通过 DNS 方式签发证书，创建方法："
    echo "  CF 后台 → 右上角头像 → 我的个人资料 → API 令牌 → 创建令牌"
    echo "  → 选择「编辑区域 DNS」模板 → 区域资源选择你的域名 → 创建"
    local a
    while :; do
        read -rp "  请输入 Cloudflare API Token: " CF_TOKEN
        [ -n "$CF_TOKEN" ] || { warn "不能为空"; continue; }
        if curl -fsS -m 10 -H "Authorization: Bearer $CF_TOKEN" \
            https://api.cloudflare.com/client/v4/user/tokens/verify 2>/dev/null | grep -q '"status":"active"'; then
            info "Token 验证通过"; break
        fi
        read -rp "  Token 验证失败，仍然使用它？[y/N]: " a
        [[ "$a" =~ ^[yY]$ ]] && break
    done
}

decide_mode() {
    local p443 p80 hp
    p443=$(port_proc 443); p80=$(port_proc 80)
    HTTP80_FREE=1; port_in_use 80 && HTTP80_FREE=0
    CF_TOKEN=""; CERT_METHOD=""; NGINX_BIN=""; NGINX_CONF_DIR=""

    if ! port_in_use 443; then
        MODE=caddy; HTTPS_PORT=443
        info "443 端口空闲 → 使用 Caddy 自动 HTTPS"
        [ "$HTTP80_FREE" = 0 ] && warn "80 端口被 ${p80:-未知程序} 占用，Caddy 改用 TLS-ALPN 签证书（不影响使用）"
    elif [[ "$p443" == nginx* || "$p443" == openresty* ]] && detect_nginx; then
        MODE=nginx; HTTPS_PORT=443
        info "443 端口被 Nginx 占用 → 在现有 Nginx 中新增站点（$NGINX_CONF_DIR），与原服务共存"
        if [[ "$p80" == nginx* || "$p80" == openresty* ]]; then
            CERT_METHOD=webroot
        else
            CERT_METHOD=dns_cf
            warn "80 端口不是 Nginx，改用 Cloudflare DNS 验证申请证书"
            ask_cf_token
        fi
    else
        MODE=caddy_dns
        warn "443 端口被 ${p443:-未知程序} 占用，无法自动接入"
        echo "  将使用独立端口提供 HTTPS，访问地址形如 https://域名:8443"
        while :; do
            read -rp "$(echo -e "  HTTPS 访问端口 [${G}8443${N}]: ")" hp
            hp=${hp:-8443}
            valid_port "$hp" || { warn "端口无效"; continue; }
            [ "$hp" = "$FRPS_PORT" ] && { warn "不能与 frps 端口相同"; continue; }
            port_in_use "$hp" && { warn "端口 $hp 已被 $(port_proc "$hp") 占用"; continue; }
            break
        done
        HTTPS_PORT=$hp
        ask_cf_token
    fi
}

collect_input() {
    step "配置参数（直接回车使用默认值）"
    local a ips

    # 1. frps 监听端口
    while :; do
        read -rp "$(echo -e "  frps 监听端口（NAS 连接 VPS 用）[${G}7000${N}]: ")" FRPS_PORT
        FRPS_PORT=${FRPS_PORT:-7000}
        valid_port "$FRPS_PORT" || { warn "端口无效"; continue; }
        [[ "$FRPS_PORT" == 80 || "$FRPS_PORT" == 443 ]] && { warn "请不要使用 80/443"; continue; }
        port_in_use "$FRPS_PORT" && { warn "端口 $FRPS_PORT 已被 $(port_proc "$FRPS_PORT") 占用"; continue; }
        break
    done

    # 2. 连接密钥
    while :; do
        read -rp "$(echo -e "  连接密钥 token [${G}回车自动生成${N}]: ")" TOKEN
        TOKEN=${TOKEN:-$(openssl rand -hex 16)}
        [[ "$TOKEN" =~ ^[A-Za-z0-9._@-]{8,}$ ]] && break
        warn "密钥至少 8 位，只能包含字母、数字和 . _ @ -"; TOKEN=""
    done

    # 3. 反代域名
    while :; do
        read -rp "  反代域名（例如 nas.example.com）: " DOMAIN
        DOMAIN=$(echo "$DOMAIN" | tr 'A-Z' 'a-z' | xargs)
        valid_domain "$DOMAIN" || { warn "域名格式不正确"; continue; }
        ips=$(resolve_a "$DOMAIN")
        if grep -qx "$PUBLIC_IP" <<<"$ips"; then
            info "域名解析正确：$DOMAIN → $PUBLIC_IP"; break
        fi
        if [ -z "$ips" ]; then
            warn "$DOMAIN 暂无 A 记录"
        else
            warn "$DOMAIN 当前解析到 $(echo $ips)，不是本机 IP $PUBLIC_IP（如果是 CF 的 IP，说明开了橙色云）"
        fi
        echo -e "  请到 Cloudflare 添加 A 记录：${W}$DOMAIN → $PUBLIC_IP${N}，代理状态设为${W}「仅 DNS」（灰色云朵）${N}"
        read -rp "  改好后回车重新检测，输入 s 跳过检测: " a
        [ "$a" = s ] && break
    done

    # 4. NAS 服务端口
    while :; do
        read -rp "$(echo -e "  NAS 上要访问的服务端口（群晖 DSM 是 5000）[${G}5000${N}]: ")" NAS_PORT
        NAS_PORT=${NAS_PORT:-5000}
        valid_port "$NAS_PORT" && break
        warn "端口无效"
    done
    read -rp "$(echo -e "  这个端口是 HTTPS 的吗？（群晖 5001 是 HTTPS）[y/${G}N${N}]: ")" a
    [[ "$a" =~ ^[yY]$ ]] && NAS_HTTPS=y || NAS_HTTPS=n

    # 5. 检测 80/443 占用情况，决定反代方式
    step "检测 80/443 端口占用情况"
    decide_mode
}

print_summary() {
    local url="https://$DOMAIN"; [ "$HTTPS_PORT" != 443 ] && url="$url:$HTTPS_PORT"
    local mode_txt
    case "$MODE" in
        caddy)     mode_txt="Caddy（独占 443，自动证书）" ;;
        nginx)     mode_txt="现有 Nginx（共用 443，acme.sh 证书）" ;;
        caddy_dns) mode_txt="Caddy（端口 $HTTPS_PORT，CF DNS 证书）" ;;
    esac
    echo
    echo -e "${W}──────────────── 安装确认 ────────────────${N}"
    echo "  VPS 公网 IP     : $PUBLIC_IP"
    echo "  frps 监听端口   : $FRPS_PORT"
    echo "  连接密钥        : $TOKEN"
    echo "  反代域名        : $DOMAIN"
    echo "  访问地址        : $url"
    echo "  反代方式        : $mode_txt"
    echo "  NAS 服务        : $([ "$NAS_HTTPS" = y ] && echo https || echo http)://127.0.0.1:$NAS_PORT"
    echo -e "${W}──────────────────────────────────────────${N}"
}

# =====================================================================
#  安装主流程
# =====================================================================
post_check() {
    step "检查运行状态"
    sleep 2
    if svc_active "$SVC_FRPS"; then info "frps 运行中（端口 $FRPS_PORT）"
    else warn "frps 未运行，请查看日志：$LOG_DIR/frps.log"; fi
    if [ "$MODE" != nginx ]; then
        if svc_active "$SVC_CADDY"; then info "Caddy 运行中"
        else warn "Caddy 未运行，请查看日志：$LOG_DIR/caddy.log"; fi
    fi
    info "等待 HTTPS 证书生效（最长约 90 秒）..."
    local i
    for ((i = 0; i < 30; i++)); do
        if curl -s -o /dev/null -m 5 --resolve "$DOMAIN:$HTTPS_PORT:127.0.0.1" "https://$DOMAIN:$HTTPS_PORT/"; then
            info "HTTPS 证书已生效"; return 0
        fi
        sleep 3
    done
    warn "暂未检测到有效证书，可能仍在签发中。可在菜单 5 查看日志"
}

install_self() {
    local src
    src=$(readlink -f "$0" 2>/dev/null)
    if [ -f "$src" ] && [ "$src" != "$SELF_PATH" ]; then
        install -m 755 "$src" "$SELF_PATH"
    fi
    [ -x "$SELF_PATH" ] || warn "未能安装管理命令（请先把脚本下载到本地再运行）"
}

do_install() {
    check_root; detect_os; detect_arch
    clear
    echo -e "${B}${W}"
    echo "  ┌────────────────────────────────────────┐"
    echo "  │   nasfrp  ·  VPS 中转访问 NAS 一键部署   │"
    echo "  └────────────────────────────────────────┘"
    echo -e "${N}"
    install_deps

    # 重新安装：先停掉旧服务，释放端口
    if [ -f "$CONF_FILE" ]; then
        warn "检测到已安装，将覆盖重新安装"
        load_config
        svc_stop "$SVC_FRPS"; svc_stop "$SVC_CADDY"
        if [ "$MODE" = nginx ] && [ -n "$NGINX_CONF_DIR" ]; then
            rm -f "$NGINX_CONF_DIR/$NGINX_CONF_NAME"; nginx_reload >/dev/null 2>&1
        fi
    fi
    OPENED_PORTS=""

    step "获取 VPS 公网 IP"
    PUBLIC_IP=$(get_public_ip)
    if [ -z "$PUBLIC_IP" ]; then
        read -rp "  自动获取失败，请手动输入 VPS 公网 IP: " PUBLIC_IP
    fi
    info "公网 IP: $PUBLIC_IP"

    collect_input
    REMOTE_PORT=$(pick_remote_port) || die "$REMOTE_PORT_MIN-$REMOTE_PORT_MAX 范围内没有空闲端口"

    print_summary
    local c
    read -rp "确认开始安装？[Y/n]: " c
    [[ "$c" =~ ^[nN] ]] && { echo "已取消"; return 1; }

    # ---- 以下全自动 ----
    install_frps
    setup_frps_service
    open_port "$FRPS_PORT"
    info "frps 服务已启动并设置开机自启"

    case "$MODE" in
        caddy)
            setup_caddy
            open_port 443
            [ "$HTTP80_FREE" = 1 ] && open_port 80 ;;
        caddy_dns)
            setup_caddy
            open_port "$HTTPS_PORT" ;;
        nginx)
            setup_nginx ;;
    esac

    save_config
    write_client_files
    install_self
    post_check

    echo
    echo -e "${G}${W}🎉 VPS 端安装完成！${N}"
    show_info
    show_client
    echo -e "退出菜单后，在 VPS 上输入 ${W}nasfrp${N} 可再次打开"
}

# =====================================================================
#  菜单功能
# =====================================================================
status_line() {
    local s1 s2
    if svc_active "$SVC_FRPS"; then s1="${G}运行中${N}"; else s1="${R}已停止${N}"; fi
    if [ "$MODE" = nginx ]; then
        if pgrep -x nginx >/dev/null 2>&1 || pgrep nginx >/dev/null 2>&1; then s2="${G}Nginx 运行中${N}"; else s2="${R}Nginx 已停止${N}"; fi
    else
        if svc_active "$SVC_CADDY"; then s2="${G}Caddy 运行中${N}"; else s2="${R}Caddy 已停止${N}"; fi
    fi
    echo -e "  frps: $s1    反代: $s2"
}

nas_online() {   # 隧道端口有监听 = NAS 已连上
    port_in_use "$REMOTE_PORT"
}

show_info() {
    load_config
    local url="https://$DOMAIN"; [ "$HTTPS_PORT" != 443 ] && url="$url:$HTTPS_PORT"
    local mode_txt need_ports="$FRPS_PORT"
    case "$MODE" in
        caddy)     mode_txt="Caddy（独占 443，自动证书）"; need_ports="$need_ports, 443$([ "$HTTP80_FREE" = 1 ] && echo ', 80')" ;;
        nginx)     mode_txt="现有 Nginx（共用 443）  $NGINX_CONF_DIR/$NGINX_CONF_NAME" ;;
        caddy_dns) mode_txt="Caddy（端口 $HTTPS_PORT，CF DNS 证书）"; need_ports="$need_ports, $HTTPS_PORT" ;;
    esac
    echo
    echo -e "${W}──────────────────── 配置信息 ────────────────────${N}"
    status_line
    if nas_online; then echo -e "  NAS : ${G}已连接${N}"; else echo -e "  NAS : ${Y}未连接${N}（请在 NAS 上运行 frpc，见菜单 3）"; fi
    echo
    echo -e "  VPS 公网 IP      : ${W}$PUBLIC_IP${N}"
    echo -e "  frps 监听端口    : ${W}$FRPS_PORT${N}"
    echo -e "  连接密钥 token   : ${W}$TOKEN${N}"
    echo -e "  反代域名         : ${W}$DOMAIN${N}"
    echo -e "  访问地址         : ${W}$url${N}"
    echo    "  反代方式         : $mode_txt"
    echo    "  NAS 服务         : $([ "$NAS_HTTPS" = y ] && echo https || echo http)://127.0.0.1:$NAS_PORT（NAS 本机）"
    echo    "  隧道内部端口     : 127.0.0.1:$REMOTE_PORT（仅 VPS 本机，不对外）"
    echo    "  frp 版本         : v$FRP_VER"
    echo
    echo -e "  需对外开放的端口 : ${Y}$need_ports${N}（TCP）"
    echo    "  ⚠ 如果 VPS 厂商有「安全组 / 防火墙」面板，请在面板里也放行以上端口"
    echo -e "${W}──────────────────────────────────────────────────${N}"
}

show_client() {
    load_config
    echo
    echo -e "${W}──────────── NAS 端配置（复制到 NAS 上使用）────────────${N}"
    echo -e "${B}① frpc.toml${N}（文件也保存在 VPS 的 $CLIENT_DIR/frpc.toml）"
    echo
    cat "$CLIENT_DIR/frpc.toml"
    echo
    echo -e "${B}② docker-compose.yml${N}（和 frpc.toml 放在同一个目录）"
    echo
    cat "$CLIENT_DIR/docker-compose.yml"
    echo
    echo -e "${B}③ 或者直接用 docker run${N}（把 frpc.toml 放到 /volume1/docker/frpc/ 下）"
    echo
    echo "docker run -d --name frpc --restart=always --network host \\"
    echo "  -v /volume1/docker/frpc/frpc.toml:/etc/frp/frpc.toml:ro \\"
    echo "  fatedier/frpc:v$FRP_VER -c /etc/frp/frpc.toml"
    echo -e "${W}────────────────────────────────────────────────────────${N}"
}

change_port() {
    load_config
    echo
    echo "  1. 修改 frps 监听端口（当前 $FRPS_PORT）"
    if [ "$MODE" = caddy_dns ]; then
        echo "  2. 修改 HTTPS 访问端口（当前 $HTTPS_PORT）"
    else
        echo "  2. 修改 HTTPS 访问端口（当前模式固定为 443，不可修改）"
    fi
    echo "  0. 返回"
    local c new old
    read -rp "  请选择: " c
    case "$c" in
        1)
            while :; do
                read -rp "  新的 frps 监听端口: " new
                valid_port "$new" || { warn "端口无效"; continue; }
                [ "$new" = "$FRPS_PORT" ] && { info "端口未变化"; return; }
                [[ "$new" == 80 || "$new" == 443 || "$new" == "$HTTPS_PORT" ]] && { warn "该端口已被反代使用"; continue; }
                port_in_use "$new" && { warn "端口 $new 已被 $(port_proc "$new") 占用"; continue; }
                break
            done
            old=$FRPS_PORT; FRPS_PORT=$new
            write_frps_conf
            svc_restart "$SVC_FRPS"
            close_port "$old"; open_port "$new"
            save_config; write_client_files
            info "frps 监听端口已改为 $new"
            warn "请同步修改 NAS 上 frpc.toml 的 serverPort = $new 并重启 frpc"
            warn "如果 VPS 厂商有安全组，请放行 TCP $new"
            ;;
        2)
            [ "$MODE" = caddy_dns ] || { warn "当前模式下 HTTPS 端口固定为 443"; return; }
            while :; do
                read -rp "  新的 HTTPS 访问端口: " new
                valid_port "$new" || { warn "端口无效"; continue; }
                [ "$new" = "$HTTPS_PORT" ] && { info "端口未变化"; return; }
                [ "$new" = "$FRPS_PORT" ] && { warn "不能与 frps 端口相同"; continue; }
                port_in_use "$new" && { warn "端口 $new 已被 $(port_proc "$new") 占用"; continue; }
                break
            done
            old=$HTTPS_PORT; HTTPS_PORT=$new
            write_caddyfile
            svc_restart "$SVC_CADDY"
            close_port "$old"; open_port "$new"
            save_config
            info "HTTPS 端口已改为 $new，访问地址：https://$DOMAIN:$new"
            warn "如果 VPS 厂商有安全组，请放行 TCP $new"
            ;;
    esac
}

restart_all() {
    load_config
    svc_restart "$SVC_FRPS" && info "frps 已重启"
    if [ "$MODE" = nginx ]; then
        nginx_reload && info "Nginx 已重载"
    else
        svc_restart "$SVC_CADDY" && info "Caddy 已重启"
    fi
    sleep 1; status_line
}

show_logs() {
    load_config
    echo -e "\n${B}── frps 日志（最近 30 行）──${N}"
    tail -n 30 "$LOG_DIR/frps.log" 2>/dev/null || echo "（暂无）"
    if [ "$MODE" != nginx ]; then
        echo -e "\n${B}── Caddy 日志（最近 20 行）──${N}"
        tail -n 20 "$LOG_DIR/caddy.log" 2>/dev/null || echo "（暂无）"
        echo -e "\n${B}── Caddy 启动输出 ──${N}"
        if [ "$INIT" = systemd ]; then
            journalctl -u "$SVC_CADDY" -n 15 --no-pager 2>/dev/null
        else
            tail -n 15 "$LOG_DIR/$SVC_CADDY.out.log" 2>/dev/null
        fi
    fi
}

uninstall() {
    load_config
    local c
    read -rp "确认卸载 nasfrp？（输入 yes 确认）: " c
    [ "$c" = yes ] || { echo "已取消"; return; }
    svc_remove "$SVC_FRPS"
    svc_remove "$SVC_CADDY"
    if [ "$MODE" = nginx ] && [ -n "$NGINX_CONF_DIR" ]; then
        rm -f "$NGINX_CONF_DIR/$NGINX_CONF_NAME"
        nginx_reload >/dev/null 2>&1
        [ -x "$ACME_SH" ] && "$ACME_SH" --remove -d "$DOMAIN" >/dev/null 2>&1
    fi
    local p
    for p in $OPENED_PORTS; do close_port "$p"; done
    rm -rf "$BASE_DIR" "$CONF_DIR" "$LOG_DIR" "$CADDY_DATA" "$ACME_WEBROOT" "$SELF_PATH"
    info "卸载完成"
    exit 0
}

menu() {
    check_root; detect_os
    local c
    while :; do
        load_config
        clear
        echo -e "${B}${W}"
        echo "  ┌──────────────────────────────────┐"
        echo "  │      nasfrp 管理菜单 (VPS → NAS)   │"
        echo "  └──────────────────────────────────┘"
        echo -e "${N}"
        status_line
        echo -e "  域名: ${W}$DOMAIN${N}    frps 端口: ${W}$FRPS_PORT${N}"
        echo
        echo "  1. 修改监听端口"
        echo "  2. 查看配置信息（端口 / 密钥 / 域名）"
        echo "  3. 查看 NAS 端 frpc 配置"
        echo "  4. 重启服务"
        echo "  5. 查看运行日志"
        echo "  6. 重新安装"
        echo "  7. 卸载"
        echo "  0. 退出"
        echo
        read -rp "  请选择 [0-7]: " c
        case "$c" in
            1) change_port ;;
            2) show_info ;;
            3) show_client ;;
            4) restart_all ;;
            5) show_logs ;;
            6) do_install ;;
            7) uninstall ;;
            0) clear; echo -e "已退出，输入 ${W}nasfrp${N} 可再次打开菜单"; exit 0 ;;
            *) continue ;;   # 输入无效：直接刷新菜单
        esac
        pause   # 无论执行哪一项，按任意键返回主菜单
    done
}

# =====================================================================
#  入口
# =====================================================================
first_install() {
    do_install || exit 0          # 首次安装时取消则直接退出
    pause                          # 安装完成，按任意键进入主菜单
    menu                           # 停留在主菜单，按 0 才退出
}

case "${1:-}" in
    install)   first_install ;;
    uninstall) check_root; detect_os; uninstall ;;
    info)      check_root; detect_os; show_info ;;
    *)
        if [ -f "$CONF_FILE" ]; then
            menu
        else
            first_install
        fi ;;
esac

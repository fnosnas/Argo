#!/bin/sh
# VLESS + XHTTP + TLS(TCP) 一键脚本 (Cloudflare 优选域名)
# 支持 Alpine(OpenRC) / Debian / Ubuntu(systemd)
# shellcheck disable=SC2059,SC1090,SC1091

NAME=xray-xhttp
DIR=/etc/xray-xhttp
BINDIR=/usr/local/xray-xhttp
BIN=$BINDIR/xray
CONF=$DIR/config.json
ENVF=$DIR/node.env
LOG=/var/log/xray-xhttp.log
UNIT=/etc/systemd/system/$NAME.service
RC=/etc/init.d/$NAME
# 固定内核版本, 避免上游改配置格式后脚本失效; 想追新版: XRAY_VER=latest sh xhttp.sh
XRAY_VER=${XRAY_VER:-v26.12.22}
CF_PORTS="443 2053 2083 2087 2096 8443"

ok()   { printf '\033[32m[正常]\033[0m %s\n' "$*"; }
bad()  { printf '\033[31m[异常]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[注意]\033[0m %s\n' "$*"; }
info() { printf '\033[36m==>\033[0m %s\n' "$*"; }

ask() { # ask 提示 变量名
    printf '%s' "$1"
    IFS= read -r "$2" </dev/tty || exit 1
}

pause() {
    printf '\n按任意键返回主菜单...'
    old=$(stty -g </dev/tty 2>/dev/null)
    stty -icanon -echo min 1 time 0 </dev/tty 2>/dev/null
    dd bs=1 count=1 </dev/tty >/dev/null 2>&1
    [ -n "$old" ] && stty "$old" </dev/tty
    echo
}

detect_os() {
    [ -r /etc/os-release ] || return 1
    OS=$(. /etc/os-release; echo "$ID")
    case "$OS" in
        alpine) INIT=openrc ;;
        debian|ubuntu) INIT=systemd ;;
        *) return 1 ;;
    esac
}

svc() { # svc start|stop|restart|active|enable|disable|enabled
    if [ "$INIT" = systemd ]; then
        case $1 in
            active)  systemctl is-active --quiet $NAME ;;
            enabled) systemctl is-enabled --quiet $NAME ;;
            *)       systemctl "$1" $NAME >/dev/null 2>&1 ;;
        esac
    else
        case $1 in
            active)  rc-service $NAME status >/dev/null 2>&1 ;;
            enabled) rc-update show default 2>/dev/null | grep -q "$NAME" ;;
            enable)  rc-update add $NAME default >/dev/null 2>&1 ;;
            disable) rc-update del $NAME default >/dev/null 2>&1 ;;
            *)       rc-service $NAME "$1" >/dev/null 2>&1 ;;
        esac
    fi
}

install_deps() {
    info "安装依赖"
    if [ "$OS" = alpine ]; then
        apk add --no-cache curl unzip openssl ca-certificates iproute2 iproute2-ss bind-tools
    else
        export DEBIAN_FRONTEND=noninteractive
        apt-get update && apt-get install -y curl unzip openssl ca-certificates iproute2 dnsutils
    fi
}

download_xray() {
    case $(uname -m) in
        x86_64|amd64)  arch=64 ;;
        aarch64|arm64) arch=arm64-v8a ;;
        armv7*)        arch=arm32-v7a ;;
        i?86)          arch=32 ;;
        *) bad "不支持的 CPU 架构: $(uname -m)"; return 1 ;;
    esac
    info "下载 Xray-core ($arch)"
    tmp=$(mktemp -d) || return 1
    base=https://github.com/XTLS/Xray-core/releases
    if [ "$XRAY_VER" = latest ]; then url=$base/latest/download/Xray-linux-$arch.zip
    else url=$base/download/$XRAY_VER/Xray-linux-$arch.zip; fi
    if curl -fL --retry 3 --connect-timeout 15 -o "$tmp/x.zip" "$url" &&
       curl -fsSL --retry 3 --connect-timeout 15 -o "$tmp/x.dgst" "$url.dgst"; then
        want=$(grep -i '256' "$tmp/x.dgst" | head -n1 | awk '{print $NF}')
        got=$(sha256sum "$tmp/x.zip" | awk '{print $1}')
        if [ -n "$want" ] && [ "$want" = "$got" ]; then
            mkdir -p $BINDIR && unzip -oq "$tmp/x.zip" xray -d $BINDIR && chmod 755 $BIN
            rc=$?
        else
            bad "文件校验失败"; rc=1
        fi
    else
        bad "下载失败, 请检查 VPS 能否访问 github.com"; rc=1
    fi
    rm -rf "$tmp"
    return $rc
}

port_busy() { ss -lnt 2>/dev/null | awk '{print $4}' | grep -q "[:.]$1\$"; }

input_params() {
    while :; do
        ask "请输入你的域名 (例 node.example.com): " DOMAIN
        DOMAIN=$(printf '%s' "$DOMAIN" | tr -d ' \r' | tr 'A-Z' 'a-z')
        printf '%s' "$DOMAIN" | grep -Eq '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$' && break
        bad "域名格式不对"
    done
    while :; do
        ask "请输入端口 (可用: $CF_PORTS, 回车=443): " PORT
        PORT=$(printf '%s' "${PORT:-443}" | tr -d ' \r')
        case $PORT in *[!0-9]*) bad "端口必须是数字"; continue ;; esac
        { [ "${#PORT}" -le 5 ] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ]; } || { bad "端口范围 1-65535"; continue; }
        case " $CF_PORTS " in
            *" $PORT "*) ;;
            *) warn "Cloudflare 不代理端口 $PORT, 优选域名会连不上"
               ask "仍要使用吗? (y/N): " yn
               [ "$yn" = y ] || continue ;;
        esac
        break
    done
    while :; do
        ask "请输入优选域名或优选IP (回车=先用自己的域名): " PREF
        PREF=$(printf '%s' "${PREF:-$DOMAIN}" | tr -d ' \r')
        printf '%s' "$PREF" | grep -Eq '^[A-Za-z0-9.-]+$' && break
        bad "只填域名或 IPv4, 不要带 http:// 和端口"
    done
}

write_config() {
    listen=0.0.0.0
    [ -s /proc/net/if_inet6 ] && listen=::
    cat >$CONF <<EOF
{
  "log": { "loglevel": "warning", "access": "none" },
  "inbounds": [{
    "listen": "$listen",
    "port": $PORT,
    "protocol": "vless",
    "settings": { "clients": [{ "id": "$UUID" }], "decryption": "none" },
    "streamSettings": {
      "network": "xhttp",
      "security": "tls",
      "tlsSettings": {
        "alpn": ["h2", "http/1.1"],
        "certificates": [{ "certificateFile": "$DIR/cert.pem", "keyFile": "$DIR/key.pem" }]
      },
      "xhttpSettings": { "path": "$XPATH", "mode": "auto" }
    }
  }],
  "outbounds": [{ "protocol": "freedom", "tag": "direct" }]
}
EOF
}

write_service() {
    if [ "$INIT" = systemd ]; then
        cat >$UNIT <<EOF
[Unit]
Description=VLESS XHTTP (Xray)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStart=$BIN run -c $CONF
Restart=always
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=true
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
        cat >/etc/systemd/system/$NAME-health.service <<EOF
[Unit]
Description=$NAME health check
[Service]
Type=oneshot
ExecStart=/bin/sh $BINDIR/health.sh
EOF
        cat >/etc/systemd/system/$NAME-health.timer <<EOF
[Unit]
Description=$NAME health check timer
[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
[Install]
WantedBy=timers.target
EOF
        restart_cmd="systemctl restart $NAME"
    else
        cat >$RC <<EOF
#!/sbin/openrc-run
name="$NAME"
command="$BIN"
command_args="run -c $CONF"
supervisor=supervise-daemon
respawn_delay=5
respawn_max=0
output_log="$LOG"
error_log="$LOG"
rc_ulimit="-n 65535"
depend() { need net; after firewall; }
EOF
        chmod 755 $RC
        restart_cmd="rc-service $NAME restart"
    fi
    # 保活: 进程崩溃由 systemd/supervise-daemon 拉起; 假死由这里检测
    cat >$BINDIR/health.sh <<EOF
#!/bin/sh
code=\$(curl -sk -m 8 -o /dev/null -w '%{http_code}' https://127.0.0.1:$PORT/)
[ "\$code" = 000 ] || exit 0
sleep 10
code=\$(curl -sk -m 8 -o /dev/null -w '%{http_code}' https://127.0.0.1:$PORT/)
[ "\$code" = 000 ] && $restart_cmd
exit 0
EOF
}

enable_health() {
    if [ "$INIT" = systemd ]; then
        systemctl daemon-reload
        systemctl enable --now $NAME-health.timer >/dev/null 2>&1
    else
        mkdir -p /etc/crontabs
        sed -i "/$NAME/d" /etc/crontabs/root 2>/dev/null
        echo "*/2 * * * * /bin/sh $BINDIR/health.sh" >>/etc/crontabs/root
        rc-update add crond default >/dev/null 2>&1
        rc-service crond restart >/dev/null 2>&1
    fi
}

open_firewall() {
    FW=none
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
        ufw status | grep -q "^$PORT/tcp" || { ufw allow "$PORT/tcp" >/dev/null && FW=ufw; }
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd -q --query-port="$PORT/tcp" || {
            firewall-cmd -q --permanent --add-port="$PORT/tcp" && firewall-cmd -q --reload && FW=firewalld; }
    elif command -v iptables >/dev/null 2>&1 && iptables -S INPUT 2>/dev/null | grep -q -- '-P INPUT DROP'; then
        iptables -C INPUT -p tcp --dport "$PORT" -j ACCEPT 2>/dev/null ||
            { iptables -I INPUT -p tcp --dport "$PORT" -j ACCEPT && FW=iptables; }
        warn "iptables 规则重启后可能丢失, 请自行持久化"
    fi
}

close_firewall() {
    case ${FW:-none} in
        ufw) ufw delete allow "$PORT/tcp" >/dev/null 2>&1 ;;
        firewalld) firewall-cmd -q --permanent --remove-port="$PORT/tcp"; firewall-cmd -q --reload ;;
        iptables) iptables -D INPUT -p tcp --dport "$PORT" -j ACCEPT 2>/dev/null ;;
    esac
}

load_env() { [ -r $ENVF ] && . $ENVF; }

node_link() {
    p=$(printf '%s' "$XPATH" | sed 's#/#%2F#g')
    echo "vless://$UUID@$PREF:$PORT?encryption=none&security=tls&sni=$DOMAIN&fp=chrome&alpn=h2&type=xhttp&host=$DOMAIN&path=$p&mode=packet-up#XHTTP-$DOMAIN"
}

show_node() {
    echo
    echo "================ 节点链接 (整行复制) ================"
    node_link
    echo "====================================================="
    echo "地址=$PREF  端口=$PORT  UUID=$UUID"
    echo "传输=xhttp  模式=packet-up  路径=$XPATH"
    echo "TLS=开  SNI=Host=$DOMAIN  ALPN=h2"
    echo
    warn "Cloudflare 后台还要手动做 (脚本无法代办):"
    echo "  1) DNS: $DOMAIN 的 A 记录指向 ${IP:-本机IP}, 打开橙色云朵(已代理)"
    echo "  2) SSL/TLS 加密模式选 \"完全 Full\" (不是 灵活, 也不是 完全(严格))"
    echo "  3) 云厂商安全组放行 TCP $PORT"
}

do_install() {
    input_params
    install_deps || { bad "依赖安装失败"; return 1; }
    # 重装时保留原 UUID 和路径, 客户端不用改
    OLD_UUID='' OLD_PATH=''
    new_domain=$DOMAIN new_port=$PORT new_pref=$PREF
    if load_env; then OLD_UUID=$UUID OLD_PATH=$XPATH; svc stop; fi
    if port_busy "$new_port"; then
        bad "端口 $new_port 已被占用:"; ss -lntp | grep "[:.]$new_port "
        [ -r $ENVF ] && svc start
        return 1
    fi
    download_xray || { [ -r $ENVF ] && svc start; return 1; }
    [ -r $ENVF ] && close_firewall
    DOMAIN=$new_domain PORT=$new_port PREF=$new_pref
    info "生成配置和证书"
    mkdir -p $DIR && chmod 700 $DIR
    UUID=${OLD_UUID:-$($BIN uuid)}
    XPATH=${OLD_PATH:-/$(openssl rand -hex 8)}
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj "/CN=$DOMAIN" -addext "subjectAltName=DNS:$DOMAIN" \
        -keyout $DIR/key.pem -out $DIR/cert.pem 2>/dev/null || { bad "证书生成失败"; return 1; }
    chmod 600 $DIR/key.pem
    write_config
    $BIN run -test -c $CONF >/dev/null 2>&1 || { $BIN run -test -c $CONF; bad "配置校验失败"; return 1; }

    info "设置开机自启和保活"
    write_service
    open_firewall
    IP=$(curl -4 -s -m 10 https://www.cloudflare.com/cdn-cgi/trace | sed -n 's/^ip=//p')
    cat >$ENVF <<EOF
DOMAIN='$DOMAIN'
PORT='$PORT'
PREF='$PREF'
UUID='$UUID'
XPATH='$XPATH'
FW='$FW'
IP='$IP'
EOF
    chmod 600 $ENVF
    [ "$INIT" = systemd ] && systemctl daemon-reload
    svc enable
    svc restart
    enable_health
    sleep 2
    if svc active && port_busy "$PORT"; then
        ok "服务已启动"
    else
        bad "服务启动失败, 请回主菜单选 3 诊断"
    fi
    show_node
}

do_uninstall() {
    ask "确定卸载吗? (y/N): " yn
    [ "$yn" = y ] || return 0
    load_env && close_firewall
    if [ "$INIT" = systemd ]; then
        systemctl disable --now $NAME-health.timer >/dev/null 2>&1
        svc stop; svc disable
        rm -f $UNIT /etc/systemd/system/$NAME-health.service /etc/systemd/system/$NAME-health.timer
        systemctl daemon-reload
    else
        svc stop; svc disable
        rm -f $RC
        sed -i "/$NAME/d" /etc/crontabs/root 2>/dev/null
        rc-service crond restart >/dev/null 2>&1
    fi
    rm -rf $DIR $BINDIR $LOG
    ok "已卸载 (curl 等系统依赖保留)"
}

# 启动一个临时客户端, 走完整代理链路测试 TCP 和 UDP
# 用法: probe 连接地址 [证书指纹]
probe() {
    t=$(mktemp -d) || return 1
    pin=''
    [ -n "${2:-}" ] && pin=", \"pinnedPeerCertSha256\": \"$2\""
    cat >"$t/c.json" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    { "listen": "127.0.0.1", "port": 39808, "protocol": "socks" },
    { "listen": "127.0.0.1", "port": 39853, "protocol": "dokodemo-door",
      "settings": { "address": "1.1.1.1", "port": 53, "network": "udp" } }
  ],
  "outbounds": [{
    "protocol": "vless",
    "settings": { "address": "$1", "port": $PORT, "id": "$UUID", "encryption": "none" },
    "streamSettings": {
      "network": "xhttp",
      "security": "tls",
      "tlsSettings": { "serverName": "$DOMAIN", "alpn": ["h2"], "fingerprint": "chrome"$pin },
      "xhttpSettings": { "host": "$DOMAIN", "path": "$XPATH", "mode": "packet-up" }
    }
  }]
}
EOF
    $BIN run -c "$t/c.json" >"$t/log" 2>&1 &
    pid=$!
    sleep 2
    TCP_OK=0 UDP_OK=0
    code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' -x socks5h://127.0.0.1:39808 https://www.gstatic.com/generate_204)
    [ "$code" = 204 ] && TCP_OK=1
    dig +short +time=5 +tries=2 -p 39853 @127.0.0.1 example.com A 2>/dev/null | grep -q '^[0-9]' && UDP_OK=1
    PROBE_LOG=$(tail -n 5 "$t/log")
    kill $pid 2>/dev/null; wait $pid 2>/dev/null
    rm -rf "$t"
}

report_probe() { # report_probe 名称
    if [ $TCP_OK = 1 ]; then ok "$1: TCP 代理通"; else bad "$1: TCP 代理不通"; echo "$PROBE_LOG"; fi
    if [ $UDP_OK = 1 ]; then ok "$1: UDP 转发通"; else bad "$1: UDP 转发不通"; fi
}

do_diagnose() {
    load_env || { bad "还没有安装 (请先选 1)"; return 1; }
    [ -x $BIN ] || { bad "Xray 程序丢失, 请重新安装"; return 1; }

    echo "--- 1. 服务 ---"
    if svc active; then ok "服务运行中"; else bad "服务没运行, 尝试启动"; svc restart; sleep 2; svc active && ok "已拉起"; fi
    if svc enabled; then ok "开机自启已设置"; else bad "开机自启未设置, 正在补上"; svc enable; fi
    if $BIN run -test -c $CONF >/dev/null 2>&1; then ok "配置文件正确"; else bad "配置文件错误:"; $BIN run -test -c $CONF 2>&1 | tail -n 5; fi
    if port_busy "$PORT"; then ok "端口 $PORT 监听中"; ss -lntp | grep "[:.]$PORT " | head -n 2
    else bad "端口 $PORT 没有监听"; fi

    echo "--- 2. VPS 出网 ---"
    if [ "$(curl -s -m 10 -o /dev/null -w '%{http_code}' https://www.gstatic.com/generate_204)" = 204 ]; then
        ok "TCP 出网正常"; else bad "VPS 访问外网失败 (查 DNS/路由)"; fi
    if dig +short +time=5 +tries=2 @1.1.1.1 example.com A 2>/dev/null | grep -q '^[0-9]'; then
        ok "UDP 出网正常"; else bad "UDP 出网失败 (服务商或防火墙拦了 UDP)"; fi

    echo "--- 3. 本机代理链路 (不经过 Cloudflare) ---"
    pin=$(openssl x509 -in $DIR/cert.pem -outform DER | sha256sum | awk '{print $1}')
    probe 127.0.0.1 "$pin"
    report_probe "本机"

    echo "--- 4. 域名和 Cloudflare ---"
    res=$(dig +short +time=5 A "$DOMAIN" | grep '^[0-9]' | tr '\n' ' ')
    if [ -z "$res" ]; then bad "$DOMAIN 查不到 A 记录"
    else
        echo "$DOMAIN -> $res"
        case " $res" in *" ${IP:-unknown} "*) bad "解析到了 VPS 本身: 橙色云朵没打开" ;; *) ok "解析结果不是 VPS 直连 IP" ;; esac
    fi
    code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' "https://$DOMAIN:$PORT/")
    case $code in
        404|400|200) ok "经 Cloudflare 访问有回应 (HTTP $code)" ;;
        521) bad "521: CF 连不上源站. 查服务是否运行, 安全组是否放行 TCP $PORT" ;;
        522) bad "522: 连接超时. 多半是安全组/防火墙拦截, 或 DNS 里 IP 填错" ;;
        520) bad "520: 源站返回异常. 检查 SSL 模式是否为 Full" ;;
        525) bad "525: TLS 握手失败. 检查 SSL 模式为 Full, 以及端口是否被别的程序占用" ;;
        526) bad "526: 你选了 完全(严格). 改成 完全 Full" ;;
        403) bad "403: 被 CF 防火墙/WAF 拦截, 检查安全规则和 Bot 防护" ;;
        000) bad "连不上: 证书/端口/橙色云朵有问题, 或端口不在 $CF_PORTS 内" ;;
        *)   warn "HTTP $code, 请对照 Cloudflare 错误码检查" ;;
    esac

    echo "--- 5. 完整链路 (经优选地址 $PREF) ---"
    probe "$PREF"
    report_probe "优选"
    if [ $TCP_OK = 0 ]; then
        if [ "$PREF" != "$DOMAIN" ]; then
            probe "$DOMAIN"
            if [ $TCP_OK = 1 ]; then warn "用自己域名能通: 是优选地址失效, 换一个即可"
            else warn "自己域名也不通: 按第 4 步的提示检查 Cloudflare"; fi
        fi
    else
        ok "服务端没问题. 如果手机/电脑仍不通: 更新客户端内核, 或在你本地网络换优选地址"
    fi

    echo "--- 最近日志 ---"
    if [ "$INIT" = systemd ]; then journalctl -u $NAME -n 8 --no-pager 2>/dev/null
    else tail -n 8 $LOG 2>/dev/null; fi
    show_node
}

main() {
    [ "$(id -u)" = 0 ] || { bad "请用 root 运行"; exit 1; }
    detect_os || { bad "只支持 Alpine / Debian / Ubuntu"; exit 1; }
    [ -r /dev/tty ] || { bad "需要在交互式终端里运行"; exit 1; }
    while :; do
        clear 2>/dev/null
        echo "=============================="
        echo "  VLESS + XHTTP + TCP 管理脚本"
        echo "=============================="
        echo "  1. 安装"
        echo "  2. 卸载"
        echo "  3. 诊断"
        echo "  0. 退出"
        echo "=============================="
        ask "请选择: " choice
        case $choice in
            1) do_install; pause ;;
            2) do_uninstall; pause ;;
            3) do_diagnose; pause ;;
            0) exit 0 ;;
            *) bad "无效选项"; sleep 1 ;;
        esac
    done
}

main

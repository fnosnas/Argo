#!/usr/bin/env bash
# ============================================================
#  简易 BBR 一键脚本
#  功能：自动识别系统/架构 -> 检测 BBR -> 未开启则开启
#        内核不支持则安装官方最新稳定内核并开启 BBR+FQ 及内核加速
# ============================================================

RED='\033[31m'; GREEN='\033[32m'; YELLOW='\033[33m'; BLUE='\033[36m'; PLAIN='\033[0m'
SYSCTL_CONF="/etc/sysctl.d/99-bbr.conf"
NEED_REBOOT=0
STATUS_MSG=""

[[ $EUID -ne 0 ]] && echo -e "${RED}请使用 root 用户运行此脚本！${PLAIN}" && exit 1

# ---------------- 系统识别 ----------------
detect_system() {
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        OS_ID=${ID}
        OS_VER=${VERSION_ID}
        OS_NAME=${PRETTY_NAME}
        OS_CODENAME=${VERSION_CODENAME}
    else
        echo -e "${RED}无法识别系统（缺少 /etc/os-release）${PLAIN}"; exit 1
    fi
    ARCH=$(uname -m)
    KERNEL=$(uname -r)
    VIRT=$(systemd-detect-virt 2>/dev/null || echo "unknown")
    [[ -d /proc/vz && ! -d /proc/bc ]] && VIRT="openvz"
}

# ---------------- 状态检测 ----------------
bbr_supported() {
    grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null && return 0
    modprobe tcp_bbr >/dev/null 2>&1
    grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null
}
bbr_enabled() { [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" == "bbr" ]]; }
fq_enabled()  { [[ "$(sysctl -n net.core.default_qdisc 2>/dev/null)" == "fq" ]]; }
tune_enabled() { [[ -f $SYSCTL_CONF ]] && grep -q "tcp_fastopen" $SYSCTL_CONF; }

# ---------------- 开启 BBR + FQ + 内核加速 ----------------
enable_bbr() {
    echo -e "${YELLOW}正在写入 BBR + FQ 及内核加速参数...${PLAIN}"
    # 清理 /etc/sysctl.conf 中可能冲突的旧配置
    sed -i '/net.core.default_qdisc/d;/net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf 2>/dev/null

    cat > $SYSCTL_CONF <<EOF
# ===== BBR =====
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
# ===== 内核 TCP 加速 =====
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.ipv4.tcp_rmem = 4096 131072 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 8192
EOF
    echo "tcp_bbr" > /etc/modules-load.d/bbr.conf
    modprobe tcp_bbr >/dev/null 2>&1
    sysctl -p $SYSCTL_CONF >/dev/null 2>&1
}

# ---------------- 安装官方最新稳定内核 ----------------
install_kernel() {
    if [[ "$VIRT" == "openvz" || "$VIRT" == "lxc" ]]; then
        echo -e "${RED}当前为 ${VIRT} 容器虚拟化，无法更换内核，请联系商家或更换 KVM 架构 VPS。${PLAIN}"
        exit 1
    fi
    echo -e "${YELLOW}当前内核 ${KERNEL} 不支持 BBR，开始安装官方最新稳定内核...${PLAIN}"

    case "$ARCH" in
        x86_64)  DEB_ARCH="amd64" ;;
        aarch64) DEB_ARCH="arm64" ;;
        *) echo -e "${RED}暂不支持架构：$ARCH${PLAIN}"; exit 1 ;;
    esac

    case "$OS_ID" in
        debian)
            apt-get update
            if [[ -n "$OS_CODENAME" ]]; then
                echo "deb http://deb.debian.org/debian ${OS_CODENAME}-backports main" > /etc/apt/sources.list.d/backports.list
                apt-get update
                apt-get install -y -t ${OS_CODENAME}-backports linux-image-${DEB_ARCH} \
                    || apt-get install -y linux-image-${DEB_ARCH}
            else
                apt-get install -y linux-image-${DEB_ARCH}
            fi
            update-grub 2>/dev/null
            ;;
        ubuntu)
            apt-get update
            apt-get install -y linux-generic-hwe-${OS_VER} || apt-get install -y linux-generic
            update-grub 2>/dev/null
            ;;
        centos|rhel|rocky|almalinux|ol)
            MAJOR=${OS_VER%%.*}
            rpm --import https://www.elrepo.org/RPM-GPG-KEY-elrepo.org
            rpm --import https://www.elrepo.org/RPM-GPG-KEY-v2-elrepo.org 2>/dev/null
            yum install -y https://www.elrepo.org/elrepo-release-${MAJOR}.el${MAJOR}.elrepo.noarch.rpm
            yum --enablerepo=elrepo-kernel install -y kernel-ml || { echo -e "${RED}内核安装失败${PLAIN}"; exit 1; }
            if [[ "$MAJOR" == "7" ]]; then
                grub2-set-default 0
                grub2-mkconfig -o /boot/grub2/grub.cfg
            else
                grubby --set-default "$(ls -t /boot/vmlinuz-*elrepo* | head -n1)"
            fi
            ;;
        *)
            echo -e "${RED}暂不支持的系统：$OS_NAME${PLAIN}"; exit 1 ;;
    esac

    enable_bbr   # 预写配置，重启进入新内核后自动生效
    NEED_REBOOT=1
    echo -e "${GREEN}新内核安装完成！${PLAIN}"
    STATUS_MSG="${YELLOW}⚠ 新内核已安装，必须重启 VPS 后 BBR 才会生效（菜单选 2）！${PLAIN}"
}

# ---------------- 启动时自动检测处理 ----------------
auto_check() {
    echo -e "${BLUE}正在检测 BBR 状态...${PLAIN}"
    if bbr_supported; then
        if bbr_enabled && fq_enabled && tune_enabled; then
            STATUS_MSG="${GREEN}✔ 当前系统已安装 BBR，BBR + FQ 及内核加速功能已全部开启，无需任何操作！${PLAIN}"
        else
            echo -e "${YELLOW}内核支持 BBR，但未完全开启，正在开启...${PLAIN}"
            enable_bbr
            if bbr_enabled && fq_enabled; then
                echo -e "${GREEN}BBR 开启成功！${PLAIN}"
                NEED_REBOOT=1
                STATUS_MSG="${YELLOW}⚠ BBR + FQ 及内核加速已全部开启，建议重启 VPS 使所有参数完全生效（菜单选 2）！${PLAIN}"
            else
                STATUS_MSG="${RED}✘ BBR 开启失败，请检查系统日志。${PLAIN}"
            fi
        fi
    else
        install_kernel
    fi
}

# ---------------- 菜单功能 1：状态 ----------------
show_status() {
    local avail cc qd
    avail=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    qd=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    echo "------------------------------------------------"
    echo -e " 系统    : ${GREEN}${OS_NAME}${PLAIN}"
    echo -e " 架构    : ${GREEN}${ARCH}${PLAIN}   虚拟化: ${GREEN}${VIRT}${PLAIN}"
    echo -e " 内核    : ${GREEN}${KERNEL}${PLAIN}"
    echo -e " 可用算法: ${avail}"
    echo -e " 拥塞控制: ${GREEN}${cc}${PLAIN}   队列算法: ${GREEN}${qd}${PLAIN}"
    if bbr_supported; then
        echo -e " 内核支持: ${GREEN}支持 BBR${PLAIN}"
    else
        echo -e " 内核支持: ${RED}不支持 BBR${PLAIN}"
    fi
    if bbr_enabled; then
        echo -e " BBR 状态: ${GREEN}BBR 启动成功${PLAIN}"
    else
        echo -e " BBR 状态: ${RED}未启动${PLAIN}"
    fi
    tune_enabled && echo -e " 内核加速: ${GREEN}已开启${PLAIN}" || echo -e " 内核加速: ${RED}未开启${PLAIN}"
    echo "------------------------------------------------"
    if [[ $NEED_REBOOT == 1 ]]; then
        echo -e " ${YELLOW}⚠ 提示：配置已变更，请重启 VPS 使其完全生效（菜单选 2）${PLAIN}"
    elif bbr_enabled && fq_enabled && tune_enabled; then
        echo -e " ${GREEN}✔ 当前 BBR 安装及加速功能已全部开启${PLAIN}"
    fi
}

# ---------------- 菜单功能 2：重启 ----------------
do_reboot() {
    read -rp "确认立即重启 VPS？[y/N]: " yn
    [[ "$yn" =~ ^[Yy]$ ]] && { echo "正在重启..."; reboot; }
}

# ---------------- 主流程 ----------------
detect_system
clear
auto_check
show_status
echo -e "\n ${STATUS_MSG}"

while true; do
    echo -e "\n ${BLUE}简易 BBR 管理${PLAIN}"
    echo -e " ${GREEN}1.${PLAIN} 查看 BBR / 内核加速运行状态"
    echo -e " ${GREEN}2.${PLAIN} 重启 VPS"
    echo -e " ${GREEN}0.${PLAIN} 退出"
    read -rp " 请输入数字: " num
    case "$num" in
        1) show_status ;;
        2) do_reboot ;;
        0) exit 0 ;;
        *) echo -e "${RED}输入错误${PLAIN}" ;;
    esac
done

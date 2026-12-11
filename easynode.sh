#!/bin/bash

#################################################
# EasyNode
# VPS 一键节点部署工具
#
# Version: 1.3.3 (域名持久化 + 内存挡位自适应 + 健康守护自愈 + 优选节点同步版)
#################################################

set -e

# 本脚本依赖 bash（ RANDOM / {1..12} 等）；Alpine 默认无 bash，需先 apk add bash
if [ -z "${BASH_VERSION:-}" ]; then
    echo "请用 bash 运行本脚本（Alpine: apk add bash 后再执行）"
    exit 1
fi

VERSION="1.3.3"
VERBOSE=0
NO_PANEL=0
ACTION_ARG=""
for _arg in "$@"; do
    case "$_arg" in
        --verbose|-v) VERBOSE=1 ;;
        --no-panel) NO_PANEL=1 ;;
        *) [ -z "$ACTION_ARG" ] && ACTION_ARG="$_arg" ;;
    esac
done


#############################################
# 颜色（非终端或 NO_COLOR 时关闭）
#############################################

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    RED="\033[31m"
    GREEN="\033[32m"
    YELLOW="\033[33m"
    RESET="\033[0m"
else
    RED=""
    GREEN=""
    YELLOW=""
    RESET=""
fi


#############################################
# 基础变量
#############################################

BASE_DIR="/etc/easynode"
INSTALL_LOG="/var/log/easynode-install.log"
VERIFY_OK=0
DID_HEAVY_IO=0

# SSH 断开保护：忽略挂断信号（SIGHUP），防止 SSH 断线导致脚本中断
trap '' HUP


#############################################
# 内存挡位表（核心）
#
# 机器内存五花八门，但真实世界里几乎是这几个档：
#     64M / 128M / 256M / 512M / 1G 及以上
# 这里按实测内存自动落到对应挡位，并由挡位统一给出
# xray / cloudflared 的 GOMEMLIMIT + MemoryHigh + MemoryMax。
#
# 设计原则（对应 v1.2 的两个线上事故）：
#  1) 挡位越高给得越宽，不做"算术等比缩放"——1G 以上的机器上
#     xray 即使空载也要吃十几 MB，硬卡 50M 会被 cgroup OOM 杀掉，
#     而 OOM 杀人时 anon-rss 往往只有几十 KB，撑爆配额的是
#     Go 运行时的 file-rss / page cache / 内核账目。
#  2) MemoryHigh 与 MemoryMax 之间留足余量：MemoryHigh 一旦被
#     长期顶住，进程会把时间全耗在内存回收上，表现就是
#     "systemctl status 显示 active，节点却完全不可用"。
#  3) 1G+ 是"不设上限"挡：不写 MemorySwapMax、不加 CPUQuota，
#     只是给一个远高于真实工作集的护栏，防止异常暴涨吃光母机。
#
# 挡位对应关系（xray 真实工作集约 10-20MB，cloudflared 约 20-45MB）：
#   机器内存   GOMEMLIMIT(High/Max) xray      cloudflared
#   64M        24MiB (32M/40M)                28MiB (36M/44M)
#   128M       36MiB (48M/56M)                40MiB (52M/64M)
#   256M       56MiB (72M/88M)                60MiB (80M/96M)
#   512M       96MiB (96M/128M)               64MiB (80M/112M)
#   1G+        256MiB (256M/384M)             96MiB (128M/256M)
#
# 落挡容差（重要）：
#   商家说的"128M / 512M / 1G"是物理内存，装完系统后 /proc/meminfo 的
#   MemTotal 一定更小（内核镜像、保留内存、固件占用等，通常少 2%~10%）。
#   如果按标称值直接卡边界，就会出现：
#     - 标称 64M  的机器实测才 58M   → 掉到"比 64 更小"的兜底逻辑
#     - 标称 512M 的机器实测才 480M  → 被误判成 256 挡（挡位偏小，反而更危险）
#     - 标称 1G   的机器实测才 950M  → 被误判成 512 挡
#   所以判定阈值下浮约 10%，让"标称值"而不是"实测值"决定挡位。
#   注意：偏大的挡位只是限制更宽松，不会把机器撑爆；偏小才有卡死风险，
#   因此宁可靠大一挡。
#############################################

MEM_TIER=""
XRAY_GOMEMLIMIT=""; XRAY_MEM_HIGH=""; XRAY_MEM_MAX=""
CF_GOMEMLIMIT="";   CF_MEM_HIGH="";   CF_MEM_MAX=""

select_mem_tier(){
    # 取实测总内存（MB）：优先 /proc/meminfo（busybox 也一定有），退回 free
    if [ -r /proc/meminfo ]; then
        MEM_TOTAL=$(awk '/^MemTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null)
    fi
    [ -z "${MEM_TOTAL:-}" ] && MEM_TOTAL=$(free -m 2>/dev/null | awk '/^Mem:/ {print $2}')
    [ -z "${MEM_TOTAL:-}" ] && MEM_TOTAL=512

    # 落挡阈值（下浮 15% 再减 12MB，抵消装完系统后的内存损耗）：
    #   >858 → 1G+   (标称 1024)
    #   >423 → 512   (标称 512)
    #   >206 → 256   (标称 256)
    #   >97  → 128   (标称 128)
    #   其余 → 64
    # 为什么"百分比 + 固定值"两层：小机器的损耗里有一部分是固定的
    # （内核镜像/保留内存/固件通常吃掉 10MB 上下），对 1024MB 的机器只占 1%，
    # 对 128MB 的机器却占 8%。只按百分比下浮，小机器容易被误判掉挡。
    # 实测覆盖（约 15% 损耗 + 12MB 固定开销）：
    #   标称 1024 实测 910 → 1G+；标称 512 实测 452 → 512；
    #   标称 256 实测 226 → 256；标称 128 实测 113 → 128；标称 64 实测 56 → 64
    if   [ "$MEM_TOTAL" -gt 858 ]; then MEM_TIER=1G
    elif [ "$MEM_TOTAL" -gt 423 ]; then MEM_TIER=512
    elif [ "$MEM_TOTAL" -gt 206 ]; then MEM_TIER=256
    elif [ "$MEM_TOTAL" -gt 97  ]; then MEM_TIER=128
    else                                MEM_TIER=64
    fi

    case "$MEM_TIER" in
    64)
        XRAY_GOMEMLIMIT=24MiB; XRAY_MEM_HIGH=32M; XRAY_MEM_MAX=40M
        CF_GOMEMLIMIT=28MiB;   CF_MEM_HIGH=36M;   CF_MEM_MAX=44M
        ;;
    128)
        XRAY_GOMEMLIMIT=36MiB; XRAY_MEM_HIGH=48M; XRAY_MEM_MAX=56M
        CF_GOMEMLIMIT=40MiB;   CF_MEM_HIGH=52M;   CF_MEM_MAX=64M
        ;;
    256)
        XRAY_GOMEMLIMIT=56MiB; XRAY_MEM_HIGH=72M; XRAY_MEM_MAX=88M
        CF_GOMEMLIMIT=60MiB;   CF_MEM_HIGH=80M;   CF_MEM_MAX=96M
        ;;
    512)
        XRAY_GOMEMLIMIT=96MiB; XRAY_MEM_HIGH=96M; XRAY_MEM_MAX=128M
        CF_GOMEMLIMIT=64MiB;   CF_MEM_HIGH=80M;   CF_MEM_MAX=112M
        ;;
    1G)
        XRAY_GOMEMLIMIT=256MiB; XRAY_MEM_HIGH=256M; XRAY_MEM_MAX=384M
        CF_GOMEMLIMIT=96MiB;    CF_MEM_HIGH=128M;   CF_MEM_MAX=256M
        ;;
    esac

    echo -e "  挡位: ${GREEN}${MEM_TIER}${RESET}（可见 ${MEM_TOTAL}MB | xray ${XRAY_MEM_HIGH}/${XRAY_MEM_MAX} | cf ${CF_MEM_HIGH}/${CF_MEM_MAX}）"
}


#############################################
# Logo
#############################################

show_logo(){
echo -e "${GREEN}EasyNode v${VERSION}${RESET} — NAT VPS 一键节点部署"
echo "----------------------------------------"
}


#############################################
# Root 检查
#############################################

check_root(){
if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}请使用 root 用户运行${RESET}"
    exit 1
fi
}


#############################################
# 系统检测
#############################################

detect_os(){
if [ ! -f /etc/os-release ]; then
    echo -e "${RED}无法识别系统${RESET}"
    exit 1
fi

source /etc/os-release

OS=$ID
VERSION_ID=$VERSION_ID

case $OS in
debian|ubuntu)
    PKG="apt"
    ;;
alpine)
    PKG="apk"
    ;;
*)
    echo -e "${RED}暂不支持系统: $PRETTY_NAME${RESET}"
    exit 1
    ;;
esac
}


#############################################
# 架构检测
#############################################

detect_arch(){
ARCH=$(uname -m)

case $ARCH in
x86_64)
    ARCH_NAME="amd64"
    ;;
aarch64)
    ARCH_NAME="arm64"
    ;;
*)
    echo -e "${RED}暂不支持架构: $ARCH${RESET}"
    exit 1
    ;;
esac
}


#############################################
# 服务管理检测（systemd vs OpenRC）
#############################################

detect_init(){
    if command -v systemctl >/dev/null 2>&1; then
        INIT="systemd"
    elif command -v rc-service >/dev/null 2>&1; then
        INIT="openrc"
    else
        INIT="none"
    fi
}


#############################################
# 内存检查 + swap（新增：防 OOM）
#############################################

ensure_swap(){
echo "[1/6] 检查内存、Swap 与依赖"

# 兼容 busybox 的 free（alpine 无 -m 输出 Mem:/Swap: 行）
MEM_TOTAL=$(free -m 2>/dev/null | awk '/^Mem:/ {print $2}')
SWAP_TOTAL=$(free -m 2>/dev/null | awk '/^Swap:/ {print $2}')
[ -z "$MEM_TOTAL" ] && MEM_TOTAL=$(free 2>/dev/null | awk '/^Mem:/ {printf "%.0f", $2/1024}')
[ -z "$SWAP_TOTAL" ] && SWAP_TOTAL=$(free 2>/dev/null | awk '/^Swap:/ {printf "%.0f", $2/1024}')
[ -z "$MEM_TOTAL" ] && MEM_TOTAL=512
# busybox 变体的 free 可能没有 Swap 行，不兜底的话下面的 -lt 比较会报 test 语法错
[ -z "$SWAP_TOTAL" ] && SWAP_TOTAL=0

# 按实测内存落挡，并由挡位决定 xray / cloudflared 的内存限制（供 [4/6][5/6] 使用）
select_mem_tier

# 小内存（<=512MB）且 swap 不足（<256MB）→ 尝试创建 swap 防 OOM
if [ "$MEM_TOTAL" -le 512 ] && [ "$SWAP_TOTAL" -lt 256 ]; then
    # 先探测 swapon 是否可用（容器常禁 swapon：Operation not permitted）
    dd if=/dev/zero of=/tmp/.swaptest bs=1M count=1 oflag=direct 2>/dev/null
    chmod 600 /tmp/.swaptest 2>/dev/null
    mkswap /tmp/.swaptest >/dev/null 2>&1
    if swapon /tmp/.swaptest >/dev/null 2>&1; then
        swapoff /tmp/.swaptest >/dev/null 2>&1
        rm -f /tmp/.swaptest
    else
        rm -f /tmp/.swaptest
        echo -e "  ${YELLOW}⚠️ 容器禁止 swapon，跳过 swap${RESET}"
        return
    fi

    FREE_DISK=$(df -m / 2>/dev/null | awk 'NR==2 {print $4}')
    [ -z "$FREE_DISK" ] && FREE_DISK=1024

    if [ "$MEM_TOTAL" -lt 96 ]; then
        SWAP_SIZE=256
    elif [ "$FREE_DISK" -lt 1024 ]; then
        SWAP_SIZE=256
    else
        SWAP_SIZE=512
    fi

    if [ "$FREE_DISK" -lt $((SWAP_SIZE + 200)) ]; then
        if [ "$SWAP_SIZE" -eq 512 ] && [ "$FREE_DISK" -ge 456 ]; then
            SWAP_SIZE=256
        else
            echo -e "  ${YELLOW}⚠️ 可用磁盘不足（${FREE_DISK}MB），跳过 swap${RESET}"
            return
        fi
    fi

    dd if=/dev/zero of=/swapfile bs=1M count=$SWAP_SIZE oflag=direct 2>/dev/null || \
        dd if=/dev/zero of=/swapfile bs=1M count=$SWAP_SIZE conv=fdatasync 2>/dev/null

    chmod 600 /swapfile
    mkswap /swapfile >/dev/null 2>&1

    if swapon /swapfile >/dev/null 2>&1; then
        grep -q "swapfile" /etc/fstab 2>/dev/null || echo "/swapfile none swap sw 0 0" >> /etc/fstab
        echo -e "  ${GREEN}✓ 已创建并启用 ${SWAP_SIZE}MB swap${RESET}"
    else
        rm -f /swapfile
        echo -e "  ${YELLOW}⚠️ swap 启用失败，跳过${RESET}"
    fi
fi
}


#############################################
# 喘息机制（防低性能机器 OOM）
# 重操作之间：刷磁盘 + 释放 page cache + 停顿，避免内存峰值叠加
#############################################

breathe(){
[ "${DID_HEAVY_IO:-0}" -eq 1 ] || return 0
DID_HEAVY_IO=0
sync
{ echo 3 > /proc/sys/vm/drop_caches; } 2>/dev/null || true
sleep 1
}


#############################################
# 安装依赖（精简：去掉 wget/jq，--no-install-recommends）
#############################################

has_zip_tool(){
    command -v unzip >/dev/null 2>&1 && return 0
    command -v python3 >/dev/null 2>&1 && return 0
    command -v bsdtar >/dev/null 2>&1 && return 0
    if command -v busybox >/dev/null 2>&1 && busybox --list 2>/dev/null | grep -qx unzip; then
        return 0
    fi
    return 1
}

install_dependencies(){
NEED=""
command -v curl >/dev/null 2>&1 || NEED="$NEED curl"
has_zip_tool || NEED="$NEED unzip"

# 实时计算总可用内存（物理内存 + 已启用 Swap，MB）
local total_vm=512
if [ -r /proc/meminfo ]; then
    total_vm=$(awk '/^(MemTotal|SwapTotal):/ {s+=$2} END {printf "%.0f", s/1024}' /proc/meminfo 2>/dev/null || echo 512)
fi

# 小内存无足够 Swap 时，包管理器极易触发 OOM 杀进程/断 SSH；
# qrencode 属于可选功能：Alpine 需总内存+Swap >= 96MB，Debian/Ubuntu 需 >= 192MB 才默认安装。
if ! command -v qrencode >/dev/null 2>&1; then
    if [ "$PKG" = "apk" ] && [ "${total_vm:-0}" -ge 96 ]; then
        NEED="$NEED libqrencode-tools"
    elif [ "$PKG" = "apt" ] && [ "${total_vm:-0}" -ge 192 ]; then
        NEED="$NEED qrencode"
    fi
fi

if [ -z "$NEED" ]; then
    echo -e "  依赖: 已就绪"
    return
fi

echo "  安装依赖:${NEED}..."
DID_HEAVY_IO=1
case $PKG in
apt)
    export DEBIAN_FRONTEND=noninteractive
    sync
    { echo 3 > /proc/sys/vm/drop_caches; } 2>/dev/null || true
    apt-get -o Acquire::Languages=none -o APT::Periodic::Enable=0 -o APT::Cache-Start=4194304 -o APT::Cache-Grow=1048576 update -qq >/dev/null 2>&1
    sync
    { echo 3 > /proc/sys/vm/drop_caches; } 2>/dev/null || true
    apt-get -o Acquire::Languages=none -o APT::Cache-Start=4194304 -o APT::Cache-Grow=1048576 install -y -qq --no-install-recommends $NEED >/dev/null 2>&1
    apt-get clean >/dev/null 2>&1
    ;;
apk)
    apk add --no-cache -q $NEED
    ;;
esac
echo -e "  ${GREEN}✓ 依赖安装完成${RESET}"
}


#############################################
# 创建目录
#############################################

prepare_directory(){
mkdir -p "$BASE_DIR"
chmod 700 "$BASE_DIR"
}


#############################################
# 安装 Xray（精简：只解压二进制，跳过 geoip/geosite 省 29MB）
#############################################

install_xray(){
echo "[2/6] 安装 Xray"

if command -v xray >/dev/null 2>&1; then
    chmod +x "$(command -v xray)" 2>/dev/null || true
    if xray version >/dev/null 2>&1; then
        XRAY_VER=$(xray version | awk 'NR==1 {print $2}')
        echo -e "  ${GREEN}✓ Xray ${XRAY_VER} 已安装${RESET}"
        return
    fi
    echo -e "  ${YELLOW}⚠️ 残留 Xray 二进制损坏，重新安装...${RESET}"
    rm -f "$(command -v xray)"
fi

TMP=/tmp/xray.zip

case $ARCH_NAME in
amd64)
    URL="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-64.zip"
    ;;
arm64)
    URL="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-arm64-v8a.zip"
    ;;
esac

echo "  下载 Xray..."
DID_HEAVY_IO=1
curl -fsSL --retry 5 --connect-timeout 15 "$URL" -o "$TMP"

if command -v unzip >/dev/null 2>&1; then
    if ! unzip -p "$TMP" xray 2>/dev/null | dd of=/usr/local/bin/xray bs=1M oflag=direct 2>/dev/null; then
        if ! unzip -p "$TMP" xray 2>/dev/null | dd of=/usr/local/bin/xray bs=1M conv=fdatasync 2>/dev/null; then
            echo -e "${RED}Xray 解压失败${RESET}"
            rm -f "$TMP" /usr/local/bin/xray
            exit 1
        fi
    fi
elif command -v busybox >/dev/null 2>&1 && busybox --list 2>/dev/null | grep -qx unzip; then
    if ! busybox unzip -p "$TMP" xray 2>/dev/null | dd of=/usr/local/bin/xray bs=1M conv=fdatasync 2>/dev/null; then
        echo -e "${RED}Xray 解压失败${RESET}"
        rm -f "$TMP" /usr/local/bin/xray
        exit 1
    fi
elif command -v python3 >/dev/null 2>&1; then
    if ! python3 -c 'import zipfile,shutil,sys; z=zipfile.ZipFile(sys.argv[1]); s=z.open("xray"); d=open(sys.argv[2],"wb"); shutil.copyfileobj(s,d,65536); s.close(); d.close(); z.close()' "$TMP" /usr/local/bin/xray 2>/dev/null; then
        echo -e "${RED}Xray 解压失败${RESET}"
        rm -f "$TMP" /usr/local/bin/xray
        exit 1
    fi
elif command -v bsdtar >/dev/null 2>&1; then
    if ! bsdtar -xOf "$TMP" xray 2>/dev/null | dd of=/usr/local/bin/xray bs=1M conv=fdatasync 2>/dev/null; then
        echo -e "${RED}Xray 解压失败${RESET}"
        rm -f "$TMP" /usr/local/bin/xray
        exit 1
    fi
else
    echo -e "${RED}缺少解压工具 (unzip/python3/bsdtar)，无法解压 Xray${RESET}"
    rm -f "$TMP" /usr/local/bin/xray
    exit 1
fi

chmod +x /usr/local/bin/xray
rm -f "$TMP"

if [ ! -s /usr/local/bin/xray ] || ! xray version >/dev/null 2>&1; then
    echo -e "${RED}Xray 二进制损坏或为空${RESET}"
    rm -f /usr/local/bin/xray
    exit 1
fi

XRAY_VER=$(xray version | awk 'NR==1 {print $2}')
echo -e "  ${GREEN}✓ Xray ${XRAY_VER} 安装完成${RESET}"
}


#############################################
# 端口选择（避开 Linux 临时端口段 32768-60999）
#############################################

port_in_use(){
    # Alpine 可能没有 ss，退回 netstat；都没有就当作空闲（真被占用时服务起不来，Restart 会暴露）
    if command -v ss >/dev/null 2>&1; then
        ss -ltn 2>/dev/null | grep -q ":$1 "
    elif command -v netstat >/dev/null 2>&1; then
        netstat -ltn 2>/dev/null | grep -q ":$1 "
    else
        return 1
    fi
}

pick_port(){
    local port i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        port=$((10000 + RANDOM % 20000))
        if ! port_in_use "$port"; then
            echo "$port"
            return 0
        fi
    done
    # 10 次都撞上占用就随机交一个，概率极低
    echo $((10000 + RANDOM % 20000))
}


#############################################
# 生成 Xray 配置
#############################################

generate_xray_config(){
echo "[3/6] 配置并启动 Xray"

if [ -f "$BASE_DIR/info" ]; then
    source "$BASE_DIR/info"
    if [ -z "$UUID" ] || [ -z "$PORT" ] || [ -z "$WS_PATH" ]; then
        echo -e "${RED}错误: $BASE_DIR/info 配置文件损坏${RESET}"
        exit 1
    fi
    CFG_STATUS="复用已有配置"
else
    UUID=$(xray uuid)
    PORT=$(pick_port)
    WS_PATH=$(cat /proc/sys/kernel/random/uuid | cut -d "-" -f1)

    if [ -z "$WS_PATH" ]; then
        echo -e "${RED}错误: 生成 WS_PATH 失败${RESET}"
        exit 1
    fi

cat > "$BASE_DIR/info" <<EOF
UUID=$UUID
PORT=$PORT
WS_PATH=$WS_PATH
EOF

chmod 600 "$BASE_DIR/info"
CFG_STATUS="已生成新配置"
fi

cat > "$BASE_DIR/config.json" <<EOF
{
 "log":{
   "loglevel":"warning"
 },
 "inbounds":[
  {
   "listen":"127.0.0.1",
   "port":$PORT,
   "protocol":"vless",
   "settings":{
    "clients":[
     {
      "id":"$UUID"
     }
    ],
    "decryption":"none"
   },
   "streamSettings":{
    "network":"ws",
    "wsSettings":{
     "path":"/$WS_PATH"
    }
   }
  }
 ],
 "outbounds":[
  {
   "protocol":"freedom"
  }
 ]
}
EOF

chmod 600 "$BASE_DIR/config.json"

if ! xray run -test -config "$BASE_DIR/config.json" >/dev/null 2>&1; then
    echo -e "${RED}Xray 配置校验失败：${RESET}"
    xray run -test -config "$BASE_DIR/config.json" || true
    exit 1
fi

echo -e "  ${GREEN}✓ ${CFG_STATUS}${RESET} (端口 ${PORT} | 路径 /${WS_PATH})"
}


#############################################
# 创建 systemd 服务（加内存限制）
#############################################

create_service(){
if [ "$INIT" = "openrc" ]; then
    # supervise-daemon 提供进程守护（等价 systemd 的 Restart=always），需 OpenRC >= 0.42
cat >/etc/init.d/easynode-xray <<EOF
#!/sbin/openrc-run
name="easynode-xray"
description="EasyNode Xray Service"
supervisor="supervise-daemon"
command="/usr/local/bin/xray"
command_args="run -config /etc/easynode/config.json"
pidfile="/run/easynode-xray.pid"
depend() {
    need net
}
EOF
    chmod +x /etc/init.d/easynode-xray
    rc-update add easynode-xray default >/dev/null 2>&1
    rc-service easynode-xray restart >/dev/null 2>&1
else
    # systemd（Debian/Ubuntu）——总是重写，确保新版本内存限制等配置生效
cat >/etc/systemd/system/easynode-xray.service <<EOF
[Unit]
Description=EasyNode Xray Service
After=network.target

[Service]
Type=simple
WorkingDirectory=/etc/easynode
Environment=GOMEMLIMIT=${XRAY_GOMEMLIMIT:-256MiB}
ExecStart=/usr/local/bin/xray run -config /etc/easynode/config.json
Restart=always
RestartSec=5
MemoryHigh=${XRAY_MEM_HIGH:-256M}
MemoryMax=${XRAY_MEM_MAX:-384M}
TimeoutStartSec=30
# 内存卡死时进程可能长时间不响应 SIGTERM；不设此项时 systemd 会干等默认 90s，
# 表现为"部署卡在创建系统服务" / "卸载卡住不显示日志"。收敛到 15s 超时即 SIGKILL。
TimeoutStopSec=15
NoNewPrivileges=true
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable easynode-xray.service >/dev/null 2>&1
    systemctl restart easynode-xray.service
fi

echo -e "  ${GREEN}✓ easynode-xray 服务已启动${RESET}"
}


#############################################
# 安装 Cloudflare Tunnel
#############################################

install_cloudflared(){
echo "[4/6] 安装并启动 Cloudflare Tunnel"

if command -v cloudflared >/dev/null 2>&1; then
    chmod +x "$(command -v cloudflared)" 2>/dev/null || true
    if cloudflared --version >/dev/null 2>&1; then
        CF_VER=$(cloudflared --version 2>&1 | awk '{print $3}')
        echo -e "  ${GREEN}✓ cloudflared ${CF_VER} 已安装${RESET}"
        return
    fi
    echo -e "  ${YELLOW}⚠️ 残留 cloudflared 二进制损坏，重新安装...${RESET}"
    rm -f "$(command -v cloudflared)"
fi

case $ARCH_NAME in
amd64)
    URL="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64"
    ;;
arm64)
    URL="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-arm64"
    ;;
esac

echo "  下载 cloudflared..."
DID_HEAVY_IO=1
curl -fsSL --retry 5 --connect-timeout 15 "$URL" -o "/usr/local/bin/cloudflared"
chmod +x /usr/local/bin/cloudflared

if ! cloudflared --version >/dev/null 2>&1; then
    echo -e "${RED}cloudflared 二进制损坏（下载不完整或架构不对）${RESET}"
    rm -f /usr/local/bin/cloudflared
    exit 1
fi

CF_VER=$(cloudflared --version 2>&1 | awk '{print $3}')
echo -e "  ${GREEN}✓ cloudflared ${CF_VER} 安装完成${RESET}"
}


#############################################
# 创建 Cloudflare Tunnel 服务（加内存限制）
#############################################

create_cloudflared_service(){
source "$BASE_DIR/info"

if [ "$INIT" = "openrc" ]; then
    # supervise-daemon 守护进程（挂了自动拉起），output_log 供提取 tunnel 地址
    # （sh/supervise-daemon.sh 会把 output_log/error_log 转成 --stdout/--stderr），需 OpenRC >= 0.42
cat >/etc/init.d/easynode-cloudflared <<EOF
#!/sbin/openrc-run
name="easynode-cloudflared"
description="EasyNode Cloudflare Tunnel"
supervisor="supervise-daemon"
command="/usr/local/bin/cloudflared"
command_args="tunnel --url http://127.0.0.1:$PORT --no-autoupdate"
pidfile="/run/easynode-cloudflared.pid"
output_log="/var/log/easynode-cloudflared.log"
error_log="/var/log/easynode-cloudflared.log"
depend() {
    need net
}
EOF
    chmod +x /etc/init.d/easynode-cloudflared
    rc-update add easynode-cloudflared default >/dev/null 2>&1
    # 清空旧日志，避免 get_tunnel_domain 抓到上一次部署的旧隧道域名
    > /var/log/easynode-cloudflared.log 2>/dev/null || true
    rc-service easynode-cloudflared restart >/dev/null 2>&1
else
    # systemd（Debian/Ubuntu）——总是重写
    # HOME 指到独立目录 + ReadWritePaths：让 ProtectSystem=strict 可用（strict 会把 /root 挂只读）
    mkdir -p /var/lib/easynode-cloudflared
    chmod 700 /var/lib/easynode-cloudflared

cat >/etc/systemd/system/easynode-cloudflared.service <<EOF
[Unit]
Description=EasyNode Cloudflare Tunnel
After=network.target

[Service]
Type=simple
Environment=HOME=/var/lib/easynode-cloudflared
Environment=GOMEMLIMIT=${CF_GOMEMLIMIT:-96MiB}
ExecStart=/usr/local/bin/cloudflared tunnel --url http://127.0.0.1:$PORT --no-autoupdate
Restart=always
RestartSec=5
MemoryHigh=${CF_MEM_HIGH:-128M}
MemoryMax=${CF_MEM_MAX:-256M}
TimeoutStartSec=90
# 同 xray：避免内存受限时 stop/restart 干等 90s
TimeoutStopSec=15
NoNewPrivileges=true
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/var/lib/easynode-cloudflared

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable easynode-cloudflared.service >/dev/null 2>&1

    # 记录 restart 时间戳，供 get_tunnel_domain 只提取本次新隧道域名（避免抓到旧域名）
    CF_RESTART_AT=$(date +"%Y-%m-%d %H:%M:%S")
    systemctl restart easynode-cloudflared.service
fi
}


#############################################
# 获取 Tunnel 地址
#############################################

get_tunnel_domain(){
unset DOMAIN

for i in $(seq 1 30)
do
if [ "$INIT" = "openrc" ]; then
    DOMAIN=$(grep -oE "https://[-a-zA-Z0-9]+\.trycloudflare\.com" /var/log/easynode-cloudflared.log 2>/dev/null | tail -n1)
else
    DOMAIN=$(journalctl -u easynode-cloudflared --since "${CF_RESTART_AT:-5 minutes ago}" -n 200 --no-pager -l 2>/dev/null | grep -oE "https://[-a-zA-Z0-9]+\.trycloudflare\.com" | tail -n1)
fi

if [ -n "$DOMAIN" ]; then
    break
fi

sleep 1
done

if [ -z "$DOMAIN" ]; then
    echo -e "${RED}获取 Tunnel 地址失败${RESET}"
    exit 1
fi

DOMAIN=${DOMAIN#https://}
echo -e "  ${GREEN}✓ 隧道已就绪${RESET}: ${DOMAIN}"
}


#############################################
# 生成节点
#############################################

generate_node(){
source "$BASE_DIR/info"

NODE="vless://$UUID@$DOMAIN:443?encryption=none&security=tls&type=ws&host=$DOMAIN&path=%2F$WS_PATH#easynode"

echo "$NODE" > "$BASE_DIR/node.txt"
chmod 600 "$BASE_DIR/node.txt"

# 侧车元数据：当前域名 + 更新时间（watchdog 检测到域名变化时也会刷新）
printf 'domain=%s\nupdated=%s\n' "$DOMAIN" "$(date '+%Y-%m-%d %H:%M:%S')" > "$BASE_DIR/tunnel.meta"
chmod 600 "$BASE_DIR/tunnel.meta"

# 权威域名文件：健康守护/watchdog 优先从这里读域名，不依赖会被轮转的日志
umask 077
printf '%s\n' "$DOMAIN" > "$BASE_DIR/tunnel.domain"
chmod 600 "$BASE_DIR/tunnel.domain"
# 清掉上一条隧道遗留的 health.json，避免面板误报旧隧道失败
rm -f "$BASE_DIR/health.json"
}


#############################################
# 端到端校验：确认隧道真的能用，而不只是"服务在跑"
# 404 = 隧道通且 Xray 在应答（Xray 对非匹配路径的标准响应）
# 502 = cloudflared 正常但 Xray 未应答；530 = 隧道未注册/连接器掉线
#############################################

verify_tunnel(){
echo "[6/6] 端到端链路校验"

source "$BASE_DIR/info"
LOCAL_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$PORT/" 2>/dev/null || true)
VERIFY_OK=0
if [ "$LOCAL_CODE" != "404" ]; then
    echo -e "  ${YELLOW}! Xray 本地端口未应答${RESET}"
    return 0
fi

CODE=""
for i in 1 2 3 4 5 6 7 8; do
    CODE=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 4 "https://$DOMAIN/" 2>/dev/null || true)
    if [ "$CODE" = "404" ]; then
        VERIFY_OK=1
        break
    fi
    # 绕过本机 DNS 负缓存 / 新域名传播延迟，直连 CF 边缘节点校验端到端链路
    CODE=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 4 --resolve "$DOMAIN:443:104.16.132.229" "https://$DOMAIN/" 2>/dev/null || true)
    if [ "$CODE" = "404" ]; then
        VERIFY_OK=1
        break
    fi
    [ "$i" -lt 8 ] && sleep 2
done

if [ "$VERIFY_OK" -eq 1 ]; then
    umask 077
    cat > "$BASE_DIR/health.json.tmp" 2>/dev/null <<JSONEOF
{
  "checked": "$(date '+%Y-%m-%d %H:%M:%S%z')",
  "status": "ok",
  "domain": "$DOMAIN",
  "xray_local_ok": 1,
  "action": "install",
  "xray_restarts": 0,
  "cloudflared_restarts": 0,
  "xray_mem_peak": 0,
  "cloudflared_mem_peak": 0
}
JSONEOF
    mv -f "$BASE_DIR/health.json.tmp" "$BASE_DIR/health.json" 2>/dev/null || true
    echo -e "  ${GREEN}✓ 链路校验通过${RESET}"
else
    echo -e "  ${YELLOW}! 链路校验未通过（可能仍在建立中，可稍后在面板中检查）${RESET}"
fi
return 0
}


#############################################
# 安装域名守护（watchdog）
# Quick Tunnel 每次 cloudflared 重启/机器重启都会换域名，而 node.txt 只在部署时写一次，
# 结果是"服务看着都正常、节点其实已失效"。watchdog 定时检测域名变化并自动重写 node.txt。
#############################################

install_watchdog(){
echo "[5/6] 配置守护与自愈"

# 1. 守护脚本本体（每次部署都重写，幂等）
cat > /usr/local/bin/easynode-watchdog <<'WEOF'
#!/bin/bash
# EasyNode watchdog：检测 Quick Tunnel 域名变化并重写 node.txt
# 设计为完全静默：域名没变/未部署/信息不全时零输出零写盘

BASE_DIR="/etc/easynode"
NODE_FILE="$BASE_DIR/node.txt"
META_FILE="$BASE_DIR/tunnel.meta"
DOMAIN_FILE="$BASE_DIR/tunnel.domain"
CF_LOG="/var/log/easynode-cloudflared.log"

# 未部署或已卸载 → 静默退出
[ -f "$NODE_FILE" ] || exit 0

# OpenRC 日志轮转（放在域名提取之前）：超 5MB 截留尾部 256KB（systemd 走 journal，无此文件）。
# 域名行只在 cloudflared 启动时打一次，节点跑久了会落在被裁部分；把当前域名补回尾部，
# 保证 URL 已被裁掉时 watchdog 依然"看得见"当前域名，且超大日志总能被轮到
if [ -f "$CF_LOG" ]; then
    LOG_SIZE=$(wc -c < "$CF_LOG" 2>/dev/null || echo 0)
    if [ "$LOG_SIZE" -gt 5242880 ] 2>/dev/null; then
        tail -c 262144 "$CF_LOG" > "$CF_LOG.tmp" 2>/dev/null
        CUR_DOM=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$NODE_FILE" 2>/dev/null)
        [ -n "$CUR_DOM" ] && echo "https://$CUR_DOM" >> "$CF_LOG.tmp"
        cat "$CF_LOG.tmp" > "$CF_LOG" 2>/dev/null && rm -f "$CF_LOG.tmp"
    fi
fi

# 取当前域名：优先查最新日志（确保能感知 cloudflared 重启后的新域名），
# 仅当日志被轮转找不到域名时，才回退读持久化文件 tunnel.domain。
DOMAIN=""
if command -v journalctl >/dev/null 2>&1; then
    DOMAIN=$(journalctl -u easynode-cloudflared -n 500 --no-pager 2>/dev/null | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
fi
if [ -z "$DOMAIN" ] && [ -f "$CF_LOG" ]; then
    DOMAIN=$(grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' "$CF_LOG" 2>/dev/null | tail -n1 || true)
fi
if [ -z "$DOMAIN" ]; then
    DOMAIN=$(cat "$DOMAIN_FILE" 2>/dev/null || true)
fi
[ -n "$DOMAIN" ] || exit 0
DOMAIN=${DOMAIN#https://}
# 补写域名文件（幂等）
umask 077
printf '%s\n' "$DOMAIN" > "$DOMAIN_FILE.tmp" 2>/dev/null && mv -f "$DOMAIN_FILE.tmp" "$DOMAIN_FILE" 2>/dev/null || true
chmod 600 "$DOMAIN_FILE" 2>/dev/null || true

# 域名没变 → 静默退出
OLD_DOMAIN=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$NODE_FILE" 2>/dev/null)
[ "$OLD_DOMAIN" = "$DOMAIN" ] && exit 0

# 域名变了 → 复用原有 UUID/WS_PATH 重拼节点链接（端口/UUID/路径都不变，只有域名会变）
[ -f "$BASE_DIR/info" ] || exit 0
. "$BASE_DIR/info"
if [ -z "${UUID:-}" ] || [ -z "${WS_PATH:-}" ]; then
    exit 0
fi

NODE="vless://$UUID@$DOMAIN:443?encryption=none&security=tls&type=ws&host=$DOMAIN&path=%2F$WS_PATH#easynode"

# 原子替换（tmp + mv），umask 077 保证新文件仍是 600
umask 077
printf '%s\n' "$NODE" > "$NODE_FILE.tmp" 2>/dev/null && mv -f "$NODE_FILE.tmp" "$NODE_FILE" || exit 0
printf 'domain=%s\nupdated=%s\n' "$DOMAIN" "$(date '+%Y-%m-%d %H:%M:%S')" > "$META_FILE.tmp" 2>/dev/null && mv -f "$META_FILE.tmp" "$META_FILE"
[ -x /usr/local/bin/easynode-opt-node ] && /usr/local/bin/easynode-opt-node >/dev/null 2>&1 || true

exit 0
WEOF
chmod 700 /usr/local/bin/easynode-watchdog

# 2. 定时执行
if [ "$INIT" = "openrc" ]; then
    # 不依赖 crond：实测部分精简 Alpine 没有 crond 的 init 脚本（/etc/init.d/crond 缺失），
    # rc-update 静默失败后 watchdog 永远不会被执行。改用 supervise-daemon 守护一个
    # 常驻循环（与其余服务同一守护风格），每 3 分钟跑一次 watchdog
    # 顺带清理早期版本用 crond 调度时写入的 crontab 行
    sed -i '/easynode-watchdog/d' /etc/crontabs/root 2>/dev/null || true

cat > /usr/local/bin/easynode-watchdog-loop <<'LEOF'
#!/bin/sh
# EasyNode watchdog 常驻循环：每 3 分钟检测一次隧道域名
while true; do
    /usr/local/bin/easynode-watchdog >/dev/null 2>&1 || true
    sleep 180
done
LEOF
    chmod 700 /usr/local/bin/easynode-watchdog-loop

cat >/etc/init.d/easynode-watchdog <<'EOF'
#!/sbin/openrc-run
name="easynode-watchdog"
description="EasyNode Watchdog (tunnel domain sync)"
supervisor="supervise-daemon"
command="/usr/local/bin/easynode-watchdog-loop"
pidfile="/run/easynode-watchdog.pid"
EOF
    # 缺了这行 rc-service 会 Permission denied、rc-update 注册不进 runlevel
    # （与 xray/cloudflared 两个 init 脚本保持一致）
    chmod +x /etc/init.d/easynode-watchdog

    if rc-update add easynode-watchdog default >/dev/null 2>&1 && rc-service easynode-watchdog restart >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 域名守护 (watchdog): OpenRC 每 3 分钟${RESET}"
    else
        echo -e "  ${YELLOW}⚠️ watchdog 服务启动失败${RESET}"
    fi
else
cat >/etc/systemd/system/easynode-watchdog.service <<'EOF'
[Unit]
Description=EasyNode Watchdog (tunnel domain sync)
After=easynode-cloudflared.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/easynode-watchdog
EOF

cat >/etc/systemd/system/easynode-watchdog.timer <<'EOF'
[Unit]
Description=Run EasyNode Watchdog periodically

[Timer]
OnBootSec=2min
OnUnitActiveSec=3min
Unit=easynode-watchdog.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    if systemctl enable --now easynode-watchdog.timer >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 域名守护 (watchdog): timer 每 3 分钟${RESET}"
    else
        echo -e "  ${YELLOW}⚠️ watchdog timer 启用失败${RESET}"
    fi
fi
}


#############################################
# 安装健康守护（end-to-end 自愈）
#
# 与 watchdog 的分工：
#   watchdog        —— 只管"隧道域名变了要同步 node.txt"，不看节点死活
#   health（本项）  —— 只管"节点到底还能不能用"，看死活并自动恢复
#
# 为什么必须有它：systemd 的 Restart=always 只能发现"进程退出"。但线上更多见的是
# 进程活着却不可用（内存被 MemoryHigh 卡死、隧道 connector 掉线但进程没退），
# 此时 systemctl status 一片正常，节点却已经死了，没有任何机制会去救。
#
# 判定标准（HTTP 404 = xray 对不匹配路径的标准应答）：
#   本地 127.0.0.1:$PORT  → 404 才算 xray 活
#   隧道 https://域名/    → 404 才算端到端通（502 = xray 没应答；530 = 隧道掉线）
#
# 只恢复不重建：UUID / PORT / WS_PATH 永远从 info 复用，绝不重新生成。
#############################################

install_health_guard(){
cat > /usr/local/bin/easynode-health <<'HEOF'
#!/bin/bash
# EasyNode 健康守护：检测"服务在跑但节点不可用"并自动恢复。
# 只做恢复，不重建：UUID/PORT/WS_PATH 永不改动。
# 退出码 0 = 健康或已自愈；1 = 仍异常。
BASE=/etc/easynode
NODE_FILE=$BASE/node.txt
INFO=$BASE/info
STATUS=$BASE/health.json
DOMAIN_FILE=$BASE/tunnel.domain
[ -f "$NODE_FILE" ] || exit 0          # 未部署 → 静默退出
[ -f "$INFO" ] || exit 0

log(){ echo "easynode-health: $*"; }
if command -v systemctl >/dev/null 2>&1; then
    H_INIT="systemd"
elif command -v rc-service >/dev/null 2>&1; then
    H_INIT="openrc"
else
    H_INIT="none"
fi

restart_unit(){
    if [ "$H_INIT" = "systemd" ]; then
        systemctl restart "$1" >/dev/null 2>&1 || true
    elif [ "$H_INIT" = "openrc" ]; then
        rc-service "$1" restart >/dev/null 2>&1 || true
    fi
}

write_status(){
    # $1=ok/fail  $2=domain  $3=xray_ok  $4=action
    local st="$1" dom="${2:-}" xo="${3:-0}" act="${4:-none}"
    local xr_rst=0 cf_rst=0 xr_mem=0 cf_mem=0
    if [ "$H_INIT" = "systemd" ]; then
        xr_rst=$(systemctl show easynode-xray -p NRestarts --value 2>/dev/null || echo 0)
        cf_rst=$(systemctl show easynode-cloudflared -p NRestarts --value 2>/dev/null || echo 0)
        xr_mem=$(cat /sys/fs/cgroup/system.slice/easynode-xray.service/memory.peak 2>/dev/null || echo 0)
        cf_mem=$(cat /sys/fs/cgroup/system.slice/easynode-cloudflared.service/memory.peak 2>/dev/null || echo 0)
    fi
    umask 077
    # 注意：分隔符不能叫 EOF —— 本段整体处在外层 <<'HEOF' 里，
    # 内层若用 EOF 会让 bash 提前结束外层 heredoc，整个脚本语法崩掉。
    cat > "$STATUS.tmp" 2>/dev/null <<JSONEOF
{
  "checked": "$(date '+%Y-%m-%d %H:%M:%S%z')",
  "status": "$st",
  "domain": "$dom",
  "xray_local_ok": $xo,
  "action": "$act",
  "xray_restarts": ${xr_rst:-0},
  "cloudflared_restarts": ${cf_rst:-0},
  "xray_mem_peak": ${xr_mem:-0},
  "cloudflared_mem_peak": ${cf_mem:-0}
}
JSONEOF
    mv -f "$STATUS.tmp" "$STATUS" 2>/dev/null || true
}

. "$INFO"
PORT=${PORT:-0}
WS_PATH=${WS_PATH:-}
[ "$PORT" != 0 ] || exit 0

ACTION="none"

# ---- 1. xray：本地回环端口必须有人应答 ----
xray_ok=0
for i in 1 2 3; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$PORT/" 2>/dev/null || true)
    [ "$code" = "404" ] && { xray_ok=1; break; }
    sleep 1
done
if [ "$xray_ok" != 1 ]; then
    log "xray 未应答（code=${code:-无}），重启 easynode-xray"
    restart_unit easynode-xray
    ACTION="restart-xray"
    sleep 6
    for i in 1 2 3; do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$PORT/" 2>/dev/null || true)
        [ "$code" = "404" ] && { xray_ok=1; break; }
        sleep 2
    done
    [ "$xray_ok" = 1 ] && log "xray 已恢复" || log "xray 重启后仍未应答"
fi

# ---- 2. 取当前隧道域名：优先查最新日志，日志轮转找不到时才回退持久化文件 ----
get_dom_from_log(){
    local since="${1:-}" d=""
    if [ "$H_INIT" = "systemd" ] && command -v journalctl >/dev/null 2>&1; then
        if [ -n "$since" ]; then
            d=$(journalctl -u easynode-cloudflared --since "$since" -n 200 --no-pager 2>/dev/null \
                | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
        else
            d=$(journalctl -u easynode-cloudflared -n 500 --no-pager 2>/dev/null \
                | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
        fi
    fi
    if [ -z "$d" ] && [ -f /var/log/easynode-cloudflared.log ]; then
        d=$(grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' /var/log/easynode-cloudflared.log 2>/dev/null | tail -n1 || true)
    fi
    echo "${d#https://}"
}

get_dom(){
    local d=""
    d=$(get_dom_from_log)
    if [ -z "$d" ]; then
        d=$(cat "$DOMAIN_FILE" 2>/dev/null || true)
    fi
    echo "${d#https://}"
}

# 探测隧道是否端到端可用（HTTP 404 = 通）
probe_dom(){
    local d="$1" c=""
    [ -n "$d" ] || return 1
    for i in 1 2 3; do
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://$d/" 2>/dev/null || true)
        [ "$c" = "404" ] && return 0
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$d:443:104.16.132.229" "https://$d/" 2>/dev/null || true)
        [ "$c" = "404" ] && return 0
        sleep 3
    done
    return 1
}

DOM=$(get_dom)

# ---- 3. cloudflared：隧道必须端到端可达 ----
# 注意：拿不到域名 ≠ 隧道坏了。只有"探测确实失败"或"连候选域名都没有"才重启。
if [ -n "$DOM" ] && probe_dom "$DOM"; then
    umask 077
    printf '%s\n' "$DOM" > "$DOMAIN_FILE.tmp" 2>/dev/null && mv -f "$DOMAIN_FILE.tmp" "$DOMAIN_FILE" 2>/dev/null || true
    chmod 600 "$DOMAIN_FILE" 2>/dev/null || true
else
    OLD_DEAD_DOM="$DOM"
    if [ -n "$DOM" ]; then
        log "隧道不可用（https://$DOM/ 探测失败），重启 easynode-cloudflared"
    else
        log "无法确认隧道域名（日志可能已轮转、域名文件缺失），重启 easynode-cloudflared 以取得域名"
    fi
    RESTART_AT=$(date +"%Y-%m-%d %H:%M:%S")
    # OpenRC 重启前清空旧日志，避免轮询时误抓到重启前的旧域名
    [ "$H_INIT" = "openrc" ] && [ -f /var/log/easynode-cloudflared.log ] && : > /var/log/easynode-cloudflared.log 2>/dev/null || true
    restart_unit easynode-cloudflared
    ACTION="restart-cloudflared"
    DOM=""
    for i in 1 2 3 4 5 6; do
        sleep 5
        CAND=$(get_dom_from_log "$RESTART_AT")
        if [ -n "$CAND" ] && [ "$CAND" != "$OLD_DEAD_DOM" ]; then
            DOM="$CAND"
            break
        fi
    done
    # 极端情况下兜底再取一次日志最新值
    [ -n "$DOM" ] || DOM=$(get_dom_from_log "$RESTART_AT")
fi

[ -n "$DOM" ] || { log "仍无法取得隧道域名"; write_status fail "" "$xray_ok" "$ACTION"; exit 1; }

# 记录权威域名
umask 077
printf '%s\n' "$DOM" > "$DOMAIN_FILE.tmp" 2>/dev/null && mv -f "$DOMAIN_FILE.tmp" "$DOMAIN_FILE" 2>/dev/null || true
chmod 600 "$DOMAIN_FILE" 2>/dev/null || true

# ---- 4. 同步 node.txt（只换域名，UUID/PORT/WS_PATH 复用）----
OLD=""
[ -f "$NODE_FILE" ] && OLD=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$NODE_FILE" 2>/dev/null)
if [ "$OLD" != "$DOM" ]; then
    NODE="vless://$UUID@$DOM:443?encryption=none&security=tls&type=ws&host=$DOM&path=%2F$WS_PATH#easynode"
    umask 077
    printf '%s\n' "$NODE" > "$NODE_FILE.tmp" 2>/dev/null && mv -f "$NODE_FILE.tmp" "$NODE_FILE"
    printf 'domain=%s\nupdated=%s\n' "$DOM" "$(date '+%Y-%m-%d %H:%M:%S')" > "$BASE/tunnel.meta.tmp" 2>/dev/null && mv -f "$BASE/tunnel.meta.tmp" "$BASE/tunnel.meta"
    [ -x /usr/local/bin/easynode-opt-node ] && /usr/local/bin/easynode-opt-node >/dev/null 2>&1 || true
    log "隧道域名变化: $OLD -> $DOM，已更新 node.txt（客户端重新导入一次即可）"
    [ "$ACTION" = "none" ] && ACTION="sync-domain"
fi

# ---- 5. 复检 ----
sleep 2
FINAL=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://$DOM/" 2>/dev/null || true)
if [ "$FINAL" = "404" ]; then
    log "复检通过：https://$DOM/ -> 404"
    write_status ok "$DOM" "$xray_ok" "$ACTION"
    exit 0
fi
log "复检未通过：https://$DOM/ -> code=${FINAL:-无}"
write_status fail "$DOM" "$xray_ok" "$ACTION"
exit 1
HEOF
chmod 700 /usr/local/bin/easynode-health

if [ "$INIT" = "openrc" ]; then
    # OpenRC：复用 watchdog 那套常驻循环的做法（部分精简 Alpine 没有 crond init 脚本）
    sed -i '/easynode-health/d' /etc/crontabs/root 2>/dev/null || true
cat > /usr/local/bin/easynode-health-loop <<'LEOF'
#!/bin/sh
# EasyNode 健康守护常驻循环：启动先等 60 秒避开刚部署/重启预热期，再每 60 秒端到端自检
sleep 60
while true; do
    /usr/local/bin/easynode-health >/dev/null 2>&1 || true
    sleep 60
done
LEOF
    chmod 700 /usr/local/bin/easynode-health-loop

cat >/etc/init.d/easynode-health <<'EOF'
#!/sbin/openrc-run
name="easynode-health"
description="EasyNode Health Guard (end-to-end self-healing)"
supervisor="supervise-daemon"
command="/usr/local/bin/easynode-health-loop"
pidfile="/run/easynode-health.pid"
EOF
    chmod +x /etc/init.d/easynode-health

    if rc-update add easynode-health default >/dev/null 2>&1 && rc-service easynode-health restart >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 健康守护 (health): OpenRC 每 60 秒${RESET}"
    else
        echo -e "  ${YELLOW}⚠️ 健康守护启动失败${RESET}"
    fi
else
cat >/etc/systemd/system/easynode-health.service <<'EOF'
[Unit]
Description=EasyNode Health Guard (end-to-end self-healing)
After=easynode-xray.service easynode-cloudflared.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/easynode-health
EOF

cat >/etc/systemd/system/easynode-health.timer <<'EOF'
[Unit]
Description=Run EasyNode Health Guard every minute

[Timer]
OnBootSec=90s
OnUnitActiveSec=1min
AccuracySec=5s
Unit=easynode-health.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    if systemctl enable --now easynode-health.timer >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 健康守护 (health): timer 每 1 分钟${RESET}"
    else
        echo -e "  ${YELLOW}⚠️ 健康守护 timer 启用失败${RESET}"
    fi
fi
}


#############################################
# 安装优选域名节点生成器（easynode-opt-node）
#############################################

install_opt_node(){
cat > /usr/local/bin/easynode-opt-node <<'OEOF'
#!/bin/bash
set -u
BASE=/etc/easynode
INFO=$BASE/info
NODE=$BASE/node.txt
DOMAIN_FILE=$BASE/tunnel.domain
OUT=$BASE/node-opt.txt

DEF_OPT="cf.090227.xyz"
[ -f "$BASE/opt-domain" ] && DEF_OPT=$(tr -d ' \t\r\n' < "$BASE/opt-domain" 2>/dev/null || echo "$DEF_OPT")
[ -n "$DEF_OPT" ] || DEF_OPT="cf.090227.xyz"
OPT="${1:-${OPT_DOMAIN:-$DEF_OPT}}"
OPT=$(printf '%s' "$OPT" | tr -d ' \t\r\n')
[ -n "$OPT" ] || { echo "需要指定优选域名" >&2; exit 1; }

[ -f "$INFO" ] || { echo "未部署（缺 $INFO）" >&2; exit 1; }
. "$INFO"
[ -n "${UUID:-}" ] && [ -n "${WS_PATH:-}" ] || { echo "info 配置不完整" >&2; exit 1; }

TUNNEL=""
if [ -f "$DOMAIN_FILE" ]; then
    TUNNEL=$(tr -d ' \t\r\n' < "$DOMAIN_FILE" 2>/dev/null || true)
    TUNNEL=${TUNNEL#https://}
fi
if [ -z "$TUNNEL" ] && [ -f "$NODE" ]; then
    TUNNEL=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$NODE" 2>/dev/null | tr -d ' \t\r\n')
fi
[ -n "$TUNNEL" ] || { echo "无法获取隧道域名（缺 tunnel.domain / node.txt）" >&2; exit 1; }

OPT_HOST="$OPT"
case "$OPT_HOST" in
    \[*\]) ;;
    *:*)   OPT_HOST="[$OPT_HOST]" ;;
esac

umask 077
if [ -n "${1:-}" ] || [ -n "${OPT_DOMAIN:-}" ] || [ ! -f "$BASE/opt-domain" ]; then
    printf '%s\n' "$OPT" > "$BASE/opt-domain.tmp" && mv -f "$BASE/opt-domain.tmp" "$BASE/opt-domain"
fi

LINE="vless://${UUID}@${OPT_HOST}:443?encryption=none&security=tls&sni=${TUNNEL}&type=ws&host=${TUNNEL}&path=%2F${WS_PATH}#EasyNode-CF"

printf '%s\n' "$LINE" > "$OUT.tmp" && mv -f "$OUT.tmp" "$OUT"
chmod 600 "$OUT"

printf 'tunnel=%s\nopt=%s\nupdated=%s\n' "$TUNNEL" "$OPT" "$(date '+%Y-%m-%d %H:%M:%S')" > "$BASE/opt-meta.tmp" && mv -f "$BASE/opt-meta.tmp" "$BASE/opt-meta"

echo "$LINE"
OEOF
chmod 700 /usr/local/bin/easynode-opt-node

/usr/local/bin/easynode-opt-node >/dev/null 2>&1 || true

if [ "$INIT" = "openrc" ]; then
cat > /usr/local/bin/easynode-opt-node-loop <<'LEOF'
#!/bin/sh
while true; do
    /usr/local/bin/easynode-opt-node >/dev/null 2>&1 || true
    sleep 300
done
LEOF
    chmod 700 /usr/local/bin/easynode-opt-node-loop

cat >/etc/init.d/easynode-opt-node <<'EOF'
#!/sbin/openrc-run
name="easynode-opt-node"
description="EasyNode Optimized Node Sync"
supervisor="supervise-daemon"
command="/usr/local/bin/easynode-opt-node-loop"
pidfile="/run/easynode-opt-node.pid"
EOF
    chmod +x /etc/init.d/easynode-opt-node

    if rc-update add easynode-opt-node default >/dev/null 2>&1 && rc-service easynode-opt-node restart >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 优选同步 (opt-node): OpenRC 每 5 分钟${RESET}"
    else
        echo -e "  ${YELLOW}⚠️ 优选节点同步服务启动失败${RESET}"
    fi
else
cat >/etc/systemd/system/easynode-opt-node.service <<'EOF'
[Unit]
Description=EasyNode Optimized Node Sync
After=easynode-cloudflared.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/easynode-opt-node
EOF

cat >/etc/systemd/system/easynode-opt-node.timer <<'EOF'
[Unit]
Description=Refresh EasyNode Optimized Node every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Unit=easynode-opt-node.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    if systemctl enable --now easynode-opt-node.timer >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 优选同步 (opt-node): timer 每 5 分钟${RESET}"
    else
        echo -e "  ${YELLOW}⚠️ 优选节点 timer 启用失败${RESET}"
    fi
fi
}


#############################################
# 安装终端控制面板（easynode 命令）
#############################################

install_panel(){
cat > /usr/local/bin/ea <<'PEOF'
#!/bin/bash
# EasyNode 终端管理面板（纯 bash，只读现有文件与服务状态，用完即退出）

set -u

BASE_DIR="/etc/easynode"
VERSION="1.3.3"
BOX_W=62

# 颜色：仅绿/黄/红；非终端或 NO_COLOR 时关闭
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    GREEN=$'\033[32m'
    YELLOW=$'\033[33m'
    RED=$'\033[31m'
    RESET=$'\033[0m'
    HL_DIRECT='\033[1;32m'
    HL_OPT='\033[1;36m'
    HL_RESET='\033[0m'
else
    GREEN=""
    YELLOW=""
    RED=""
    RESET=""
    HL_DIRECT=""
    HL_OPT=""
    HL_RESET=""
fi

# 基于 POSIX od 的原始字节解码：兼容 glibc (Debian) 与 musl (Alpine)，零子进程开销
_CW=1
char_width(){
    local cp="$1"
    _CW=1
    if [ "$cp" -ge 4352 ] && [ "$cp" -le 4447 ]; then _CW=2; return; fi
    if [ "$cp" -ge 11904 ] && [ "$cp" -le 42191 ]; then _CW=2; return; fi
    if [ "$cp" -ge 44032 ] && [ "$cp" -le 55215 ]; then _CW=2; return; fi
    if [ "$cp" -ge 63744 ] && [ "$cp" -le 64255 ]; then _CW=2; return; fi
    if [ "$cp" -ge 65040 ] && [ "$cp" -le 65135 ]; then _CW=2; return; fi
    if [ "$cp" -ge 65280 ] && [ "$cp" -le 65376 ]; then _CW=2; return; fi
    if [ "$cp" -ge 65504 ] && [ "$cp" -le 65510 ]; then _CW=2; return; fi
    if [ "$cp" -ge 131072 ] && [ "$cp" -le 262143 ]; then _CW=2; return; fi
}

# 将字符串（可含 ANSI 颜色）按目标显示宽度截断并右侧补空格
pad(){
    local s="$1" target="$2"
    local -a bytes
    local out="" w=0 i=0 n b1 b2 b3 b4 cp clen=1 has_ansi=0
    bytes=($(printf '%s' "$s" | od -A n -t u1))
    n=${#bytes[@]}
    while [ "$i" -lt "$n" ]; do
        b1=${bytes[$i]}
        if [ "$b1" -eq 27 ] && [ $((i + 1)) -lt "$n" ] && [ "${bytes[$((i+1))]}" -eq 91 ]; then
            local seq="\x1b["
            i=$((i + 2))
            while [ "$i" -lt "$n" ]; do
                local cb=${bytes[$i]}
                seq+=$(printf '\\x%02x' "$cb")
                i=$((i + 1))
                if { [ "$cb" -ge 65 ] && [ "$cb" -le 90 ]; } || { [ "$cb" -ge 97 ] && [ "$cb" -le 122 ]; }; then
                    break
                fi
            done
            out+="$seq"
            has_ansi=1
            continue
        fi
        if [ "$b1" -lt 128 ]; then
            clen=1; _CW=1
        elif [ "$b1" -lt 224 ] && [ $((i + 1)) -lt "$n" ]; then
            clen=2; _CW=1
        elif [ "$b1" -lt 240 ] && [ $((i + 2)) -lt "$n" ]; then
            clen=3
            b2=${bytes[$((i+1))]}; b3=${bytes[$((i+2))]}
            cp=$(( ((b1 & 15) << 12) | ((b2 & 63) << 6) | (b3 & 63) ))
            char_width "$cp"
        elif [ $((i + 3)) -lt "$n" ]; then
            clen=4
            b2=${bytes[$((i+1))]}; b3=${bytes[$((i+2))]}; b4=${bytes[$((i+3))]}
            cp=$(( ((b1 & 7) << 18) | ((b2 & 63) << 12) | ((b3 & 63) << 6) | (b4 & 63) ))
            char_width "$cp"
        else
            clen=1; _CW=1
        fi
        if [ $((w + _CW)) -gt "$target" ]; then
            break
        fi
        local j=0
        while [ "$j" -lt "$clen" ]; do
            out+=$(printf '\\x%02x' "${bytes[$((i + j))]}")
            j=$((j + 1))
        done
        w=$((w + _CW))
        i=$((i + clen))
    done
    printf '%b' "$out"
    [ "$has_ansi" -eq 1 ] && printf '%s' "$RESET"
    local pad_n=$((target - w))
    [ "$pad_n" -gt 0 ] && printf '%*s' "$pad_n" ""
}

box_top(){    printf '╭──────────────────────────────────────────────────────────────╮\n'; }
box_sep(){    printf '├──────────────────────────────────────────────────────────────┤\n'; }
box_bottom(){ printf '╰──────────────────────────────────────────────────────────────╯\n'; }
box_line(){   printf '│%s│\n' "$(pad "$1" "$BOX_W")"; }

detect_init_mode(){
    if command -v systemctl >/dev/null 2>&1; then
        echo "systemd"
    elif command -v rc-service >/dev/null 2>&1; then
        echo "openrc"
    else
        echo "none"
    fi
}

is_unit_active(){
    local unit="$1" mode="$2"
    if [ "$mode" = "systemd" ]; then
        systemctl is-active --quiet "$unit" 2>/dev/null
    elif [ "$mode" = "openrc" ]; then
        rc-service "$unit" status >/dev/null 2>&1
    else
        return 1
    fi
}

rel_time(){
    local ts_str="$1" ts_clean ts now diff
    [ -n "$ts_str" ] || { echo "未知"; return; }
    ts_clean=$(printf '%s' "$ts_str" | sed 's/[+-][0-9]\{4\}$//')
    ts=$(date -d "$ts_clean" +%s 2>/dev/null || true)
    [ -n "$ts" ] || { echo "未知"; return; }
    now=$(date +%s)
    diff=$((now - ts))
    [ "$diff" -lt 0 ] && diff=0
    if [ "$diff" -lt 60 ]; then
        echo "${diff} 秒前"
    elif [ "$diff" -lt 3600 ]; then
        echo "$((diff / 60)) 分钟前"
    elif [ "$diff" -lt 86400 ]; then
        echo "$((diff / 3600)) 小时前"
    else
        echo "$((diff / 86400)) 天前"
    fi
}

json_val(){
    local file="$1" key="$2"
    [ -f "$file" ] || return 0
    awk -F'"' -v k="$key" '$2 == k {
        if ($4 != "") { print $4; exit }
        s = $3; gsub(/[^0-9A-Za-z._-]/, "", s); print s; exit
    }' "$file" 2>/dev/null
}

render_main_panel(){
    local init_mode xray_ok=0 cf_ok=0
    init_mode=$(detect_init_mode)

    is_unit_active "easynode-xray" "$init_mode" && xray_ok=1
    is_unit_active "easynode-cloudflared" "$init_mode" && cf_ok=1

    # 读取健康状态（若 health.json 记录的是旧域名，视为待校验）
    local h_status h_checked h_cf_rst h_rel h_dom cur_dom
    h_status=$(json_val "$BASE_DIR/health.json" "status")
    h_checked=$(json_val "$BASE_DIR/health.json" "checked")
    h_dom=$(json_val "$BASE_DIR/health.json" "domain")
    h_cf_rst=$(json_val "$BASE_DIR/health.json" "cloudflared_restarts")
    [ -n "$h_cf_rst" ] || h_cf_rst=0
    cur_dom=$(tr -d ' \t\r\n' < "$BASE_DIR/tunnel.domain" 2>/dev/null || true)
    if [ -n "$cur_dom" ] && [ -n "$h_dom" ] && [ "$h_dom" != "$cur_dom" ]; then
        h_status=""
    fi
    h_rel=$(rel_time "$h_checked")

    # 内存占用（MB）
    local mem_total=0 mem_avail=0 mem_used=0 mem_pct=0 mem_color="$GREEN" mem_str="未知"
    if [ -r /proc/meminfo ]; then
        mem_total=$(awk '/^MemTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
        mem_avail=$(awk '/^MemAvailable:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
        if [ "$mem_avail" -eq 0 ]; then
            mem_avail=$(awk '/^MemFree:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
        fi
        if [ "$mem_total" -gt 0 ]; then
            mem_used=$((mem_total - mem_avail))
            [ "$mem_used" -lt 0 ] && mem_used=0
            mem_pct=$((mem_used * 100 / mem_total))
            if [ "$mem_pct" -gt 90 ]; then
                mem_color="$RED"
            elif [ "$mem_pct" -gt 70 ]; then
                mem_color="$YELLOW"
            fi
            mem_str="${mem_color}${mem_used} / ${mem_total} MB${RESET}"
        fi
    fi

    # 优选地址
    local opt_dom="cf.090227.xyz"
    if [ -f "$BASE_DIR/opt-domain" ]; then
        opt_dom=$(tr -d ' \t\r\n' < "$BASE_DIR/opt-domain" 2>/dev/null || echo "cf.090227.xyz")
        [ -n "$opt_dom" ] || opt_dom="cf.090227.xyz"
    fi

    # 自愈守护定时器数量
    local timer_ok=0 guard_str
    if [ "$init_mode" = "systemd" ]; then
        is_unit_active "easynode-watchdog.timer" "systemd" && timer_ok=$((timer_ok + 1))
        is_unit_active "easynode-health.timer" "systemd" && timer_ok=$((timer_ok + 1))
        is_unit_active "easynode-opt-node.timer" "systemd" && timer_ok=$((timer_ok + 1))
    elif [ "$init_mode" = "openrc" ]; then
        is_unit_active "easynode-watchdog" "openrc" && timer_ok=$((timer_ok + 1))
        is_unit_active "easynode-health" "openrc" && timer_ok=$((timer_ok + 1))
        is_unit_active "easynode-opt-node" "openrc" && timer_ok=$((timer_ok + 1))
    fi
    if [ "$timer_ok" -eq 3 ]; then
        guard_str="${GREEN}3 个定时器正常${RESET}"
    elif [ "$timer_ok" -gt 0 ]; then
        guard_str="${YELLOW}${timer_ok}/3 个定时器正常${RESET}"
    else
        guard_str="${RED}守护未运行${RESET}"
    fi

    # 域名变更时间
    local dom_updated="" dom_rel="未知"
    if [ -f "$BASE_DIR/tunnel.meta" ]; then
        dom_updated=$(sed -n 's/^updated=//p' "$BASE_DIR/tunnel.meta" 2>/dev/null | head -n1)
        dom_rel=$(rel_time "$dom_updated")
    fi

    # 顶部状态行（未部署 / 正常 / 等待 / 异常）
    local status_line="" is_error=0 deployed=1
    local xray_str cf_str

    if [ ! -f "$BASE_DIR/info" ]; then
        deployed=0
        xray_str="${YELLOW}未安装${RESET}"
        cf_str="${YELLOW}未安装${RESET}"
        guard_str="${YELLOW}未启用${RESET}"
        status_line="  ${YELLOW}! 未部署${RESET}     尚未安装节点服务，请选 1 一键部署"
    else
        [ "$xray_ok" -eq 1 ] && xray_str="${GREEN}运行中${RESET}" || xray_str="${RED}已停止${RESET}"

        if [ "$xray_ok" -eq 1 ] && [ "$cf_ok" -eq 1 ] && [ "$h_status" = "ok" ]; then
            cf_str="${GREEN}在线${RESET}"
            status_line="  ${GREEN}✓ 运行正常${RESET}   隧道在线 · 链路校验通过 · ${h_rel}"
        elif [ "$xray_ok" -eq 1 ] && [ "$cf_ok" -eq 1 ] && [ -z "$h_status" ]; then
            cf_str="${YELLOW}校验中${RESET}"
            status_line="  ${YELLOW}! 链路校验中${RESET}   隧道刚创建，等待首次体检"
        else
            is_error=1
            [ "$cf_ok" -eq 1 ] && cf_str="${RED}无响应${RESET}" || cf_str="${RED}已停止${RESET}"
            if [ "$h_cf_rst" -gt 0 ]; then
                status_line="  ${RED}✗ 隧道无响应${RESET}   已自动恢复 ${h_cf_rst} 次仍失败"
            else
                status_line="  ${RED}✗ 隧道无响应${RESET}   服务或链路异常，请排查"
            fi
        fi
    fi

    [ -t 1 ] && clear 2>/dev/null || true
    box_top
    box_line "    EasyNode v${VERSION} :: NAT VPS 一键节点面板"
    box_sep
    box_line "$status_line"
    box_sep
    box_line "$(pad "  Xray      : ${xray_str}" 30)隧道      : ${cf_str}"
    box_line "$(pad "  内存      : ${mem_str}" 30)优选地址  : ${opt_dom}"
    box_line "$(pad "  自愈守护  : ${guard_str}" 30)域名变更  : ${dom_rel}"
    box_bottom
    printf '%s%s\n' "$(pad '  1. 部署 / 更新节点' 31)" "4. 重启 Xray / 隧道"
    printf '%s%s\n' "$(pad '  2. 查看 / 复制链接' 31)" "5. 自愈记录与日志"
    printf '%s%s\n' "$(pad '  3. 切换优选地址' 31)" "6. 卸载清理"
    echo "  0. 退出"
    if [ "$is_error" -eq 1 ]; then
        echo
        echo -e "  ${RED}建议：选 4 重启隧道；仍失败请选 5 查看日志${RESET}"
    fi
    echo
    DEF_CHOICE=2
    [ "$deployed" -eq 0 ] && DEF_CHOICE=1
}

pause_back(){
    echo
    printf '  按回车返回...'
    read -r _ || exit 0
}

copy_osc52(){
    local text="$1" label="$2" b64=""
    if [ -t 1 ] && [ "${TERM:-}" != "dumb" ] && command -v base64 >/dev/null 2>&1; then
        b64=$(printf '%s' "$text" | base64 | tr -d '\r\n')
        printf '\033]52;c;%s\a' "$b64"
        echo -e "  ${GREEN}✓ ${label}已复制到剪贴板${RESET}"
    else
        printf '%b\n' "  ${YELLOW}终端不支持剪贴板写入，已直接显示（截图前请打码 UUID 和域名）：${RESET}"
        printf '%s\n' "$text"
    fi
}

page_nodes(){
    local init_mode tunnel_dom opt_dom direct_link opt_link sub qr_choice
    tunnel_dom=$(tr -d ' \t\r\n' < "$BASE_DIR/tunnel.domain" 2>/dev/null || true)
    [ -n "$tunnel_dom" ] || tunnel_dom="未知"
    opt_dom=$(tr -d ' \t\r\n' < "$BASE_DIR/opt-domain" 2>/dev/null || echo "cf.090227.xyz")
    [ -n "$opt_dom" ] || opt_dom="cf.090227.xyz"

    direct_link=$(cat "$BASE_DIR/node.txt" 2>/dev/null || true)
    opt_link=$(cat "$BASE_DIR/node-opt.txt" 2>/dev/null || true)

    while true; do
        [ -t 1 ] && clear 2>/dev/null || true
        echo
        echo "  [节点链接]"
        echo
        echo "  1. 直连节点   (默认使用，${tunnel_dom})"
        echo "  2. 优选节点   (速度慢时换这个，${opt_dom})"
        echo "  3. 显示二维码  (手机扫码导入)"
        echo "  0. 返回主菜单"
        echo
        printf '❯ 请选择 [默认: 1]: '
        read -r sub || exit 0
        sub=${sub:-1}
        case "$sub" in
            0) return 0 ;;
            1)
                echo
                if [ -n "$direct_link" ]; then
                    copy_osc52 "$direct_link" "直连节点"
                    printf '\n直连节点：\n'
                    printf '%b%s%b\n' "$HL_DIRECT" "$direct_link" "$HL_RESET"
                else
                    echo -e "  ${RED}未找到直连节点文件 ($BASE_DIR/node.txt)${RESET}"
                fi
                pause_back
                ;;
            2)
                echo
                if [ -n "$opt_link" ]; then
                    copy_osc52 "$opt_link" "优选节点"
                    printf '\n优选节点：\n'
                    printf '%b%s%b\n' "$HL_OPT" "$opt_link" "$HL_RESET"
                else
                    echo -e "  ${RED}未找到优选节点文件 ($BASE_DIR/node-opt.txt)${RESET}"
                fi
                pause_back
                ;;
            3)
                echo
                if ! command -v qrencode >/dev/null 2>&1; then
                    local qr_vm=512
                    if [ -r /proc/meminfo ]; then
                        qr_vm=$(awk '/^(MemTotal|SwapTotal):/ {s+=$2} END {printf "%.0f", s/1024}' /proc/meminfo 2>/dev/null || echo 512)
                    fi
                    if command -v apk >/dev/null 2>&1; then
                        if [ "${qr_vm:-0}" -lt 96 ]; then
                            echo -e "  ${YELLOW}当前机器可用内存+Swap 仅 ${qr_vm}MB，安装二维码工具可能触发 OOM，已跳过。${RESET}"
                            echo "  建议直接选 1 或 2 复制节点链接。"
                            pause_back
                            continue
                        fi
                        echo "  正在安装二维码工具 (libqrencode-tools)..."
                        apk add --no-cache -q libqrencode-tools >/dev/null 2>&1 || true
                    elif command -v apt-get >/dev/null 2>&1; then
                        if [ "${qr_vm:-0}" -lt 192 ]; then
                            echo -e "  ${YELLOW}当前机器可用内存+Swap 仅 ${qr_vm}MB，运行 apt 安装 qrencode 可能触发 OOM，已跳过。${RESET}"
                            echo "  建议直接选 1 或 2 复制节点链接。"
                            pause_back
                            continue
                        fi
                        echo "  正在安装二维码工具 (qrencode)..."
                        DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Languages=none update -qq >/dev/null 2>&1 && \
                        DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Languages=none install -y -qq --no-install-recommends qrencode >/dev/null 2>&1 || true
                    fi
                fi
                if ! command -v qrencode >/dev/null 2>&1; then
                    echo -e "  ${RED}qrencode 安装失败，请检查软件源或网络${RESET}"
                    pause_back
                    continue
                fi
                printf '  生成哪个节点的二维码？[1=直连 / 2=优选，默认 1]: '
                read -r qr_choice || exit 0
                qr_choice=${qr_choice:-1}
                echo
                if [ "$qr_choice" = "2" ] && [ -n "$opt_link" ]; then
                    qrencode -t ANSIUTF8 "$opt_link"
                elif [ -n "$direct_link" ]; then
                    qrencode -t ANSIUTF8 "$direct_link"
                else
                    echo -e "  ${RED}节点链接为空${RESET}"
                fi
                pause_back
                ;;
            *)
                echo -e "  ${YELLOW}无效选择，请输入 0-3${RESET}"
                sleep 1
                ;;
        esac
    done
}

page_switch_opt(){
    local cur_opt new_opt
    cur_opt=$(tr -d ' \t\r\n' < "$BASE_DIR/opt-domain" 2>/dev/null || echo "cf.090227.xyz")
    [ -n "$cur_opt" ] || cur_opt="cf.090227.xyz"
    echo
    echo "  [切换优选地址]"
    echo "  当前优选地址: ${cur_opt}"
    echo
    printf '❯ 请输入新的优选域名或 IP（直接回车返回）: '
    read -r new_opt || exit 0
    new_opt=$(printf '%s' "$new_opt" | tr -d ' \t\r\n')
    [ -n "$new_opt" ] || return 0

    if [ ! -x /usr/local/bin/easynode-opt-node ]; then
        echo -e "  ${RED}未找到 /usr/local/bin/easynode-opt-node${RESET}"
        pause_back
        return 1
    fi

    if /usr/local/bin/easynode-opt-node "$new_opt" >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 已切换优选地址为 ${new_opt}，node-opt.txt 已更新${RESET}"
    else
        echo -e "  ${RED}✗ 切换失败，请检查 /etc/easynode/info 与 node.txt${RESET}"
    fi
    pause_back
}

page_restart_services(){
    local init_mode restart_at old_dom new_dom="" i uuid="" ws_path="" port="" node_line
    init_mode=$(detect_init_mode)
    old_dom=$(tr -d ' \t\r\n' < "$BASE_DIR/tunnel.domain" 2>/dev/null || true)

    echo
    echo "  [重启 Xray / 隧道]"
    echo "  正在重启服务并等待新隧道域名..."

    restart_at=$(date +"%Y-%m-%d %H:%M:%S")
    if [ "$init_mode" = "systemd" ]; then
        systemctl restart easynode-xray >/dev/null 2>&1 || true
        systemctl restart easynode-cloudflared >/dev/null 2>&1 || true
    elif [ "$init_mode" = "openrc" ]; then
        [ -f /var/log/easynode-cloudflared.log ] && : > /var/log/easynode-cloudflared.log 2>/dev/null || true
        rc-service easynode-xray restart >/dev/null 2>&1 || true
        rc-service easynode-cloudflared restart >/dev/null 2>&1 || true
    else
        echo -e "  ${RED}未检测到 systemd 或 OpenRC${RESET}"
        pause_back
        return 1
    fi

    for i in 1 2 3 4 5 6; do
        sleep 3
        if [ "$init_mode" = "systemd" ] && command -v journalctl >/dev/null 2>&1; then
            new_dom=$(journalctl -u easynode-cloudflared --since "$restart_at" -n 200 --no-pager 2>/dev/null \
                | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
        elif [ -f /var/log/easynode-cloudflared.log ]; then
            new_dom=$(grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' /var/log/easynode-cloudflared.log 2>/dev/null | tail -n1 || true)
        fi
        new_dom=${new_dom#https://}
        if [ -n "$new_dom" ] && [ "$new_dom" != "$old_dom" ]; then
            break
        fi
    done

    if [ -n "$new_dom" ] && [ -f "$BASE_DIR/info" ]; then
        # shellcheck disable=SC1090
        . "$BASE_DIR/info"
        uuid="${UUID:-}"
        ws_path="${WS_PATH:-}"
        if [ -n "$uuid" ] && [ -n "$ws_path" ]; then
            umask 077
            printf '%s\n' "$new_dom" > "$BASE_DIR/tunnel.domain.tmp" && mv -f "$BASE_DIR/tunnel.domain.tmp" "$BASE_DIR/tunnel.domain"
            printf 'domain=%s\nupdated=%s\n' "$new_dom" "$(date '+%Y-%m-%d %H:%M:%S')" > "$BASE_DIR/tunnel.meta.tmp" && mv -f "$BASE_DIR/tunnel.meta.tmp" "$BASE_DIR/tunnel.meta"
            node_line="vless://${uuid}@${new_dom}:443?encryption=none&security=tls&type=ws&host=${new_dom}&path=%2F${ws_path}#easynode"
            printf '%s\n' "$node_line" > "$BASE_DIR/node.txt.tmp" && mv -f "$BASE_DIR/node.txt.tmp" "$BASE_DIR/node.txt"
            rm -f "$BASE_DIR/health.json"
            [ -x /usr/local/bin/easynode-opt-node ] && /usr/local/bin/easynode-opt-node >/dev/null 2>&1 || true
        fi
        echo -e "  ${GREEN}✓ 服务已重启，节点链接已同步新域名: ${new_dom}${RESET}"
    else
        echo -e "  ${YELLOW}! 服务已重启，新隧道域名仍在建立中（稍后将由守护自动同步）${RESET}"
    fi
    pause_back
}

page_logs(){
    local init_mode h_status h_checked h_action h_xr h_cf t1 t2 t3
    init_mode=$(detect_init_mode)
    [ -t 1 ] && clear 2>/dev/null || true
    echo
    echo "  [自愈记录与日志]"
    echo
    if [ -f "$BASE_DIR/health.json" ]; then
        h_status=$(json_val "$BASE_DIR/health.json" "status")
        h_checked=$(json_val "$BASE_DIR/health.json" "checked")
        h_action=$(json_val "$BASE_DIR/health.json" "action")
        h_xr=$(json_val "$BASE_DIR/health.json" "xray_restarts")
        h_cf=$(json_val "$BASE_DIR/health.json" "cloudflared_restarts")
        echo "  最近体检: ${h_checked:-未知} | 结果: ${h_status:-未知} | 动作: ${h_action:-none}"
        echo "  累计重启: Xray ${h_xr:-0} 次 | Cloudflared ${h_cf:-0} 次"
    else
        echo "  尚无体检记录 (/etc/easynode/health.json 未生成)"
    fi

    if [ "$init_mode" = "systemd" ]; then
        is_unit_active "easynode-watchdog.timer" "systemd" && t1="正常" || t1="停止"
        is_unit_active "easynode-health.timer" "systemd" && t2="正常" || t2="停止"
        is_unit_active "easynode-opt-node.timer" "systemd" && t3="正常" || t3="停止"
    elif [ "$init_mode" = "openrc" ]; then
        is_unit_active "easynode-watchdog" "openrc" && t1="正常" || t1="停止"
        is_unit_active "easynode-health" "openrc" && t2="正常" || t2="停止"
        is_unit_active "easynode-opt-node" "openrc" && t3="正常" || t3="停止"
    else
        t1="未知"; t2="未知"; t3="未知"
    fi
    echo "  定时器状态: watchdog(${t1}) · health(${t2}) · opt-node(${t3})"
    echo
    echo "  [最近服务日志]"
    if [ "$init_mode" = "systemd" ] && command -v journalctl >/dev/null 2>&1; then
        journalctl -u easynode-xray -u easynode-cloudflared -n 5 --no-pager 2>/dev/null | sed 's/^/  /'
    elif [ -f /var/log/easynode-cloudflared.log ]; then
        tail -n 5 /var/log/easynode-cloudflared.log 2>/dev/null | sed 's/^/  /'
    else
        echo "  暂无可用日志"
    fi
    pause_back
}

page_deploy(){
    local direct_link opt_link
    echo
    echo "  [部署 / 更新节点]"
    if curl -fsSL "https://raw.githubusercontent.com/se-tang/easynode/main/easynode.sh?$(date +%s)" | bash -s -- deploy --no-panel; then
        direct_link=$(cat "$BASE_DIR/node.txt" 2>/dev/null || true)
        opt_link=$(cat "$BASE_DIR/node-opt.txt" 2>/dev/null || true)
        if [ -n "$direct_link" ]; then
            printf '\n直连节点：\n'
            printf '%b%s%b\n' "$HL_DIRECT" "$direct_link" "$HL_RESET"
        fi
        if [ -n "$opt_link" ]; then
            printf '\n优选节点：\n'
            printf '%b%s%b\n' "$HL_OPT" "$opt_link" "$HL_RESET"
        fi
    else
        echo -e "  ${RED}✗ 部署失败，请查看 /var/log/easynode-install.log${RESET}"
    fi
    pause_back
    if [ -x /usr/local/bin/ea ] && [ -r /dev/tty ]; then
        exec /usr/local/bin/ea </dev/tty
    fi
}

page_uninstall(){
    local ans
    echo
    printf '  确认卸载 EasyNode 并清理所有服务与配置？[y/N]: '
    read -r ans || exit 0
    case "$ans" in
        y|Y|yes|YES)
            curl -fsSL "https://raw.githubusercontent.com/se-tang/easynode/main/easynode.sh?$(date +%s)" | bash -s -- uninstall
            exit 0
            ;;
        *)
            return 0
            ;;
    esac
}

DEF_CHOICE=1
while true; do
    render_main_panel
    printf '❯ 请输入编号 [默认: %s]: ' "$DEF_CHOICE"
    read -r choice || exit 0
    choice=${choice:-$DEF_CHOICE}
    case "$choice" in
        0) exit 0 ;;
        1) page_deploy ;;
        2) page_nodes ;;
        3) page_switch_opt ;;
        4) page_restart_services ;;
        5) page_logs ;;
        6) page_uninstall ;;
        *)
            echo -e "  ${YELLOW}无效编号，请输入 0-6${RESET}"
            sleep 1
            ;;
    esac
done
PEOF
chmod 755 /usr/local/bin/ea
ln -sf /usr/local/bin/ea /usr/local/bin/easynode
echo -e "  ${GREEN}✓ 终端面板已安装 (快捷指令: ea)${RESET}"
}


#############################################
# 主流程
#############################################

step_prog(){
    [ "$VERBOSE" -eq 0 ] || return 0
    if [ -t 3 ]; then
        printf '\r\033[K  正在部署: %s' "$1" >&3
    fi
}

main(){
check_root
exec 3>&1
if [ "$VERBOSE" -eq 0 ]; then
    : > "$INSTALL_LOG" 2>/dev/null || INSTALL_LOG="/tmp/easynode-install.log"
    exec 1>>"$INSTALL_LOG"
    trap 'rc=$?; if [ "$rc" -ne 0 ]; then printf "\r\033[K" >&3; echo -e "${RED}✗ 部署中断（详情见 ${INSTALL_LOG}，或加 --verbose 重跑）${RESET}" >&3; fi' EXIT
else
    show_logo
fi

detect_os
detect_arch
detect_init

if [ "$INIT" = "none" ]; then
    echo -e "${RED}未检测到 systemd 或 OpenRC，无法创建系统服务，退出${RESET}" >&3
    exit 1
fi

echo -e "环境: ${GREEN}${PRETTY_NAME}${RESET} | ${ARCH_NAME} | ${INIT}"

step_prog "检查环境与依赖..."
ensure_swap
install_dependencies
breathe
prepare_directory

step_prog "配置 Xray..."
install_xray
breathe
generate_xray_config
create_service

step_prog "建立 Cloudflare 隧道..."
install_cloudflared
breathe
create_cloudflared_service
get_tunnel_domain
generate_node

step_prog "安装守护与面板..."
install_watchdog
install_health_guard
install_opt_node
install_panel

step_prog "校验链路..."
verify_tunnel
if [ "$VERBOSE" -eq 0 ]; then
    [ -t 3 ] && printf '\r\033[K' >&3
    trap - EXIT
    exec 1>&3 3>&-
else
    echo
fi

if [ "$NO_PANEL" -eq 0 ] && [ -r /dev/tty ] && [ -w /dev/tty ] && [ "$VERBOSE" -eq 0 ]; then
    exec /usr/local/bin/ea </dev/tty
fi

if [ "$VERIFY_OK" -eq 1 ]; then
    if [ "$NO_PANEL" -eq 1 ]; then
        echo -e "  ${GREEN}✓ 部署完成，链路校验通过${RESET}"
    else
        echo -e "${GREEN}部署完成。${RESET}输入 ${GREEN}ea${RESET} 打开面板。"
    fi
else
    echo -e "${YELLOW}部署完成，但链路校验未通过${RESET}"
    echo "可能原因：Cloudflare 临时隧道仍在建立中，或本机出站网络受限。"
    if [ "$INIT" = "openrc" ]; then
        echo "排查命令：rc-service easynode-xray status && rc-service easynode-cloudflared status && tail -n 20 /var/log/easynode-cloudflared.log"
    else
        echo "排查命令：systemctl status easynode-xray easynode-cloudflared && journalctl -u easynode-cloudflared -n 20 --no-pager"
    fi
fi
}


#############################################
# 一键卸载（删除所有痕迹）
#############################################

uninstall(){
show_logo
check_root
detect_init

echo
echo -e "${YELLOW}开始卸载 EasyNode...${RESET}"
echo

# 1. 停止并删除服务
if [ "$INIT" = "openrc" ]; then
    rc-service easynode-xray stop >/dev/null 2>&1 || true
    rc-service easynode-cloudflared stop >/dev/null 2>&1 || true
    rc-update del easynode-xray default >/dev/null 2>&1 || true
    rc-update del easynode-cloudflared default >/dev/null 2>&1 || true
    rm -f /etc/init.d/easynode-xray /etc/init.d/easynode-cloudflared
    # 停掉 watchdog / health / opt-node 常驻服务并删除其 init 脚本
    rc-service easynode-watchdog stop >/dev/null 2>&1 || true
    rc-update del easynode-watchdog default >/dev/null 2>&1 || true
    rm -f /etc/init.d/easynode-watchdog
    rc-service easynode-health stop >/dev/null 2>&1 || true
    rc-update del easynode-health default >/dev/null 2>&1 || true
    rm -f /etc/init.d/easynode-health
    rc-service easynode-opt-node stop >/dev/null 2>&1 || true
    rc-update del easynode-opt-node default >/dev/null 2>&1 || true
    rm -f /etc/init.d/easynode-opt-node
    # 清理早期版本用 crond 调度时写入的行（只删自己的，可能有用户自己的任务）
    sed -i '/easynode-watchdog/d' /etc/crontabs/root 2>/dev/null || true
else
    systemctl stop easynode-xray.service easynode-cloudflared.service >/dev/null 2>&1 || true
    systemctl disable easynode-xray.service easynode-cloudflared.service >/dev/null 2>&1 || true
    systemctl disable --now easynode-watchdog.timer >/dev/null 2>&1 || true
    # 先停健康守护：否则卸载中途它可能把已停掉的 xray 又拉起来
    systemctl disable --now easynode-health.timer >/dev/null 2>&1 || true
    systemctl disable --now easynode-opt-node.timer >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/easynode-xray.service /etc/systemd/system/easynode-cloudflared.service
    rm -f /etc/systemd/system/easynode-watchdog.service /etc/systemd/system/easynode-watchdog.timer
    rm -f /etc/systemd/system/easynode-health.service /etc/systemd/system/easynode-health.timer
    rm -f /etc/systemd/system/easynode-opt-node.service /etc/systemd/system/easynode-opt-node.timer
    systemctl daemon-reload >/dev/null 2>&1 || true
fi

# 1.5 停掉可能正在执行的 watchdog / health / opt-node，防止卸载过程中又写一次 node.txt
pkill -f "easynode-watchdog" >/dev/null 2>&1 || true
pkill -f "easynode-health"   >/dev/null 2>&1 || true
pkill -f "easynode-opt-node" >/dev/null 2>&1 || true

# 2. 杀掉残留进程
pkill -f "/usr/local/bin/xray" >/dev/null 2>&1 || true
pkill -f "/usr/local/bin/cloudflared" >/dev/null 2>&1 || true

# 3. 删除二进制与守护
rm -f /usr/local/bin/xray /usr/local/bin/cloudflared
rm -f /usr/local/bin/easynode-watchdog /usr/local/bin/easynode-watchdog-loop
rm -f /usr/local/bin/easynode-health /usr/local/bin/easynode-health-loop
rm -f /usr/local/bin/easynode-opt-node /usr/local/bin/easynode-opt-node-loop /usr/local/bin/easynode /usr/local/bin/ea
rm -rf /var/lib/easynode-cloudflared
rm -f /var/log/easynode-cloudflared.log

# 4. 删除配置目录
rm -rf /etc/easynode

# 5. 删除 swap（如有）
if [ -f /swapfile ]; then
    swapoff /swapfile >/dev/null 2>&1 || true
    rm -f /swapfile
    sed -i '/swapfile/d' /etc/fstab 2>/dev/null || true
fi

echo
echo -e "${GREEN}EasyNode 已卸载，所有痕迹已清理${RESET}"
echo
echo "已清理："
echo "  - 系统服务（easynode-xray / easynode-cloudflared）"
echo "  - 域名守护（watchdog 脚本与常驻循环 / systemd timer 或 OpenRC 服务 / tunnel.meta）"
echo "  - 健康守护（easynode-health 脚本与常驻循环 / systemd timer 或 OpenRC 服务 / health.json）"
echo "  - 二进制（/usr/local/bin/xray / cloudflared / easynode-watchdog / easynode-watchdog-loop / easynode-health / easynode-health-loop）"
echo "  - 配置目录（/etc/easynode）"
echo "  - cloudflared 状态目录（/var/lib/easynode-cloudflared）"
echo "  - cloudflared 日志（/var/log/easynode-cloudflared.log，如有）"
echo "  - swap 文件（/swapfile，如有）"
echo
}


#############################################
# 只安装/重装健康守护（给已经用 v1.2 部署好的机器补上自愈能力）
# 用法： curl -fsSL <脚本地址> | bash -s -- health
#############################################

install_health_only(){
show_logo
check_root
detect_init
[ "$INIT" = "none" ] && { echo -e "${RED}未检测到 systemd 或 OpenRC，退出${RESET}"; exit 1; }
[ -f "$BASE_DIR/info" ] || { echo -e "${RED}未检测到 $BASE_DIR/info，请先正常部署一次${RESET}"; exit 1; }
select_mem_tier
install_health_guard
echo
echo "健康守护安装完成。查看状态："
echo "  systemctl list-timers easynode-health.timer   # 或 rc-service easynode-health status"
echo "  cat $BASE_DIR/health.json"
}


#############################################
# ⚠️ 请不要 source 本脚本（重要）
#
# `source easynode.sh` / `. easynode.sh`（不带参数）会让下面的 case 落到
# * 分支，等于在真实机器上跑一次完整部署：重启 tunnel（换域名）、覆盖
# /etc/easynode 的 info / config.json。做函数级测试请到容器/临时机器里做。
#
# v1.3.0 曾在这里加过一个"被 source 就自动跳过"的守卫，结果把 README 的
# `curl -fsSL ... | bash` 一起拦掉了，导致完全装不上（已回滚）。
# 根因是 bash 里 `bash easynode.sh` 与 `source easynode.sh` 无法可靠区分：
#     bash 文件执行 : $0=/path/easynode.sh   BASH_SOURCE[0]=同值
#     source 载入   : $0=/path/easynode.sh   BASH_SOURCE[0]=同值   <- 完全相同
#     curl | bash   : $0=bash                BASH_SOURCE[0]=空
# 所以任何"能拦住 source"的判断都会同时拦住正常执行。这个守卫不要再加了。
#############################################

open_panel_only(){
check_root
install_panel >/dev/null
if [ -r /dev/tty ] && [ -w /dev/tty ]; then
    exec /usr/local/bin/ea </dev/tty
else
    echo -e "${GREEN}EasyNode 面板已就绪。${RESET}输入 ${GREEN}ea${RESET} 打开面板。"
fi
}

case "${ACTION_ARG:-}" in
    deploy|install)
        main
        ;;
    uninstall|remove|delete)
        uninstall
        ;;
    health|health-guard|guard)
        install_health_only
        ;;
    *)
        open_panel_only
        ;;
esac

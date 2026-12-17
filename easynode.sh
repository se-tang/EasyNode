#!/bin/bash

#################################################
# EasyNode
# VPS 一键节点部署工具
#
# Version: 1.5.0 (私有程序目录与安装归属校验)
#################################################

set -eo pipefail

# 本脚本依赖 bash（ RANDOM / {1..12} 等）；Alpine 默认无 bash，需先 apk add bash
if [ -z "${BASH_VERSION:-}" ]; then
    echo "请用 bash 运行本脚本（Alpine: apk add bash 后再执行）"
    exit 1
fi

VERSION="1.5.0"
# EasyNode ownership schema: 1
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
INSTALL_LOG="$BASE_DIR/install.log"
BIN_DIR=/usr/local/lib/easynode
OWNER="$BASE_DIR/.install-id"
LOCK_FILE="/run/easynode.lock"
VERIFY_OK=0
DID_HEAVY_IO=0
XRAY_BIN_CHANGED=0
CF_BIN_CHANGED=0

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
    local swap_avail=0
    if [ -r /proc/meminfo ]; then
        MEM_TOTAL=$(awk '/^MemTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null)
        swap_avail=$(awk '/^SwapTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    fi
    [ -z "${MEM_TOTAL:-}" ] && MEM_TOTAL=$(free -m 2>/dev/null | awk '/^Mem:/ {print $2}' || true)
    [ -z "${MEM_TOTAL:-}" ] && MEM_TOTAL=512
    [ -z "${swap_avail:-}" ] && swap_avail=0

    # 落挡阈值（下浮 15% 再减 12MB，抵消装完系统后的内存损耗）：
    #   >858 → 1G+   (标称 1024)
    #   >423 → 512   (标称 512)
    #   >206 → 256   (标称 256)
    #   >97  → 128   (标称 128)
    #   其余 → 64
    if   [ "$MEM_TOTAL" -gt 858 ]; then MEM_TIER=1G
    elif [ "$MEM_TOTAL" -gt 423 ]; then MEM_TIER=512
    elif [ "$MEM_TOTAL" -gt 206 ]; then MEM_TIER=256
    elif [ "$MEM_TOTAL" -gt 97  ]; then MEM_TIER=128
    else                                MEM_TIER=64
    fi

    case "$MEM_TIER" in
    64)
        if [ "$swap_avail" -lt 64 ]; then
            XRAY_GOMEMLIMIT=16MiB; XRAY_MEM_HIGH=22M; XRAY_MEM_MAX=28M
            CF_GOMEMLIMIT=18MiB;   CF_MEM_HIGH=24M;   CF_MEM_MAX=30M
        else
            XRAY_GOMEMLIMIT=24MiB; XRAY_MEM_HIGH=32M; XRAY_MEM_MAX=40M
            CF_GOMEMLIMIT=28MiB;   CF_MEM_HIGH=36M;   CF_MEM_MAX=44M
        fi
        ;;
    128)
        if [ "$swap_avail" -lt 64 ]; then
            XRAY_GOMEMLIMIT=28MiB; XRAY_MEM_HIGH=38M; XRAY_MEM_MAX=46M
            CF_GOMEMLIMIT=32MiB;   CF_MEM_HIGH=44M;   CF_MEM_MAX=54M
        else
            XRAY_GOMEMLIMIT=36MiB; XRAY_MEM_HIGH=48M; XRAY_MEM_MAX=56M
            CF_GOMEMLIMIT=40MiB;   CF_MEM_HIGH=52M;   CF_MEM_MAX=64M
        fi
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

    if [ "$swap_avail" -lt 64 ] && { [ "$MEM_TIER" = "64" ] || [ "$MEM_TIER" = "128" ]; }; then
        echo -e "  ${YELLOW}⚠️ 当前无可用 Swap（${swap_avail}MB），已收紧小内存限制避免 OOM${RESET}"
    fi
    echo -e "  挡位: ${GREEN}${MEM_TIER}${RESET}（可见 ${MEM_TOTAL}MB | Swap ${swap_avail}MB | xray ${XRAY_MEM_HIGH}/${XRAY_MEM_MAX} | cf ${CF_MEM_HIGH}/${CF_MEM_MAX}）"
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
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        INIT="systemd"
    elif { [ -d /run/openrc ] || [ -f /sbin/openrc-run ]; } && command -v rc-service >/dev/null 2>&1; then
        INIT="openrc"
    else
        INIT="none"
    fi
}

# busybox flock 不支持 -w，统一用 -n 轮询等待
flock_wait(){
    local timeout="${1:-180}" waited=0
    while ! flock -n 9; do
        [ "$waited" -ge "$timeout" ] && return 1
        sleep 1
        waited=$((waited + 1))
    done
}

acquire_global_lock(){
    local mode="${1:-wait}" timeout="${2:-180}" lf="${LOCK_FILE:-/run/easynode.lock}"
    local ldir
    ldir=$(dirname "$lf")
    if [ ! -d "$ldir" ] || [ ! -w "$ldir" ]; then
        [ -d "$BASE_DIR" ] && lf="$BASE_DIR/.lock" || return 0
    fi
    if [ -n "${EASYNODE_DIR_LOCK:-}" ] && [ "$EASYNODE_DIR_LOCK" = "${lf}.d" ] && [ -f "$EASYNODE_DIR_LOCK/pid" ]; then
        local held_pid
        held_pid=$(cut -d: -f1 "$EASYNODE_DIR_LOCK/pid" 2>/dev/null || true)
        if [ -n "$held_pid" ] && kill -0 "$held_pid" 2>/dev/null; then
            return 0
        fi
    fi
    # FD 9 指向锁文件不等于已持锁：必须实际 flock 成功
    if [ -e /proc/$BASHPID/fd/9 ] && [ -e "$lf" ] && [ /proc/$BASHPID/fd/9 -ef "$lf" ] && command -v flock >/dev/null 2>&1; then
        if flock -n 9; then
            return 0
        fi
        [ "$mode" = "nowait" ] && return 1
        echo -e "  ${YELLOW}等待另一个 EasyNode 操作完成（最多 ${timeout}s）...${RESET}" >&2
        flock_wait "$timeout" || {
            echo -e "${RED}另一个 EasyNode 操作正在进行，等待锁超时${RESET}" >&2
            return 1
        }
        return 0
    fi
    if command -v flock >/dev/null 2>&1; then
        exec 9>>"$lf"
        chmod 600 "$lf" 2>/dev/null || true
        if [ "$mode" = "nowait" ]; then
            flock -n 9 || { exec 9>&- 2>/dev/null || true; return 1; }
        else
            if ! flock -n 9; then
                echo -e "  ${YELLOW}等待另一个 EasyNode 操作完成（最多 ${timeout}s）...${RESET}" >&2
                flock_wait "$timeout" || {
                    exec 9>&- 2>/dev/null || true
                    echo -e "${RED}另一个 EasyNode 操作正在进行，等待锁超时${RESET}" >&2
                    return 1
                }
            fi
        fi
    else
        # 无 flock 时的目录原子锁兜底（过期清理：持有者死亡/PID 复用/空锁超时）
        local dlock="${lf}.d" waited=0 holder="" hpid="" hstart="" cur_start="" stale=0 mtime=0 now=0
        while ! mkdir "$dlock" 2>/dev/null; do
            stale=0
            if [ -f "$dlock/pid" ]; then
                holder=$(cat "$dlock/pid" 2>/dev/null || true)
                hpid=${holder%%:*}
                hstart=${holder#*:}
                [ "$hstart" = "$holder" ] && hstart=""
                if [ -z "$hpid" ] || ! kill -0 "$hpid" 2>/dev/null; then
                    stale=1
                elif [ -n "$hstart" ] && [ -r "/proc/$hpid/stat" ]; then
                    cur_start=$(cut -d' ' -f22 "/proc/$hpid/stat" 2>/dev/null || true)
                    [ -n "$cur_start" ] && [ "$cur_start" != "$hstart" ] && stale=1
                fi
            else
                mtime=$(stat -c %Y "$dlock" 2>/dev/null || echo 0)
                now=$(date +%s)
                [ "$mtime" -gt 0 ] && [ $((now - mtime)) -gt 10 ] && stale=1
            fi
            if [ "$stale" -eq 1 ]; then
                if mv "$dlock" "${dlock}.stale.$$" 2>/dev/null; then
                    rm -f "${dlock}.stale.$$"/pid 2>/dev/null || true
                    rmdir "${dlock}.stale.$$" 2>/dev/null || true
                fi
                continue
            fi
            if [ "$mode" = "nowait" ] || [ "$waited" -ge "$timeout" ]; then
                [ "$mode" = "wait" ] && echo -e "${RED}另一个 EasyNode 操作正在进行，等待锁超时${RESET}" >&2
                return 1
            fi
            sleep 1
            waited=$((waited + 1))
        done
        printf '%s:%s\n' "$$" "$(cut -d' ' -f22 /proc/$$/stat 2>/dev/null || echo 0)" > "$dlock/pid" 2>/dev/null || true
        EASYNODE_DIR_LOCK="$dlock"
        export EASYNODE_DIR_LOCK
    fi
}

# 部署中途装上 flock 后把目录锁升级为 flock，避免新守护进程改用 flock 后互不排斥
upgrade_global_lock(){
    local lf="${LOCK_FILE:-/run/easynode.lock}"
    [ -n "${EASYNODE_DIR_LOCK:-}" ] || return 0
    command -v flock >/dev/null 2>&1 || return 0
    [ -w "$(dirname "$lf")" ] || lf="$BASE_DIR/.lock"
    exec 9>>"$lf" || return 0
    chmod 600 "$lf" 2>/dev/null || true
    if flock_wait 30; then
        rm -f "$EASYNODE_DIR_LOCK/pid" 2>/dev/null || true
        rmdir "$EASYNODE_DIR_LOCK" 2>/dev/null || true
        unset EASYNODE_DIR_LOCK
    else
        exec 9>&- 2>/dev/null || true
    fi
}

release_global_lock(){
    if [ -e /proc/$BASHPID/fd/9 ]; then
        exec 9>&- 2>/dev/null || true
    fi
    if [ -n "${EASYNODE_DIR_LOCK:-}" ] && [ -d "$EASYNODE_DIR_LOCK" ]; then
        rm -f "$EASYNODE_DIR_LOCK/pid" 2>/dev/null || true
        rmdir "$EASYNODE_DIR_LOCK" 2>/dev/null || true
        unset EASYNODE_DIR_LOCK
    fi
}

# 只认本次安装的私有目录；无标识的旧版不能靠文件名推断归属。
ownership_error(){
    printf 'EasyNode: 无法确认归属，已停止操作：%s\n' "$1" >&2
    exit 1
}

load_owner(){
    [[ -d $BASE_DIR && ! -L $BASE_DIR && -f $OWNER && ! -L $OWNER ]] || ownership_error "$OWNER"
    IFS= read -r INSTALL_ID < "$OWNER" || ownership_error "$OWNER"
    [[ $INSTALL_ID =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || ownership_error "$OWNER"
    if [[ -e $BIN_DIR || -L $BIN_DIR ]]; then
        [[ -d $BIN_DIR && ! -L $BIN_DIR && -f $BIN_DIR/.install-id && ! -L $BIN_DIR/.install-id ]] &&
            cmp -s "$OWNER" "$BIN_DIR/.install-id" || ownership_error "$BIN_DIR"
    fi
    SWAP_FILE="$BASE_DIR/swap-$INSTALL_ID"
    SWAP_ENTRY="$SWAP_FILE none swap sw 0 0 # EasyNode:$INSTALL_ID"
    local f
    for f in "$BASE_DIR"/* "$BASE_DIR"/.sha-* "$BASE_DIR"/.swap-inode "$BASE_DIR"/.lock "$BIN_DIR"/*; do
        [[ ! -L $f ]] || ownership_error "$f"
    done
    check_managed "$BASE_DIR/info"
    check_managed "$BASE_DIR/config.json"
}

prepare_owner(){
    if [[ ! -e $OWNER ]]; then
        local entry
        for entry in /usr/local/bin/{ea,easynode}; do
            [[ ! -e $entry && ! -L $entry ]] || ownership_error "$entry"
        done
    fi
    if [[ ! -e $BASE_DIR && ! -L $BASE_DIR ]]; then
        [[ ! -e $BIN_DIR && ! -L $BIN_DIR ]] || ownership_error "$BIN_DIR"
        mkdir -m 700 "$BASE_DIR"
        (umask 077; cat /proc/sys/kernel/random/uuid > "$OWNER")
    fi
    load_owner
    if [[ ! -d $BIN_DIR ]]; then
        mkdir -p /usr/local/lib
        mkdir -m 700 "$BIN_DIR"
        cp "$OWNER" "$BIN_DIR/.install-id"
    fi
    check_entrypoints
}

check_entrypoints(){
    local alias=/usr/local/bin/easynode
    check_managed /usr/local/bin/ea
    if [[ -L $alias || -e $alias ]]; then
        [[ -L $alias && $(readlink "$alias") == /usr/local/bin/ea && -f $BASE_DIR/.sha-ea ]] || ownership_error "$alias"
    fi
}

# 摘要仅作归属比对，不从记录加载命令或待删除路径。记录键使用固定文件名。
check_managed(){
    local file=$1 record="$BASE_DIR/.sha-${1##*/}" pending="$BASE_DIR/.sha-${1##*/}.pending" digest
    [[ -e $file || -L $file ]] || return 0
    [[ -f $file && ! -L $file ]] || ownership_error "$file"
    digest=$(sha256sum "$file") || ownership_error "$file"
    if [[ -f $record && ! -L $record && $(<"$record") == "$INSTALL_ID $digest" ]]; then
        rm -f "$pending" 2>/dev/null || true
        return 0
    fi
    # 崩溃恢复：若上次写入在替换目标文件与提交摘要之间被中断，凭待提交摘要自动完成提交
    if [[ -f $pending && ! -L $pending && $(<"$pending") == "$INSTALL_ID $digest" ]]; then
        mv -f "$pending" "$record" || ownership_error "$file"
        return 0
    fi
    ownership_error "$file"
}

commit_managed(){
    local src_tmp=$1 file=$2 mode=$3
    local record="$BASE_DIR/.sha-${file##*/}" pending="$BASE_DIR/.sha-${file##*/}.pending" ptmp digest dir
    dir=$(dirname "$file")
    if ! chmod "$mode" "$src_tmp"; then
        rm -f "$src_tmp"
        return 1
    fi
    digest=$(sha256sum "$src_tmp" | awk '{print $1}')
    ptmp=$(mktemp "${pending}.XXXXXX")
    if ! printf '%s %s  %s\n' "$INSTALL_ID" "$digest" "$file" > "$ptmp"; then
        rm -f "$src_tmp" "$ptmp"
        return 1
    fi
    chmod 600 "$ptmp" 2>/dev/null || true
    sync "$src_tmp" "$ptmp" 2>/dev/null || true
    if ! mv -f "$ptmp" "$pending"; then
        rm -f "$src_tmp" "$ptmp"
        return 1
    fi
    sync "$BASE_DIR" 2>/dev/null || true
    if ! mv -f "$src_tmp" "$file"; then
        rm -f "$src_tmp" "$pending"
        return 1
    fi
    sync "$dir" 2>/dev/null || true
    mv -f "$pending" "$record"
    sync "$BASE_DIR" 2>/dev/null || true
}

write_managed(){
    local file=$1 mode=$2 tmp
    check_managed "$file"
    tmp=$(mktemp "${file}.XXXXXX")
    if ! cat > "$tmp"; then
        rm -f "$tmp"
        exit 1
    fi
    if ! commit_managed "$tmp" "$file" "$mode"; then
        exit 1
    fi
}

# 先检查所有服务，再变更其中任何一个。目录中已有同名外部服务时拒绝接管。
check_units(){
    local unit file name fragment overrides reloaded=0
    UNITS=()
    if [[ $INIT == systemd ]]; then
        [[ ! -e $BASE_DIR/.sha-easynode-xray ]] || ownership_error '安装时使用 OpenRC'
        for unit in easynode-{health,watchdog,opt-node}.timer easynode-{health,watchdog,opt-node,xray,cloudflared}.service; do
            file=/etc/systemd/system/$unit
            check_managed "$file"
            if [[ ! -f $file && ! -e $BASE_DIR/.sha-$unit ]]; then
                local state
                state=$(systemctl show -p LoadState --value "$unit") || [[ $state == not-found ]] || ownership_error "$unit"
                [[ $state == not-found ]] || ownership_error "$unit"
                continue
            fi
            fragment=$(systemctl show -p FragmentPath --value "$unit" 2>/dev/null || true)
            if [[ -z $fragment && -f $file ]]; then
                # 上次部署在写入 unit 后、daemon-reload 前中断时，文件已落盘且
                # 归属校验已通过，但 systemd 尚未加载，FragmentPath 为空。
                # 先 reload 再复查，避免部署与卸载被永久锁死。
                if (( ! reloaded )); then
                    systemctl daemon-reload >/dev/null 2>&1 || ownership_error "$unit"
                    reloaded=1
                fi
                fragment=$(systemctl show -p FragmentPath --value "$unit") || ownership_error "$unit"
            fi
            overrides=$(systemctl show -p DropInPaths --value "$unit") || ownership_error "$unit"
            [[ -z $overrides ]] || ownership_error "$overrides"
            if [[ -f $file ]]; then
                [[ $fragment == "$file" ]] || ownership_error "$unit"
                UNITS+=("$file")
            elif [[ -n $fragment || -e $BASE_DIR/.sha-$unit ]]; then
                ownership_error "$unit"
            fi
        done
    elif [[ $INIT == openrc ]]; then
        [[ ! -e $BASE_DIR/.sha-easynode-xray.service ]] || ownership_error '安装时使用 systemd'
        for name in easynode-{health,watchdog,opt-node,xray,cloudflared}; do
            file=/etc/init.d/$name
            check_managed "$file"
            [[ ! -e /etc/conf.d/$name ]] || ownership_error "/etc/conf.d/$name"
            if [[ -f $file ]]; then
                UNITS+=("$file")
            elif [[ -e $BASE_DIR/.sha-$name ]]; then
                ownership_error "$name"
            fi
        done
    else
        ownership_error '没有找到服务管理器'
    fi
}


#############################################
# 内存检查 + swap（新增：防 OOM）
#############################################

ensure_swap(){
echo "[1/6] 检查内存、Swap 与依赖"

# 兼容 busybox 的 free（部分变体无 -m 输出 Mem:/Swap: 行）；pipefail 下 free 失败
# 不能让 set -e 在兜底逻辑之前就终止脚本，故每条管道都容错
MEM_TOTAL=$(free -m 2>/dev/null | awk '/^Mem:/ {print $2}' || true)
SWAP_TOTAL=$(free -m 2>/dev/null | awk '/^Swap:/ {print $2}' || true)
[ -z "$MEM_TOTAL" ] && MEM_TOTAL=$(free 2>/dev/null | awk '/^Mem:/ {printf "%.0f", $2/1024}' || true)
[ -z "$SWAP_TOTAL" ] && SWAP_TOTAL=$(free 2>/dev/null | awk '/^Swap:/ {printf "%.0f", $2/1024}' || true)
[ -z "$MEM_TOTAL" ] && MEM_TOTAL=512
# busybox 变体的 free 可能没有 Swap 行，不兜底的话下面的 -lt 比较会报 test 语法错
[ -z "$SWAP_TOTAL" ] && SWAP_TOTAL=0

# 小内存（<=512MB）且 swap 不足（<256MB）→ 尝试创建/修复并启用 swap 防 OOM
if [ "$MEM_TOTAL" -le 512 ] && [ "$SWAP_TOTAL" -lt 256 ]; then
    local need_create=1
    if [[ -e $SWAP_FILE || -L $SWAP_FILE ]]; then
        [[ -f $SWAP_FILE && ! -L $SWAP_FILE ]] || ownership_error "$SWAP_FILE"
        if [[ -f $BASE_DIR/.swap-inode && ! -L $BASE_DIR/.swap-inode ]]; then
            [[ $(stat -c '%d:%i' "$SWAP_FILE") == "$(<"$BASE_DIR/.swap-inode")" ]] || ownership_error "$SWAP_FILE"
        else
            ownership_error "$SWAP_FILE"
        fi
        if [[ -r /proc/swaps ]] && awk -v p="$SWAP_FILE" '$1==p {active=1} END {exit !active}' /proc/swaps; then
            local act_size
            act_size=$(stat -c '%s' "$SWAP_FILE" 2>/dev/null || echo 0)
            if [ "${act_size:-0}" -lt 67108864 ]; then
                echo -e "  ${YELLOW}⚠️ 已启用的专用 swap 容量偏小（$((act_size / 1048576))MB），建议检查磁盘空间${RESET}"
            fi
            if [ -f /etc/fstab ] && ! grep -Fxq "$SWAP_ENTRY" /etc/fstab; then
                printf '%s\n' "$SWAP_ENTRY" >> /etc/fstab
            fi
            need_create=0
        else
            local cur_size
            cur_size=$(stat -c '%s' "$SWAP_FILE" 2>/dev/null || echo 0)
            if [ "${cur_size:-0}" -ge 67108864 ] && { swapon "$SWAP_FILE" >/dev/null 2>&1 || { mkswap "$SWAP_FILE" >/dev/null 2>&1 && swapon "$SWAP_FILE" >/dev/null 2>&1; }; }; then
                if [ -f /etc/fstab ] && ! grep -Fxq "$SWAP_ENTRY" /etc/fstab; then
                    printf '%s\n' "$SWAP_ENTRY" >> /etc/fstab
                fi
                echo -e "  ${GREEN}✓ 已重新启用已有 swap${RESET}"
                need_create=0
            else
                echo -e "  ${YELLOW}⚠️ 检测到损坏或未完成的 swap 文件，清理重建...${RESET}"
                rm -f "$SWAP_FILE" "$BASE_DIR/.swap-inode"
            fi
        fi
    fi

    if [ "$need_create" -eq 1 ]; then
        FREE_DISK=$(df -Pm "$BASE_DIR" 2>/dev/null | awk 'NR==2 {print $4}' || true)
        if [ -z "$FREE_DISK" ]; then
            FREE_DISK=$(df -Pk "$BASE_DIR" 2>/dev/null | awk 'NR==2 {printf "%.0f", $4/1024}' || true)
        fi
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
                select_mem_tier
                return 0
            fi
        fi

        (umask 077; set -C; : > "$SWAP_FILE")
        stat -c '%d:%i' "$SWAP_FILE" > "$BASE_DIR/.swap-inode"
        if ! { dd if=/dev/zero of="$SWAP_FILE" bs=1M count=$SWAP_SIZE oflag=direct 2>/dev/null || \
               dd if=/dev/zero of="$SWAP_FILE" bs=1M count=$SWAP_SIZE 2>/dev/null; }; then
            rm -f "$SWAP_FILE" "$BASE_DIR/.swap-inode"
            echo -e "  ${YELLOW}⚠️ swap 文件写入失败，已清理残留并跳过${RESET}"
        elif mkswap "$SWAP_FILE" >/dev/null 2>&1 && swapon "$SWAP_FILE" >/dev/null 2>&1; then
            if [ -f /etc/fstab ]; then
                grep -Fxq "$SWAP_ENTRY" /etc/fstab || printf '%s\n' "$SWAP_ENTRY" >> /etc/fstab
            fi
            echo -e "  ${GREEN}✓ 已创建并启用 ${SWAP_SIZE}MB swap${RESET}"
        else
            rm -f "$SWAP_FILE" "$BASE_DIR/.swap-inode"
            echo -e "  ${YELLOW}⚠️ swap 启用失败，跳过${RESET}"
        fi
    fi
fi

# 在确认实际可用 Swap 之后再落挡，确保无 Swap 时收紧小内存档位上限
select_mem_tier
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
    if command -v busybox >/dev/null 2>&1; then
        local bb_list
        bb_list=$(busybox --list 2>/dev/null || true)
        case $'\n'"$bb_list"$'\n' in
            *$'\n'unzip$'\n'*) return 0 ;;
        esac
    fi
    return 1
}

install_dependencies(){
local NEED="" OPT_NEED=""
command -v curl >/dev/null 2>&1 || NEED="$NEED curl"
[ -f /etc/ssl/certs/ca-certificates.crt ] || NEED="$NEED ca-certificates"
has_zip_tool || NEED="$NEED unzip"
if ! command -v flock >/dev/null 2>&1; then
    [ "$PKG" = "apt" ] && NEED="$NEED util-linux"
    [ "$PKG" = "apk" ] && NEED="$NEED util-linux-misc"
fi

# 实时计算总可用内存（物理内存 + 已启用 Swap，MB）
local total_vm=512
if [ -r /proc/meminfo ]; then
    total_vm=$(awk '/^(MemTotal|SwapTotal):/ {s+=$2} END {printf "%.0f", s/1024}' /proc/meminfo 2>/dev/null || echo 512)
fi

# 小内存无足够 Swap 时，包管理器极易触发 OOM 杀进程/断 SSH；
# qrencode 属于可选功能：Alpine 需总内存+Swap >= 96MB，Debian/Ubuntu 需 >= 192MB 才尝试安装，失败不阻断部署。
if ! command -v qrencode >/dev/null 2>&1; then
    if [ "$PKG" = "apk" ] && [ "${total_vm:-0}" -ge 96 ]; then
        OPT_NEED="libqrencode-tools"
    elif [ "$PKG" = "apt" ] && [ "${total_vm:-0}" -ge 192 ]; then
        OPT_NEED="qrencode"
    fi
fi

if [ -z "$NEED" ] && [ -z "$OPT_NEED" ]; then
    echo -e "  依赖: 已就绪"
    return
fi

DID_HEAVY_IO=1
case $PKG in
apt)
    export DEBIAN_FRONTEND=noninteractive
    sync
    { echo 3 > /proc/sys/vm/drop_caches; } 2>/dev/null || true
    if [ -n "$NEED" ]; then
        echo "  安装必选依赖:${NEED}..."
        apt-get -o Acquire::Languages=none -o APT::Periodic::Enable=0 -o APT::Cache-Start=4194304 -o APT::Cache-Grow=1048576 update -qq 2>&1
        sync
        { echo 3 > /proc/sys/vm/drop_caches; } 2>/dev/null || true
        apt-get -o Acquire::Languages=none -o APT::Cache-Start=4194304 -o APT::Cache-Grow=1048576 install -y -qq --no-install-recommends $NEED 2>&1
    elif [ -n "$OPT_NEED" ]; then
        apt-get -o Acquire::Languages=none -o APT::Periodic::Enable=0 -o APT::Cache-Start=4194304 -o APT::Cache-Grow=1048576 update -qq 2>&1 || true
    fi
    if [ -n "$OPT_NEED" ]; then
        echo "  尝试安装可选依赖: ${OPT_NEED}..."
        if ! apt-get -o Acquire::Languages=none -o APT::Cache-Start=4194304 -o APT::Cache-Grow=1048576 install -y -qq --no-install-recommends $OPT_NEED 2>&1; then
            echo -e "  ${YELLOW}⚠️ 可选依赖 ${OPT_NEED} 安装失败，跳过（不影响节点部署）${RESET}"
        fi
    fi
    apt-get clean >/dev/null 2>&1 || true
    ;;
apk)
    if [ -n "$NEED" ]; then
        echo "  安装必选依赖:${NEED}..."
        apk add --no-cache -q $NEED 2>&1
    fi
    if [ -n "$OPT_NEED" ]; then
        echo "  尝试安装可选依赖: ${OPT_NEED}..."
        if ! apk add --no-cache -q $OPT_NEED 2>&1; then
            echo -e "  ${YELLOW}⚠️ 可选依赖 ${OPT_NEED} 安装失败，跳过（不影响节点部署）${RESET}"
        fi
    fi
    ;;
esac
echo -e "  ${GREEN}✓ 依赖安装完成${RESET}"
upgrade_global_lock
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
XRAY_BIN_CHANGED=0

check_managed "$BIN_DIR/xray"
if [ -f "$BIN_DIR/xray" ]; then
    if "$BIN_DIR/xray" version >/dev/null 2>&1; then
        XRAY_VER=$("$BIN_DIR/xray" version | awk 'NR==1 {print $2}')
        echo -e "  ${GREEN}✓ Xray ${XRAY_VER} 已安装${RESET}"
        return
    fi
    echo -e "  ${YELLOW}⚠️ 残留 Xray 二进制损坏，重新安装...${RESET}"
    rm -f "$BIN_DIR/xray"
fi

local TMP="$BIN_DIR/xray.zip" part="$BIN_DIR/xray.part" dgst="$BIN_DIR/xray.zip.dgst"
local base_url="https://github.com/XTLS/Xray-core/releases/latest/download"
if [ -n "${EASYNODE_XRAY_VERSION:-}" ]; then
    base_url="https://github.com/XTLS/Xray-core/releases/download/${EASYNODE_XRAY_VERSION}"
fi

case $ARCH_NAME in
amd64)
    URL="${base_url}/Xray-linux-64.zip"
    ;;
arm64)
    URL="${base_url}/Xray-linux-arm64-v8a.zip"
    ;;
esac

echo "  下载 Xray..."
DID_HEAVY_IO=1
curl -fsSL --proto '=https' --retry 5 --connect-timeout 15 --max-time 120 "$URL" -o "$TMP"
local want_sha="${EASYNODE_XRAY_SHA256:-}" got_sha
if [ -z "$want_sha" ]; then
    if curl -fsSL --proto '=https' --retry 3 --connect-timeout 10 --max-time 30 "${URL}.dgst" -o "$dgst" 2>/dev/null; then
        want_sha=$(awk '/^SHA256=/ {print $2; exit}' "$dgst" 2>/dev/null || true)
        rm -f "$dgst"
    fi
fi
if [ -z "$want_sha" ]; then
    echo -e "${RED}无法获取 Xray 官方校验和，已中止安装（可设置 EASYNODE_XRAY_SHA256 后重试）${RESET}"
    rm -f "$TMP" "$dgst"
    exit 1
fi
got_sha=$(sha256sum "$TMP" | awk '{print $1}')
if [ "$got_sha" != "$want_sha" ]; then
    echo -e "${RED}Xray 校验和不匹配（期望 ${want_sha}，实际 ${got_sha}）${RESET}"
    rm -f "$TMP" "$dgst"
    exit 1
fi

if command -v unzip >/dev/null 2>&1; then
    if ! unzip -p "$TMP" xray 2>/dev/null | dd of="$part" bs=1M oflag=direct 2>/dev/null; then
        if ! unzip -p "$TMP" xray 2>/dev/null | dd of="$part" bs=1M 2>/dev/null; then
            echo -e "${RED}Xray 解压失败${RESET}"
            rm -f "$TMP" "$part"
            exit 1
        fi
    fi
elif command -v busybox >/dev/null 2>&1 && case $'\n'"$(busybox --list 2>/dev/null || true)"$'\n' in *$'\n'unzip$'\n'*) true ;; *) false ;; esac; then
    if ! busybox unzip -p "$TMP" xray 2>/dev/null | dd of="$part" bs=1M 2>/dev/null; then
        echo -e "${RED}Xray 解压失败${RESET}"
        rm -f "$TMP" "$part"
        exit 1
    fi
elif command -v python3 >/dev/null 2>&1; then
    if ! python3 -c 'import zipfile,shutil,sys; z=zipfile.ZipFile(sys.argv[1]); s=z.open("xray"); d=open(sys.argv[2],"wb"); shutil.copyfileobj(s,d,65536); s.close(); d.close(); z.close()' "$TMP" "$part" 2>/dev/null; then
        echo -e "${RED}Xray 解压失败${RESET}"
        rm -f "$TMP" "$part"
        exit 1
    fi
elif command -v bsdtar >/dev/null 2>&1; then
    if ! bsdtar -xOf "$TMP" xray 2>/dev/null | dd of="$part" bs=1M 2>/dev/null; then
        echo -e "${RED}Xray 解压失败${RESET}"
        rm -f "$TMP" "$part"
        exit 1
    fi
else
    echo -e "${RED}缺少解压工具 (unzip/python3/bsdtar)，无法解压 Xray${RESET}"
    rm -f "$TMP" "$part"
    exit 1
fi

chmod 700 "$part"
rm -f "$TMP"

if [ ! -s "$part" ] || ! "$part" version >/dev/null 2>&1; then
    echo -e "${RED}Xray 二进制损坏或为空${RESET}"
    rm -f "$part"
    exit 1
fi

commit_managed "$part" "$BIN_DIR/xray" 700 || exit 1
XRAY_BIN_CHANGED=1
XRAY_VER=$("$BIN_DIR/xray" version | awk 'NR==1 {print $2}')
echo -e "  ${GREEN}✓ Xray ${XRAY_VER} 安装完成${RESET}"
}


#############################################
# 端口选择（避开 Linux 临时端口段 32768-60999）
#############################################

port_in_use(){
    # Alpine 可能没有 ss，退回 netstat；都没有就当作空闲（真被占用时服务起不来，Restart 会暴露）
    local listening=""
    if command -v ss >/dev/null 2>&1; then
        listening=$(ss -ltn 2>/dev/null || true)
    elif command -v netstat >/dev/null 2>&1; then
        listening=$(netstat -ltn 2>/dev/null || true)
    fi
    if [ -n "$listening" ]; then
        case "$listening" in
            *":$1 "*) return 0 ;;
            *) return 1 ;;
        esac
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
local old_cfg_sha="" new_cfg_sha=""
XRAY_CFG_CHANGED=1
[ -f "$BASE_DIR/config.json" ] && old_cfg_sha=$(sha256sum "$BASE_DIR/config.json" | awk '{print $1}')

if [ -f "$BASE_DIR/info" ]; then
    source "$BASE_DIR/info"
    if [ -z "$UUID" ] || [ -z "$PORT" ] || [ -z "$WS_PATH" ]; then
        echo -e "${RED}错误: $BASE_DIR/info 配置文件损坏${RESET}"
        exit 1
    fi
    CFG_STATUS="复用已有配置"
else
    UUID=$("$BIN_DIR/xray" uuid)
    PORT=$(pick_port)
    WS_PATH=$(cat /proc/sys/kernel/random/uuid | cut -d "-" -f1)

    if [ -z "$WS_PATH" ]; then
        echo -e "${RED}错误: 生成 WS_PATH 失败${RESET}"
        exit 1
    fi

write_managed "$BASE_DIR/info" 600 <<EOF
UUID=$UUID
PORT=$PORT
WS_PATH=$WS_PATH
EOF

CFG_STATUS="已生成新配置"
fi

write_managed "$BASE_DIR/config.json" 600 <<EOF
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

if ! "$BIN_DIR/xray" run -test -config "$BASE_DIR/config.json" >/dev/null 2>&1; then
    echo -e "${RED}Xray 配置校验失败：${RESET}"
    "$BIN_DIR/xray" run -test -config "$BASE_DIR/config.json" || true
    exit 1
fi

new_cfg_sha=$(sha256sum "$BASE_DIR/config.json" | awk '{print $1}')
if [ -n "$old_cfg_sha" ] && [ "$old_cfg_sha" = "$new_cfg_sha" ]; then
    XRAY_CFG_CHANGED=0
fi
echo -e "  ${GREEN}✓ ${CFG_STATUS}${RESET} (端口 ${PORT} | 路径 /${WS_PATH})"
}


#############################################
# 创建 systemd 服务（加内存限制）
#############################################

create_service(){
local unit_file new_unit old_sha="" new_sha="" need_restart=1
if [ "$INIT" = "openrc" ]; then
    unit_file=/etc/init.d/easynode-xray
    [ -f "$unit_file" ] && old_sha=$(sha256sum "$unit_file" | awk '{print $1}')
    # supervise-daemon 提供进程守护（等价 systemd 的 Restart=always），需 OpenRC >= 0.42
    write_managed "$unit_file" 755 <<EOF
#!/sbin/openrc-run
name="easynode-xray"
description="EasyNode Xray Service"
supervisor="supervise-daemon"
export GOMEMLIMIT="${XRAY_GOMEMLIMIT:-256MiB}"
command="/usr/local/lib/easynode/xray"
command_args="run -config /etc/easynode/config.json"
pidfile="/run/easynode-xray.pid"
depend() {
    need net
}
EOF
    new_sha=$(sha256sum "$unit_file" | awk '{print $1}')
    rc-update add easynode-xray default >/dev/null 2>&1
    if [ -n "$old_sha" ] && [ "$old_sha" = "$new_sha" ] && [ "${XRAY_CFG_CHANGED:-1}" -eq 0 ] && [ "${XRAY_BIN_CHANGED:-0}" -eq 0 ] && rc-service easynode-xray status >/dev/null 2>&1; then
        local lc
        lc=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${PORT}/" 2>/dev/null || true)
        [ "$lc" = "404" ] && need_restart=0
    fi
    if [ "$need_restart" -eq 1 ]; then
        rc-service easynode-xray restart >/dev/null 2>&1
    fi
else
    unit_file=/etc/systemd/system/easynode-xray.service
    [ -f "$unit_file" ] && old_sha=$(sha256sum "$unit_file" | awk '{print $1}')
    # systemd（Debian/Ubuntu）——总是重写，确保新版本内存限制等配置生效
    write_managed "$unit_file" 644 <<EOF
[Unit]
Description=EasyNode Xray Service
After=network.target

[Service]
Type=simple
WorkingDirectory=/etc/easynode
Environment=GOMEMLIMIT=${XRAY_GOMEMLIMIT:-256MiB}
ExecStart=/usr/local/lib/easynode/xray run -config /etc/easynode/config.json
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
    new_sha=$(sha256sum "$unit_file" | awk '{print $1}')
    systemctl daemon-reload
    systemctl enable easynode-xray.service >/dev/null 2>&1
    if [ -n "$old_sha" ] && [ "$old_sha" = "$new_sha" ] && [ "${XRAY_CFG_CHANGED:-1}" -eq 0 ] && [ "${XRAY_BIN_CHANGED:-0}" -eq 0 ] && systemctl is-active --quiet easynode-xray.service 2>/dev/null; then
        local lc
        lc=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${PORT}/" 2>/dev/null || true)
        [ "$lc" = "404" ] && need_restart=0
    fi
    if [ "$need_restart" -eq 1 ]; then
        systemctl restart easynode-xray.service
    fi
fi

if [ "$need_restart" -eq 0 ]; then
    echo -e "  ${GREEN}✓ easynode-xray 配置未变，保持运行${RESET}"
else
    echo -e "  ${GREEN}✓ easynode-xray 服务已启动${RESET}"
fi
}


#############################################
# 安装 Cloudflare Tunnel
#############################################

install_cloudflared(){
echo "[4/6] 安装并启动 Cloudflare Tunnel"
CF_BIN_CHANGED=0

check_managed "$BIN_DIR/cloudflared"
if [ -f "$BIN_DIR/cloudflared" ]; then
    if "$BIN_DIR/cloudflared" --version >/dev/null 2>&1; then
        CF_VER=$("$BIN_DIR/cloudflared" --version 2>&1 | awk '{print $3}')
        echo -e "  ${GREEN}✓ cloudflared ${CF_VER} 已安装${RESET}"
        return
    fi
    echo -e "  ${YELLOW}⚠️ 残留 cloudflared 二进制损坏，重新安装...${RESET}"
    rm -f "$BIN_DIR/cloudflared"
fi

local base_url="https://github.com/cloudflare/cloudflared/releases/latest/download"
if [ -n "${EASYNODE_CF_VERSION:-}" ]; then
    base_url="https://github.com/cloudflare/cloudflared/releases/download/${EASYNODE_CF_VERSION}"
fi

local cf_asset api_url
case $ARCH_NAME in
amd64) cf_asset="cloudflared-linux-amd64" ;;
arm64) cf_asset="cloudflared-linux-arm64" ;;
esac
URL="${base_url}/${cf_asset}"
if [ -n "${EASYNODE_CF_VERSION:-}" ]; then
    api_url="https://api.github.com/repos/cloudflare/cloudflared/releases/tags/${EASYNODE_CF_VERSION}"
else
    api_url="https://api.github.com/repos/cloudflare/cloudflared/releases/latest"
fi

echo "  下载 cloudflared..."
DID_HEAVY_IO=1
curl -fsSL --proto '=https' --retry 5 --connect-timeout 15 --max-time 120 "$URL" -o "$BIN_DIR/cloudflared.part"
local want_sha="${EASYNODE_CF_SHA256:-}" got_sha
if [ -z "$want_sha" ]; then
    local api_tmp="$BIN_DIR/cloudflared.api.json"
    if curl -fsSL --proto '=https' --retry 3 --connect-timeout 10 --max-time 30 \
        -H 'Accept: application/vnd.github+json' "$api_url" -o "$api_tmp" 2>/dev/null; then
        want_sha=$(awk -v asset="\"name\": \"$cf_asset\"" '
            index($0, asset) { found=1 }
            found && /"digest": "sha256:/ {
                line=$0
                sub(/.*"digest": "sha256:/, "", line)
                sub(/".*/, "", line)
                print line
                exit
            }' "$api_tmp" 2>/dev/null || true)
    fi
    rm -f "$api_tmp"
fi
if [ -z "$want_sha" ]; then
    echo -e "${RED}无法获取 cloudflared 官方校验和，已中止安装（可设置 EASYNODE_CF_SHA256 后重试）${RESET}"
    rm -f "$BIN_DIR/cloudflared.part"
    exit 1
fi
got_sha=$(sha256sum "$BIN_DIR/cloudflared.part" | awk '{print $1}')
if [ "$got_sha" != "$want_sha" ]; then
    echo -e "${RED}cloudflared 校验和不匹配（期望 ${want_sha}，实际 ${got_sha}）${RESET}"
    rm -f "$BIN_DIR/cloudflared.part"
    exit 1
fi
chmod 700 "$BIN_DIR/cloudflared.part"

if ! "$BIN_DIR/cloudflared.part" --version >/dev/null 2>&1; then
    echo -e "${RED}cloudflared 二进制损坏（下载不完整或架构不对）${RESET}"
    rm -f "$BIN_DIR/cloudflared.part"
    exit 1
fi

commit_managed "$BIN_DIR/cloudflared.part" "$BIN_DIR/cloudflared" 700 || exit 1
CF_BIN_CHANGED=1
CF_VER=$("$BIN_DIR/cloudflared" --version 2>&1 | awk '{print $3}')
echo -e "  ${GREEN}✓ cloudflared ${CF_VER} 安装完成${RESET}"
}


#############################################
# 创建 Cloudflare Tunnel 服务（加内存限制）
#############################################

probe_tunnel_domain(){
    local d="$1" c=""
    [ -n "$d" ] || return 1
    c=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 4 "https://$d/" 2>/dev/null || true)
    [ "$c" = "404" ] && return 0
    c=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 4 --resolve "$d:443:104.16.132.229" "https://$d/" 2>/dev/null || true)
    [ "$c" = "404" ] && return 0
    return 1
}

create_cloudflared_service(){
source "$BASE_DIR/info"
local unit_file old_sha="" new_sha="" existing_dom=""
CF_REUSED=0
CF_OLD_DOM=""
CF_CURSOR=""
CF_INVOCATION=""

if [ -f "$BASE_DIR/tunnel.domain" ]; then
    existing_dom=$(tr -d ' \t\r\n' < "$BASE_DIR/tunnel.domain" 2>/dev/null || true)
    existing_dom=${existing_dom#https://}
fi
if [ -z "$existing_dom" ] && [ -f "$BASE_DIR/node.txt" ]; then
    existing_dom=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$BASE_DIR/node.txt" 2>/dev/null | tr -d ' \t\r\n' || true)
fi
CF_OLD_DOM="$existing_dom"

if [ "$INIT" = "openrc" ]; then
    unit_file=/etc/init.d/easynode-cloudflared
    [ -f "$unit_file" ] && old_sha=$(sha256sum "$unit_file" | awk '{print $1}')
    # supervise-daemon 守护进程（挂了自动拉起），output_log 供提取 tunnel 地址
    # （sh/supervise-daemon.sh 会把 output_log/error_log 转成 --stdout/--stderr），需 OpenRC >= 0.42
    write_managed "$unit_file" 755 <<EOF
#!/sbin/openrc-run
name="easynode-cloudflared"
description="EasyNode Cloudflare Tunnel"
supervisor="supervise-daemon"
export GOMEMLIMIT="${CF_GOMEMLIMIT:-96MiB}"
command="/usr/local/lib/easynode/cloudflared"
command_args="tunnel --url http://127.0.0.1:$PORT --no-autoupdate"
pidfile="/run/easynode-cloudflared.pid"
output_log="/etc/easynode/cloudflared.log"
error_log="/etc/easynode/cloudflared.log"
depend() {
    need net
}
EOF
    new_sha=$(sha256sum "$unit_file" | awk '{print $1}')
    rc-update add easynode-cloudflared default >/dev/null 2>&1
    if [ -n "$old_sha" ] && [ "$old_sha" = "$new_sha" ] && [ "${CF_BIN_CHANGED:-0}" -eq 0 ] && [ -n "$existing_dom" ] && rc-service easynode-cloudflared status >/dev/null 2>&1 && probe_tunnel_domain "$existing_dom"; then
        CF_REUSED=1
        DOMAIN="$existing_dom"
        return 0
    fi
    # 清空旧日志，避免 get_tunnel_domain 抓到上一次部署的旧隧道域名
    : > /etc/easynode/cloudflared.log 2>/dev/null || true
    rc-service easynode-cloudflared restart >/dev/null 2>&1
else
    # systemd（Debian/Ubuntu）——总是重写
    # HOME 指到独立目录 + ReadWritePaths：让 ProtectSystem=strict 可用（strict 会把 /root 挂只读）
    mkdir -p /etc/easynode/cloudflared-home
    chmod 700 /etc/easynode/cloudflared-home

    unit_file=/etc/systemd/system/easynode-cloudflared.service
    [ -f "$unit_file" ] && old_sha=$(sha256sum "$unit_file" | awk '{print $1}')
    write_managed "$unit_file" 644 <<EOF
[Unit]
Description=EasyNode Cloudflare Tunnel
After=network.target

[Service]
Type=simple
Environment=HOME=/etc/easynode/cloudflared-home
Environment=GOMEMLIMIT=${CF_GOMEMLIMIT:-96MiB}
ExecStart=/usr/local/lib/easynode/cloudflared tunnel --url http://127.0.0.1:$PORT --no-autoupdate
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
ReadWritePaths=/etc/easynode/cloudflared-home

[Install]
WantedBy=multi-user.target
EOF
    new_sha=$(sha256sum "$unit_file" | awk '{print $1}')
    systemctl daemon-reload
    systemctl enable easynode-cloudflared.service >/dev/null 2>&1
    if [ -n "$old_sha" ] && [ "$old_sha" = "$new_sha" ] && [ "${CF_BIN_CHANGED:-0}" -eq 0 ] && [ -n "$existing_dom" ] && systemctl is-active --quiet easynode-cloudflared.service 2>/dev/null && probe_tunnel_domain "$existing_dom"; then
        CF_REUSED=1
        DOMAIN="$existing_dom"
        return 0
    fi

    # 记录重启前的 journal cursor 和时间，重启后再取新 InvocationID，避免同秒误抓旧隧道域名
    if command -v journalctl >/dev/null 2>&1; then
        CF_CURSOR=$(journalctl -u easynode-cloudflared -n 1 --show-cursor --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n1 || true)
    fi
    CF_RESTART_AT=$(date +"%Y-%m-%d %H:%M:%S")
    systemctl restart easynode-cloudflared.service
    CF_INVOCATION=$(systemctl show -p InvocationID --value easynode-cloudflared.service 2>/dev/null || true)
fi
}


#############################################
# 获取 Tunnel 地址
#############################################

get_tunnel_domain(){
if [ "${CF_REUSED:-0}" -eq 1 ] && [ -n "${DOMAIN:-}" ]; then
    echo -e "  ${GREEN}✓ 复用现有隧道${RESET}: ${DOMAIN}"
    return 0
fi

unset DOMAIN
local cand="" scoped=0

for i in $(seq 1 30)
do
cand=""
scoped=0
if [ "$INIT" = "openrc" ]; then
    scoped=1
    cand=$(grep -oE "https://[-a-zA-Z0-9]+\.trycloudflare\.com" /etc/easynode/cloudflared.log 2>/dev/null | tail -n1 || true)
else
    if [ -n "${CF_INVOCATION:-}" ]; then
        scoped=1
        cand=$(journalctl _SYSTEMD_INVOCATION_ID="$CF_INVOCATION" --no-pager -l 2>/dev/null | grep -oE "https://[-a-zA-Z0-9]+\.trycloudflare\.com" | tail -n1 || true)
    elif [ -n "${CF_CURSOR:-}" ]; then
        scoped=1
        cand=$(journalctl -u easynode-cloudflared --after-cursor="$CF_CURSOR" --no-pager -l 2>/dev/null | grep -oE "https://[-a-zA-Z0-9]+\.trycloudflare\.com" | tail -n1 || true)
    else
        cand=$(journalctl -u easynode-cloudflared --since "${CF_RESTART_AT:-5 minutes ago}" -n 200 --no-pager -l 2>/dev/null | grep -oE "https://[-a-zA-Z0-9]+\.trycloudflare\.com" | tail -n1 || true)
    fi
fi

cand=${cand#https://}
if [ -n "$cand" ]; then
    if [ -z "${CF_OLD_DOM:-}" ] || [ "$cand" != "$CF_OLD_DOM" ] || [ "$scoped" -eq 1 ] || probe_tunnel_domain "$cand"; then
        DOMAIN="$cand"
        break
    fi
fi

sleep 1
done

if [ -z "${DOMAIN:-}" ]; then
    echo -e "${RED}获取 Tunnel 地址失败（守护任务已安装，隧道恢复后将自动同步链接）${RESET}"
    exit 1
fi

echo -e "  ${GREEN}✓ 隧道已就绪${RESET}: ${DOMAIN}"
}


#############################################
# 生成节点
#############################################

generate_node(){
source "$BASE_DIR/info"

NODE="vless://$UUID@$DOMAIN:443?encryption=none&security=tls&type=ws&host=$DOMAIN&path=%2F$WS_PATH#easynode"

umask 077
local tmp
tmp=$(mktemp "$BASE_DIR/node.txt.XXXXXX")
printf '%s\n' "$NODE" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$BASE_DIR/node.txt"

# 侧车元数据：当前域名 + 更新时间（watchdog 检测到域名变化时也会刷新）
tmp=$(mktemp "$BASE_DIR/tunnel.meta.XXXXXX")
printf 'domain=%s\nupdated=%s\n' "$DOMAIN" "$(date '+%Y-%m-%d %H:%M:%S')" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$BASE_DIR/tunnel.meta"

# 权威域名文件：健康守护/watchdog 优先从这里读域名，不依赖会被轮转的日志
tmp=$(mktemp "$BASE_DIR/tunnel.domain.XXXXXX")
printf '%s\n' "$DOMAIN" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$BASE_DIR/tunnel.domain"

# 清掉上一条隧道遗留的 health.json 与退避状态，避免面板误报旧隧道失败
if [ "${CF_REUSED:-0}" -ne 1 ]; then
    rm -f "$BASE_DIR/health.json" "$BASE_DIR/health.state"
fi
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

for i in 1 2 3 4 5 6 7 8; do
    if probe_tunnel_domain "$DOMAIN"; then
        VERIFY_OK=1
        break
    fi
    [ "$i" -lt 8 ] && sleep 2
done

if [ "$VERIFY_OK" -eq 1 ]; then
    umask 077
    local tmp
    tmp=$(mktemp "$BASE_DIR/health.json.XXXXXX")
    cat > "$tmp" 2>/dev/null <<JSONEOF
{
  "checked": "$(date '+%Y-%m-%d %H:%M:%S%z')",
  "checked_epoch": $(date +%s),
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
    mv -f "$tmp" "$BASE_DIR/health.json" 2>/dev/null || rm -f "$tmp"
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
write_managed /usr/local/lib/easynode/watchdog 700 <<'WEOF'
#!/bin/bash
# EasyNode watchdog：检测 Quick Tunnel 域名变化并重写 node.txt
# 设计为完全静默：域名没变/未部署/信息不全时零输出零写盘

BASE_DIR="/etc/easynode"
INFO_FILE="$BASE_DIR/info"
NODE_FILE="$BASE_DIR/node.txt"
META_FILE="$BASE_DIR/tunnel.meta"
DOMAIN_FILE="$BASE_DIR/tunnel.domain"
CF_LOG="/etc/easynode/cloudflared.log"
LOCK_FILE="/run/easynode.lock"

# 未部署或已卸载 → 静默退出
[ -f "$INFO_FILE" ] || exit 0

# 全局互斥锁：校验 FD 9 是否真实指向锁文件，不可由外部环境变量伪造
if [ ! -w "$(dirname "$LOCK_FILE")" ]; then
    LOCK_FILE="$BASE_DIR/.lock"
fi
if [ -n "${EASYNODE_DIR_LOCK:-}" ] && [ "$EASYNODE_DIR_LOCK" = "${LOCK_FILE}.d" ] && [ -f "$EASYNODE_DIR_LOCK/pid" ] && kill -0 "$(cut -d: -f1 "$EASYNODE_DIR_LOCK/pid" 2>/dev/null)" 2>/dev/null; then
    :
elif [ -e /proc/$BASHPID/fd/9 ] && [ -e "$LOCK_FILE" ] && [ /proc/$BASHPID/fd/9 -ef "$LOCK_FILE" ] && command -v flock >/dev/null 2>&1; then
    flock -n 9 || exit 0
else
    if command -v flock >/dev/null 2>&1; then
        exec 9>>"$LOCK_FILE"
        chmod 600 "$LOCK_FILE" 2>/dev/null || true
        flock -n 9 || exit 0
    else
        DLOCK="${LOCK_FILE}.d"
        if ! mkdir "$DLOCK" 2>/dev/null; then
            holder=$(cut -d: -f1 "$DLOCK/pid" 2>/dev/null || true)
            if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
                rm -f "$DLOCK/pid" 2>/dev/null || true
                rmdir "$DLOCK" 2>/dev/null || true
                mkdir "$DLOCK" 2>/dev/null || exit 0
            else
                exit 0
            fi
        fi
        printf '%s:%s\n' "$$" "$(cut -d' ' -f22 /proc/$$/stat 2>/dev/null || echo 0)" > "$DLOCK/pid" 2>/dev/null || true
        trap 'rm -f "$DLOCK/pid" 2>/dev/null || true; rmdir "$DLOCK" 2>/dev/null || true' EXIT
    fi
fi

# 若权威域名文件缺失，先用 node.txt 兜底初始化（绝不向日志伪造域名行）
if [ ! -s "$DOMAIN_FILE" ] && [ -f "$NODE_FILE" ]; then
    CUR_DOM=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$NODE_FILE" 2>/dev/null || true)
    if [ -n "$CUR_DOM" ]; then
        umask 077
        tmp=$(mktemp "$DOMAIN_FILE.XXXXXX")
        if printf '%s\n' "$CUR_DOM" > "$tmp" 2>/dev/null && chmod 600 "$tmp" 2>/dev/null; then
            mv -f "$tmp" "$DOMAIN_FILE" 2>/dev/null || rm -f "$tmp"
        else
            rm -f "$tmp"
        fi
    fi
fi

# OpenRC 日志轮转：超 5MB 截留尾部 256KB（不伪造域名行，避免覆盖新域名或与 health 打架）
if [ -f "$CF_LOG" ]; then
    LOG_SIZE=$(wc -c < "$CF_LOG" 2>/dev/null || echo 0)
    if [ "$LOG_SIZE" -gt 5242880 ] 2>/dev/null; then
        tmp=$(mktemp "$CF_LOG.XXXXXX")
        if tail -c 262144 "$CF_LOG" > "$tmp" 2>/dev/null; then
            cat "$tmp" > "$CF_LOG" 2>/dev/null || true
        fi
        rm -f "$tmp"
    fi
fi

# 取当前域名：优先查当前 cloudflared 进程本次启动的日志，仅当日志无记录时回退 tunnel.domain
DOMAIN=""
if [ -d /run/systemd/system ] && command -v journalctl >/dev/null 2>&1 && command -v systemctl >/dev/null 2>&1; then
    INV_ID=$(systemctl show -p InvocationID --value easynode-cloudflared.service 2>/dev/null || true)
    if [ -n "$INV_ID" ]; then
        DOMAIN=$(journalctl _SYSTEMD_INVOCATION_ID="$INV_ID" --no-pager 2>/dev/null | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
    else
        DOMAIN=$(journalctl -u easynode-cloudflared -n 500 --no-pager 2>/dev/null | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
    fi
elif [ -f "$CF_LOG" ]; then
    DOMAIN=$(grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' "$CF_LOG" 2>/dev/null | tail -n1 || true)
fi
if [ -z "$DOMAIN" ] && [ -f "$DOMAIN_FILE" ]; then
    DOMAIN=$(tr -d ' \t\r\n' < "$DOMAIN_FILE" 2>/dev/null || true)
fi
[ -n "$DOMAIN" ] || exit 0
DOMAIN=${DOMAIN#https://}

# 写入权威域名文件（唯一临时文件原子替换）
umask 077
tmp=$(mktemp "$DOMAIN_FILE.XXXXXX")
if printf '%s\n' "$DOMAIN" > "$tmp" 2>/dev/null && chmod 600 "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$DOMAIN_FILE" 2>/dev/null || rm -f "$tmp"
else
    rm -f "$tmp"
fi

# 域名没变且 node.txt 已存在 → 静默退出
OLD_DOMAIN=""
[ -f "$NODE_FILE" ] && OLD_DOMAIN=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$NODE_FILE" 2>/dev/null || true)
[ -n "$OLD_DOMAIN" ] && [ "$OLD_DOMAIN" = "$DOMAIN" ] && exit 0

# 域名变了（或 node.txt 尚未生成）→ 复用原有 UUID/WS_PATH 重拼节点链接
. "$INFO_FILE"
if [ -z "${UUID:-}" ] || [ -z "${WS_PATH:-}" ]; then
    exit 0
fi

NODE="vless://$UUID@$DOMAIN:443?encryption=none&security=tls&type=ws&host=$DOMAIN&path=%2F$WS_PATH#easynode"

# 原子替换（mktemp + mv），umask 077 保证新文件仍是 600
umask 077
tmp=$(mktemp "$NODE_FILE.XXXXXX")
if printf '%s\n' "$NODE" > "$tmp" 2>/dev/null && chmod 600 "$tmp" 2>/dev/null && mv -f "$tmp" "$NODE_FILE"; then
    :
else
    rm -f "$tmp"
    exit 0
fi
tmp=$(mktemp "$META_FILE.XXXXXX")
if printf 'domain=%s\nupdated=%s\n' "$DOMAIN" "$(date '+%Y-%m-%d %H:%M:%S')" > "$tmp" 2>/dev/null && chmod 600 "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$META_FILE" 2>/dev/null || rm -f "$tmp"
else
    rm -f "$tmp"
fi
[ -x /usr/local/lib/easynode/opt-node ] && /usr/local/lib/easynode/opt-node >/dev/null 2>&1 || true

exit 0
WEOF

# 2. 定时执行
if [ "$INIT" = "openrc" ]; then
    # 不依赖 crond：实测部分精简 Alpine 没有 crond 的 init 脚本（/etc/init.d/crond 缺失），
    # rc-update 静默失败后 watchdog 永远不会被执行。改用 supervise-daemon 守护一个
    # 常驻循环（与其余服务同一守护风格），每 3 分钟跑一次 watchdog

write_managed /usr/local/lib/easynode/watchdog-loop 700 <<'LEOF'
#!/bin/sh
# EasyNode watchdog 常驻循环：每 3 分钟检测一次隧道域名
while true; do
    /usr/local/lib/easynode/watchdog >/dev/null 2>&1 || true
    sleep 180
done
LEOF

write_managed /etc/init.d/easynode-watchdog 755 <<'EOF'
#!/sbin/openrc-run
name="easynode-watchdog"
description="EasyNode Watchdog (tunnel domain sync)"
supervisor="supervise-daemon"
command="/usr/local/lib/easynode/watchdog-loop"
pidfile="/run/easynode-watchdog.pid"
EOF
    # （与 xray/cloudflared 两个 init 脚本保持一致）

    if rc-update add easynode-watchdog default >/dev/null 2>&1 && rc-service easynode-watchdog restart >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 域名守护 (watchdog): OpenRC 每 3 分钟${RESET}"
    else
        echo -e "  ${YELLOW}⚠️ watchdog 服务启动失败${RESET}"
    fi
else
write_managed /etc/systemd/system/easynode-watchdog.service 644 <<'EOF'
[Unit]
Description=EasyNode Watchdog (tunnel domain sync)
After=easynode-cloudflared.service

[Service]
Type=oneshot
ExecStart=/usr/local/lib/easynode/watchdog
EOF

write_managed /etc/systemd/system/easynode-watchdog.timer 644 <<'EOF'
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
write_managed /usr/local/lib/easynode/health 700 <<'HEOF'
#!/bin/bash
# EasyNode 健康守护：检测"服务在跑但节点不可用"并自动恢复。
# 只做恢复，不重建：UUID/PORT/WS_PATH 永不改动。
# 退出码 0 = 健康或已自愈；1 = 仍异常。
BASE=/etc/easynode
NODE_FILE=$BASE/node.txt
INFO=$BASE/info
STATUS=$BASE/health.json
STATE=$BASE/health.state
DOMAIN_FILE=$BASE/tunnel.domain
LOCK_FILE=/run/easynode.lock
[ -f "$INFO" ] || exit 0          # 未部署 → 静默退出

# 全局互斥锁：校验 FD 9 是否真实指向锁文件，不可由外部环境变量伪造
if [ ! -w "$(dirname "$LOCK_FILE")" ]; then
    LOCK_FILE="$BASE/.lock"
fi
if [ -n "${EASYNODE_DIR_LOCK:-}" ] && [ "$EASYNODE_DIR_LOCK" = "${LOCK_FILE}.d" ] && [ -f "$EASYNODE_DIR_LOCK/pid" ] && kill -0 "$(cut -d: -f1 "$EASYNODE_DIR_LOCK/pid" 2>/dev/null)" 2>/dev/null; then
    :
elif [ -e /proc/$BASHPID/fd/9 ] && [ -e "$LOCK_FILE" ] && [ /proc/$BASHPID/fd/9 -ef "$LOCK_FILE" ] && command -v flock >/dev/null 2>&1; then
    flock -n 9 || exit 0
else
    if command -v flock >/dev/null 2>&1; then
        exec 9>>"$LOCK_FILE"
        chmod 600 "$LOCK_FILE" 2>/dev/null || true
        flock -n 9 || exit 0
    else
        DLOCK="${LOCK_FILE}.d"
        if ! mkdir "$DLOCK" 2>/dev/null; then
            holder=$(cut -d: -f1 "$DLOCK/pid" 2>/dev/null || true)
            if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
                rm -f "$DLOCK/pid" 2>/dev/null || true
                rmdir "$DLOCK" 2>/dev/null || true
                mkdir "$DLOCK" 2>/dev/null || exit 0
            else
                exit 0
            fi
        fi
        printf '%s:%s\n' "$$" "$(cut -d' ' -f22 /proc/$$/stat 2>/dev/null || echo 0)" > "$DLOCK/pid" 2>/dev/null || true
        trap 'rm -f "$DLOCK/pid" 2>/dev/null || true; rmdir "$DLOCK" 2>/dev/null || true' EXIT
    fi
fi

log(){ echo "easynode-health: $*"; }
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    H_INIT="systemd"
elif { [ -d /run/openrc ] || [ -f /sbin/openrc-run ]; } && command -v rc-service >/dev/null 2>&1; then
    H_INIT="openrc"
else
    H_INIT="none"
fi

restart_unit(){
    if [ "$H_INIT" = "systemd" ]; then
        systemctl restart "$1" >/dev/null 2>&1 || return 1
    elif [ "$H_INIT" = "openrc" ]; then
        rc-service "$1" restart >/dev/null 2>&1 || return 1
    else
        return 1
    fi
}

atomic_write(){
    local target="$1" content="$2" tmp
    umask 077
    tmp=$(mktemp "${target}.XXXXXX") || return 1
    if printf '%s\n' "$content" > "$tmp" 2>/dev/null && chmod 600 "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$target" 2>/dev/null || { rm -f "$tmp"; return 1; }
    else
        rm -f "$tmp"
        return 1
    fi
}

write_status(){
    # $1=ok/fail  $2=domain  $3=xray_ok  $4=action
    local st="$1" dom="${2:-}" xo="${3:-0}" act="${4:-none}"
    local xr_rst=0 cf_rst=0 xr_mem=0 cf_mem=0 tmp
    if [ "$H_INIT" = "systemd" ]; then
        xr_rst=$(systemctl show easynode-xray -p NRestarts --value 2>/dev/null || echo 0)
        cf_rst=$(systemctl show easynode-cloudflared -p NRestarts --value 2>/dev/null || echo 0)
        xr_mem=$(cat /sys/fs/cgroup/system.slice/easynode-xray.service/memory.peak 2>/dev/null || echo 0)
        cf_mem=$(cat /sys/fs/cgroup/system.slice/easynode-cloudflared.service/memory.peak 2>/dev/null || echo 0)
    fi
    umask 077
    tmp=$(mktemp "${STATUS}.XXXXXX") || return 0
    # 注意：分隔符不能叫 EOF —— 本段整体处在外层 <<'HEOF' 里，
    # 内层若用 EOF 会让 bash 提前结束外层 heredoc，整个脚本语法崩掉。
    cat > "$tmp" 2>/dev/null <<JSONEOF
{
  "checked": "$(date '+%Y-%m-%d %H:%M:%S%z')",
  "checked_epoch": $(date +%s),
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
    chmod 600 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$STATUS" 2>/dev/null || rm -f "$tmp"
}

load_backoff(){
    XRAY_FAIL_COUNT=0
    XRAY_LAST_RESTART=0
    CF_FAIL_COUNT=0
    CF_LAST_RESTART=0
    if [ -f "$STATE" ]; then
        local k v
        while IFS='=' read -r k v || [ -n "$k" ]; do
            case "$k" in
                xray_fail_count)   [[ $v =~ ^[0-9]+$ ]] && XRAY_FAIL_COUNT=$v ;;
                xray_last_restart) [[ $v =~ ^[0-9]+$ ]] && XRAY_LAST_RESTART=$v ;;
                cf_fail_count)     [[ $v =~ ^[0-9]+$ ]] && CF_FAIL_COUNT=$v ;;
                cf_last_restart)   [[ $v =~ ^[0-9]+$ ]] && CF_LAST_RESTART=$v ;;
            esac
        done < "$STATE"
    fi
}

save_backoff(){
    if [ "${XRAY_FAIL_COUNT:-0}" -eq 0 ] && [ "${CF_FAIL_COUNT:-0}" -eq 0 ]; then
        rm -f "$STATE" 2>/dev/null || true
    else
        atomic_write "$STATE" "$(printf 'xray_fail_count=%s\nxray_last_restart=%s\ncf_fail_count=%s\ncf_last_restart=%s\n' \
            "${XRAY_FAIL_COUNT:-0}" "${XRAY_LAST_RESTART:-0}" "${CF_FAIL_COUNT:-0}" "${CF_LAST_RESTART:-0}")" || true
    fi
}

backoff_cooldown(){
    local n="${1:-0}"
    case "$n" in
        0) echo 0 ;;
        1) echo 60 ;;
        2) echo 120 ;;
        3) echo 300 ;;
        4) echo 900 ;;
        *) echo 1800 ;;
    esac
}

. "$INFO"
PORT=${PORT:-0}
WS_PATH=${WS_PATH:-}
[ "$PORT" != 0 ] || exit 0

ACTION="none"
load_backoff

# ---- 1. xray：本地回环端口必须有人应答（带指数退避与时钟回拨保护）----
xray_ok=0
for i in 1 2 3; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$PORT/" 2>/dev/null || true)
    [ "$code" = "404" ] && { xray_ok=1; break; }
    sleep 1
done
if [ "$xray_ok" = 1 ]; then
    if [ "$XRAY_FAIL_COUNT" -gt 0 ]; then
        XRAY_FAIL_COUNT=0
        XRAY_LAST_RESTART=0
        save_backoff
    fi
else
    NOW=$(date +%s)
    XR_COOLDOWN=$(backoff_cooldown "$XRAY_FAIL_COUNT")
    XR_ELAPSED=$((NOW - XRAY_LAST_RESTART))
    if [ "$XRAY_FAIL_COUNT" -gt 0 ] && [ "$XR_ELAPSED" -lt 0 ]; then
        XRAY_LAST_RESTART="$NOW"
        save_backoff
        XR_ELAPSED=0
    fi
    if [ "$XRAY_FAIL_COUNT" -gt 0 ] && [ "$XR_ELAPSED" -lt "$XR_COOLDOWN" ]; then
        log "xray 未应答，退避冷却中（连续失败 ${XRAY_FAIL_COUNT} 次，剩余 $((XR_COOLDOWN - XR_ELAPSED))s）"
        ACTION="backoff-xray"
    else
        log "xray 未应答（code=${code:-无}），重启 easynode-xray"
        XRAY_FAIL_COUNT=$((XRAY_FAIL_COUNT + 1))
        XRAY_LAST_RESTART="$NOW"
        save_backoff
        restart_unit easynode-xray || true
        ACTION="restart-xray"
        sleep 6
        for i in 1 2 3; do
            code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$PORT/" 2>/dev/null || true)
            [ "$code" = "404" ] && { xray_ok=1; break; }
            sleep 2
        done
        if [ "$xray_ok" = 1 ]; then
            log "xray 已恢复"
            XRAY_FAIL_COUNT=0
            XRAY_LAST_RESTART=0
            save_backoff
        else
            log "xray 重启后仍未应答"
        fi
    fi
fi

# ---- 2. 取当前隧道域名：只认当前 cloudflared 进程本次启动日志，找不到再回退持久化文件 ----
get_dom_from_log(){
    local inv_id="${1:-}" cursor="${2:-}" since="${3:-}" d=""
    if [ "$H_INIT" = "systemd" ] && command -v journalctl >/dev/null 2>&1; then
        if [ -n "$inv_id" ]; then
            d=$(journalctl _SYSTEMD_INVOCATION_ID="$inv_id" --no-pager 2>/dev/null \
                | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
        elif [ -n "$cursor" ]; then
            d=$(journalctl -u easynode-cloudflared --after-cursor="$cursor" --no-pager 2>/dev/null \
                | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
        elif [ -n "$since" ]; then
            d=$(journalctl -u easynode-cloudflared --since "$since" -n 200 --no-pager 2>/dev/null \
                | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
        else
            local cur_inv=""
            cur_inv=$(systemctl show -p InvocationID --value easynode-cloudflared.service 2>/dev/null || true)
            if [ -n "$cur_inv" ]; then
                d=$(journalctl _SYSTEMD_INVOCATION_ID="$cur_inv" --no-pager 2>/dev/null \
                    | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
            else
                d=$(journalctl -u easynode-cloudflared -n 500 --no-pager 2>/dev/null \
                    | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
            fi
        fi
    elif [ -f /etc/easynode/cloudflared.log ]; then
        d=$(grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' /etc/easynode/cloudflared.log 2>/dev/null | tail -n1 || true)
    fi
    echo "${d#https://}"
}

get_dom(){
    local d=""
    d=$(get_dom_from_log)
    if [ -z "$d" ] && [ -f "$DOMAIN_FILE" ]; then
        d=$(tr -d ' \t\r\n' < "$DOMAIN_FILE" 2>/dev/null || true)
    fi
    if [ -z "$d" ] && [ -f "$NODE_FILE" ]; then
        d=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$NODE_FILE" 2>/dev/null | tr -d ' \t\r\n' || true)
    fi
    echo "${d#https://}"
}

# Xray 自身仍不健康时，绝不误重启 cloudflared（避免单点故障放大并额外换域名）
if [ "$xray_ok" != 1 ]; then
    CUR_DOM=$(get_dom)
    log "xray 仍未恢复，跳过隧道探测与重启"
    write_status fail "$CUR_DOM" 0 "$ACTION"
    exit 1
fi

# 探测隧道是否端到端可用（HTTP 404 = 通，直连与 --resolve 边缘节点标准一致）
probe_dom(){
    local d="$1" tries="${2:-3}" c="" i
    [ -n "$d" ] || return 1
    for i in $(seq 1 "$tries"); do
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://$d/" 2>/dev/null || true)
        [ "$c" = "404" ] && return 0
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$d:443:104.16.132.229" "https://$d/" 2>/dev/null || true)
        [ "$c" = "404" ] && return 0
        [ "$i" -lt "$tries" ] && sleep 3
    done
    return 1
}

DOM=$(get_dom)
RECHECK_NEEDED=0

# ---- 3. cloudflared：隧道必须端到端可达（带指数退避与时钟回拨保护）----
if [ -n "$DOM" ] && probe_dom "$DOM" 3; then
    CF_FAIL_COUNT=0
    CF_LAST_RESTART=0
    save_backoff
    atomic_write "$DOMAIN_FILE" "$(printf '%s\n' "$DOM")" || true
else
    NOW=$(date +%s)
    COOLDOWN=$(backoff_cooldown "$CF_FAIL_COUNT")
    ELAPSED=$((NOW - CF_LAST_RESTART))
    if [ "$CF_FAIL_COUNT" -gt 0 ] && [ "$ELAPSED" -lt 0 ]; then
        CF_LAST_RESTART="$NOW"
        save_backoff
        ELAPSED=0
    fi
    if [ "$CF_FAIL_COUNT" -gt 0 ] && [ "$ELAPSED" -lt "$COOLDOWN" ]; then
        log "隧道不可用，退避冷却中（连续失败 ${CF_FAIL_COUNT} 次，剩余 $((COOLDOWN - ELAPSED))s）"
        write_status fail "$DOM" "$xray_ok" "backoff"
        exit 1
    fi

    OLD_DEAD_DOM="$DOM"
    if [ -n "$DOM" ]; then
        log "隧道不可用（https://$DOM/ 探测失败），重启 easynode-cloudflared"
    else
        log "无法确认隧道域名，重启 easynode-cloudflared 以取得域名"
    fi
    CF_FAIL_COUNT=$((CF_FAIL_COUNT + 1))
    CF_LAST_RESTART="$NOW"
    save_backoff

    CURSOR=""
    if [ "$H_INIT" = "systemd" ] && command -v journalctl >/dev/null 2>&1; then
        CURSOR=$(journalctl -u easynode-cloudflared -n 1 --show-cursor --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n1 || true)
    fi
    RESTART_AT=$(date +"%Y-%m-%d %H:%M:%S")
    # OpenRC 重启前清空旧日志，避免轮询时误抓到重启前的旧域名
    [ "$H_INIT" = "openrc" ] && [ -f /etc/easynode/cloudflared.log ] && : > /etc/easynode/cloudflared.log 2>/dev/null || true
    restart_unit easynode-cloudflared || true
    NEW_INV=""
    if [ "$H_INIT" = "systemd" ]; then
        NEW_INV=$(systemctl show -p InvocationID --value easynode-cloudflared.service 2>/dev/null || true)
    fi
    ACTION="restart-cloudflared"
    RECHECK_NEEDED=1
    DOM=""
    SCOPED=0
    if [ "$H_INIT" = "openrc" ] || [ -n "$NEW_INV" ] || [ -n "$CURSOR" ]; then
        SCOPED=1
    fi
    for i in 1 2 3 4 5 6; do
        sleep 5
        CAND=$(get_dom_from_log "$NEW_INV" "$CURSOR" "$RESTART_AT")
        if [ -n "$CAND" ]; then
            if [ -z "$OLD_DEAD_DOM" ] || [ "$CAND" != "$OLD_DEAD_DOM" ] || [ "$SCOPED" -eq 1 ] || probe_dom "$CAND" 1; then
                DOM="$CAND"
                break
            fi
        fi
    done
fi

[ -n "$DOM" ] || { log "仍无法取得新隧道域名"; write_status fail "" "$xray_ok" "$ACTION"; exit 1; }

# 记录权威域名
atomic_write "$DOMAIN_FILE" "$(printf '%s\n' "$DOM")" || true

# ---- 4. 同步 node.txt（只换域名，UUID/PORT/WS_PATH 复用）----
OLD=""
[ -f "$NODE_FILE" ] && OLD=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$NODE_FILE" 2>/dev/null || true)
if [ "$OLD" != "$DOM" ]; then
    NODE="vless://$UUID@$DOM:443?encryption=none&security=tls&type=ws&host=$DOM&path=%2F$WS_PATH#easynode"
    atomic_write "$NODE_FILE" "$(printf '%s\n' "$NODE")" || true
    atomic_write "$BASE/tunnel.meta" "$(printf 'domain=%s\nupdated=%s\n' "$DOM" "$(date '+%Y-%m-%d %H:%M:%S')")" || true
    [ -x /usr/local/lib/easynode/opt-node ] && /usr/local/lib/easynode/opt-node >/dev/null 2>&1 || true
    log "隧道域名变化: ${OLD:-无} -> $DOM，已更新 node.txt（客户端重新导入一次即可）"
    [ "$ACTION" = "none" ] && ACTION="sync-domain"
fi

# ---- 5. 复检（与探测保持完全一致的标准）----
if [ "$RECHECK_NEEDED" -eq 1 ]; then
    sleep 2
    if probe_dom "$DOM" 2; then
        CF_FAIL_COUNT=0
        CF_LAST_RESTART=0
        save_backoff
        log "复检通过：https://$DOM/ -> 404"
        write_status ok "$DOM" "$xray_ok" "$ACTION"
        exit 0
    fi
    log "复检未通过：https://$DOM/"
    write_status fail "$DOM" "$xray_ok" "$ACTION"
    exit 1
fi

write_status ok "$DOM" "$xray_ok" "$ACTION"
exit 0
HEOF

if [ "$INIT" = "openrc" ]; then
    # OpenRC：复用 watchdog 那套常驻循环的做法（部分精简 Alpine 没有 crond init 脚本）
write_managed /usr/local/lib/easynode/health-loop 700 <<'LEOF'
#!/bin/sh
# EasyNode 健康守护常驻循环：启动先等 60 秒避开刚部署/重启预热期，再每 60 秒端到端自检
sleep 60
while true; do
    /usr/local/lib/easynode/health >/dev/null 2>&1 || true
    sleep 60
done
LEOF

write_managed /etc/init.d/easynode-health 755 <<'EOF'
#!/sbin/openrc-run
name="easynode-health"
description="EasyNode Health Guard (end-to-end self-healing)"
supervisor="supervise-daemon"
command="/usr/local/lib/easynode/health-loop"
pidfile="/run/easynode-health.pid"
EOF

    if rc-update add easynode-health default >/dev/null 2>&1 && rc-service easynode-health restart >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 健康守护 (health): OpenRC 每 60 秒${RESET}"
    else
        echo -e "  ${YELLOW}⚠️ 健康守护启动失败${RESET}"
    fi
else
write_managed /etc/systemd/system/easynode-health.service 644 <<'EOF'
[Unit]
Description=EasyNode Health Guard (end-to-end self-healing)
After=easynode-xray.service easynode-cloudflared.service

[Service]
Type=oneshot
ExecStart=/usr/local/lib/easynode/health
EOF

write_managed /etc/systemd/system/easynode-health.timer 644 <<'EOF'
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
write_managed /usr/local/lib/easynode/opt-node 700 <<'OEOF'
#!/bin/bash
set -u
BASE=/etc/easynode
INFO=$BASE/info
NODE=$BASE/node.txt
DOMAIN_FILE=$BASE/tunnel.domain
OUT=$BASE/node-opt.txt
LOCK_FILE=/run/easynode.lock

is_valid_ipv4(){
    local ip="$1" o1 o2 o3 o4
    [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    o1=${BASH_REMATCH[1]} o2=${BASH_REMATCH[2]} o3=${BASH_REMATCH[3]} o4=${BASH_REMATCH[4]}
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

is_valid_ipv6(){
    local s="$1" has_dc=0 left="" right="" part groups=0
    local -a arr
    [[ $s == *:* && $s != *:::* && $s != *::*::* ]] || return 1
    # 拒绝首部或尾部单冒号（允许 :: 开头或结尾）
    [[ $s != :* || $s == ::* ]] || return 1
    [[ $s != *: || $s == *:: ]] || return 1
    if [[ $s == *::* ]]; then
        has_dc=1
        left=${s%%::*}
        right=${s#*::}
    else
        left=$s
        right=""
    fi
    # 校验左侧分组
    if [ -n "$left" ]; then
        IFS=':' read -ra arr <<< "$left"
        local lidx llast=$((${#arr[@]} - 1))
        for lidx in "${!arr[@]}"; do
            part=${arr[$lidx]}
            if [ "$has_dc" -eq 0 ] && [ "$lidx" -eq "$llast" ] && [[ $part == *.* ]]; then
                is_valid_ipv4 "$part" || return 1
                groups=$((groups + 2))
            else
                [[ $part =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
                groups=$((groups + 1))
            fi
        done
    fi
    # 校验右侧分组（末尾一段允许内嵌 IPv4，如 ::ffff:1.2.3.4）
    if [ -n "$right" ]; then
        IFS=':' read -ra arr <<< "$right"
        local idx last_idx=$((${#arr[@]} - 1))
        for idx in "${!arr[@]}"; do
            part=${arr[$idx]}
            if [ "$idx" -eq "$last_idx" ] && [[ $part == *.* ]]; then
                is_valid_ipv4 "$part" || return 1
                groups=$((groups + 2))
            else
                [[ $part =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
                groups=$((groups + 1))
            fi
        done
    fi
    if [ "$has_dc" -eq 1 ]; then
        (( groups < 8 ))
    else
        (( groups == 8 ))
    fi
}

# 校验优选地址：仅允许合法域名、IPv4 或严格 IPv6（拒绝含端口、@/?/#/& 等注入字符）
validate_opt_host(){
    local raw="$1" bare="$1"
    [ -n "$raw" ] || return 1
    [ "${#raw}" -le 253 ] || return 1
    case "$raw" in
        *[^A-Za-z0-9.\[\]:-]*) return 1 ;;
    esac
    if [[ $raw =~ ^[0-9.]+$ ]]; then
        is_valid_ipv4 "$raw" && return 0 || return 1
    fi
    if [[ $raw == \[*\] ]]; then
        bare=${raw#\[}
        bare=${bare%\]}
        is_valid_ipv6 "$bare" && return 0 || return 1
    fi
    if [[ $raw == *:* ]]; then
        is_valid_ipv6 "$raw" && return 0 || return 1
    fi
    case "$raw" in
        *\[*|*\]*) return 1 ;;
    esac
    # 合法域名（至少两段标签，每段 1-63 字符，首尾为字母数字）
    [[ $raw =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

atomic_write(){
    local target="$1" content="$2" tmp
    umask 077
    tmp=$(mktemp "${target}.XXXXXX") || return 1
    if printf '%s\n' "$content" > "$tmp" && chmod 600 "$tmp"; then
        mv -f "$tmp" "$target" || { rm -f "$tmp"; return 1; }
    else
        rm -f "$tmp"
        return 1
    fi
}

[ -f "$INFO" ] || { echo "未部署（缺 $INFO）" >&2; exit 1; }

# 全局互斥锁：校验 FD 9 是否真实指向锁文件；显式切换时等待最多 10 秒，定时刷新拿不到锁直接退出
if [ ! -w "$(dirname "$LOCK_FILE")" ]; then
    LOCK_FILE="$BASE/.lock"
fi
if [ -n "${EASYNODE_DIR_LOCK:-}" ] && [ "$EASYNODE_DIR_LOCK" = "${LOCK_FILE}.d" ] && [ -f "$EASYNODE_DIR_LOCK/pid" ] && kill -0 "$(cut -d: -f1 "$EASYNODE_DIR_LOCK/pid" 2>/dev/null)" 2>/dev/null; then
    :
elif [ -e /proc/$BASHPID/fd/9 ] && [ -e "$LOCK_FILE" ] && [ /proc/$BASHPID/fd/9 -ef "$LOCK_FILE" ] && command -v flock >/dev/null 2>&1; then
    flock -n 9 || exit 0
else
    if command -v flock >/dev/null 2>&1; then
        exec 9>>"$LOCK_FILE"
        chmod 600 "$LOCK_FILE" 2>/dev/null || true
        if [ "$#" -ge 1 ] || [ -n "${OPT_DOMAIN:-}" ]; then
            waited=0
            while ! flock -n 9; do
                [ "$waited" -ge 10 ] && { echo "另一个操作正在进行，请稍后重试" >&2; exit 1; }
                sleep 1
                waited=$((waited + 1))
            done
        else
            flock -n 9 || exit 0
        fi
    else
        DLOCK="${LOCK_FILE}.d"
        if ! mkdir "$DLOCK" 2>/dev/null; then
            holder=$(cut -d: -f1 "$DLOCK/pid" 2>/dev/null || true)
            if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
                rm -f "$DLOCK/pid" 2>/dev/null || true
                rmdir "$DLOCK" 2>/dev/null || true
                mkdir "$DLOCK" 2>/dev/null || exit 0
            else
                exit 0
            fi
        fi
        printf '%s:%s\n' "$$" "$(cut -d' ' -f22 /proc/$$/stat 2>/dev/null || echo 0)" > "$DLOCK/pid" 2>/dev/null || true
        trap 'rm -f "$DLOCK/pid" 2>/dev/null || true; rmdir "$DLOCK" 2>/dev/null || true' EXIT
    fi
fi

DEF_OPT="cf.090227.xyz"
REPAIR_SAVED=0
if [ -f "$BASE/opt-domain" ]; then
    SAVED_OPT=$(tr -d ' \t\r\n' < "$BASE/opt-domain" 2>/dev/null || true)
    if validate_opt_host "$SAVED_OPT"; then
        DEF_OPT="$SAVED_OPT"
    else
        REPAIR_SAVED=1
    fi
fi
if [ "$#" -ge 1 ]; then
    OPT="$1"
else
    OPT="${OPT_DOMAIN:-$DEF_OPT}"
fi
OPT=$(printf '%s' "$OPT" | tr -d ' \t\r\n')
if ! validate_opt_host "$OPT"; then
    echo "无效的优选地址（仅支持合法域名、IPv4 或 IPv6，不含端口或特殊字符）: ${OPT:-空}" >&2
    exit 1
fi

. "$INFO"
[ -n "${UUID:-}" ] && [ -n "${WS_PATH:-}" ] || { echo "info 配置不完整" >&2; exit 1; }

TUNNEL=""
if [ -f "$DOMAIN_FILE" ]; then
    TUNNEL=$(tr -d ' \t\r\n' < "$DOMAIN_FILE" 2>/dev/null || true)
    TUNNEL=${TUNNEL#https://}
fi
if [ -z "$TUNNEL" ] && [ -f "$NODE" ]; then
    TUNNEL=$(sed -n 's|^vless://[^@]*@\([^:]*\):.*|\1|p' "$NODE" 2>/dev/null | tr -d ' \t\r\n' || true)
fi
[ -n "$TUNNEL" ] || { echo "无法获取隧道域名（缺 tunnel.domain / node.txt）" >&2; exit 1; }

OPT_HOST="$OPT"
case "$OPT_HOST" in
    \[*\]) ;;
    *:*)   OPT_HOST="[$OPT_HOST]" ;;
esac

if [ "$#" -ge 1 ] || [ -n "${OPT_DOMAIN:-}" ] || [ ! -f "$BASE/opt-domain" ] || [ "$REPAIR_SAVED" -eq 1 ]; then
    atomic_write "$BASE/opt-domain" "$(printf '%s\n' "$OPT")" || exit 1
fi

LINE="vless://${UUID}@${OPT_HOST}:443?encryption=none&security=tls&sni=${TUNNEL}&type=ws&host=${TUNNEL}&path=%2F${WS_PATH}#EasyNode-CF"

atomic_write "$OUT" "$(printf '%s\n' "$LINE")" || exit 1
atomic_write "$BASE/opt-meta" "$(printf 'tunnel=%s\nopt=%s\nupdated=%s\n' "$TUNNEL" "$OPT" "$(date '+%Y-%m-%d %H:%M:%S')")" || true

echo "$LINE"
OEOF

/usr/local/lib/easynode/opt-node >/dev/null 2>&1 || true

if [ "$INIT" = "openrc" ]; then
write_managed /usr/local/lib/easynode/opt-node-loop 700 <<'LEOF'
#!/bin/sh
while true; do
    /usr/local/lib/easynode/opt-node >/dev/null 2>&1 || true
    sleep 300
done
LEOF

write_managed /etc/init.d/easynode-opt-node 755 <<'EOF'
#!/sbin/openrc-run
name="easynode-opt-node"
description="EasyNode Optimized Node Sync"
supervisor="supervise-daemon"
command="/usr/local/lib/easynode/opt-node-loop"
pidfile="/run/easynode-opt-node.pid"
EOF

    if rc-update add easynode-opt-node default >/dev/null 2>&1 && rc-service easynode-opt-node restart >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓ 优选同步 (opt-node): OpenRC 每 5 分钟${RESET}"
    else
        echo -e "  ${YELLOW}⚠️ 优选节点同步服务启动失败${RESET}"
    fi
else
write_managed /etc/systemd/system/easynode-opt-node.service 644 <<'EOF'
[Unit]
Description=EasyNode Optimized Node Sync
After=easynode-cloudflared.service

[Service]
Type=oneshot
ExecStart=/usr/local/lib/easynode/opt-node
EOF

write_managed /etc/systemd/system/easynode-opt-node.timer 644 <<'EOF'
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

install_uninstaller(){
# 卸载使用随安装保存的版本，不能临时从远端拉取其他版本的删除逻辑。
{
    printf '%s\n' '#!/bin/bash' 'set -eo pipefail' 'RED= RESET='
    declare -p BASE_DIR BIN_DIR OWNER LOCK_FILE
    declare -f check_root detect_init flock_wait acquire_global_lock release_global_lock ownership_error load_owner \
        check_managed check_entrypoints check_units uninstall_step uninstall check_swap remove_swap stop_owned_units
    printf '%s\n' 'uninstall'
} | write_managed "$BIN_DIR/uninstall" 700
}

install_panel(){
write_managed /usr/local/bin/ea 755 <<'PEOF'
#!/bin/bash
# EasyNode 终端管理面板（纯 Bash，按需检查管理脚本更新）

set -u

BASE_DIR="/etc/easynode"
# 只使用终端前景色，保留用户的背景和字体设置。
PINK='' CYAN='' MUTED='' RULE='' GREEN='' YELLOW='' RED='' BOLD='' RESET=''
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]; then
    BOLD=$'\033[1m' RESET=$'\033[0m'
    case "${TERM:-}:${COLORTERM:-}" in
        *256color*|*:truecolor|*:24bit)
            PINK=$'\033[38;5;211m' CYAN=$'\033[38;5;117m'
            MUTED=$'\033[38;5;146m' RULE=$'\033[38;5;60m'
            GREEN=$'\033[38;5;114m' YELLOW=$'\033[38;5;221m' RED=$'\033[38;5;203m' ;;
        *)
            PINK=$'\033[35m' CYAN=$'\033[36m' MUTED=$'\033[2m' RULE=$MUTED
            GREEN=$'\033[32m' YELLOW=$'\033[33m' RED=$'\033[31m' ;;
    esac
fi
HL_DIRECT="${BOLD}${GREEN}" HL_OPT="${BOLD}${CYAN}" HL_RESET=$RESET

panel_start(){
    local rows cols=''
    if [ -t 1 ]; then
        read -r rows cols < <(stty size 2>/dev/null </dev/tty) || cols=''
        [ "${TERM:-}" != dumb ] && clear 2>/dev/null || true
    fi
    [[ $cols =~ ^[1-9][0-9]*$ ]] || cols=${COLUMNS:-80}
    [[ $cols =~ ^[1-9][0-9]*$ ]] || cols=80
    PANEL_W=$((cols - 4))
    (( PANEL_W > 68 )) && PANEL_W=68
    (( PANEL_W < 1 )) && PANEL_W=1
    WIDE=0
    (( PANEL_W >= 56 )) && WIDE=1
    COL=$((PANEL_W / 2 + 1))
    printf '\n'
}

rule(){
    local line
    printf -v line '%*s' "$PANEL_W" ''
    printf '  %s%s%s\n' "$RULE" "${line// /─}" "$RESET"
}

# 左栏只放固定宽度的内容，地址等可变长度字段独占一行。
pair(){
    if (( WIDE )); then
        printf '  %s%*s%s\n' "$1" "$((COL - $2))" '' "$3"
    else
        printf '  %s\n  %s\n' "$1" "$3"
    fi
}

page_title(){
    panel_start
    printf '  %s%sEasyNode%s  %s/%s  %s%s%s\n' "$BOLD" "$PINK" "$RESET" "$MUTED" "$RESET" "${2:-$BOLD}" "$1" "$RESET"
    rule
    printf '\n'
}

menu_prompt(){
    printf '\n  %s❯%s 输入编号  %s回车选 %s · 0 %s%s  ' "$CYAN" "$RESET" "$MUTED" "$1" "$2" "$RESET"
}

detect_init_mode(){
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        echo "systemd"
    elif { [ -d /run/openrc ] || [ -f /sbin/openrc-run ]; } && command -v rc-service >/dev/null 2>&1; then
        echo "openrc"
    else
        echo "none"
    fi
}

is_guard_ok(){
    local name="$1" mode="$2" res=""
    if [ "$mode" = "systemd" ]; then
        is_unit_active "easynode-${name}.timer" "systemd" || return 1
        res=$(systemctl show -p Result --value "easynode-${name}.service" 2>/dev/null || true)
        case "$res" in
            ""|success) return 0 ;;
            *) return 1 ;;
        esac
    elif [ "$mode" = "openrc" ]; then
        is_unit_active "easynode-${name}" "openrc"
    else
        return 1
    fi
}

ts_age_sec(){
    local ts_str="$1" ts_clean ts now diff
    [ -n "$ts_str" ] || { echo -1; return; }
    ts_clean=$(printf '%s' "$ts_str" | sed 's/[+-][0-9]\{4\}$//')
    ts=$(date -d "$ts_clean" +%s 2>/dev/null || true)
    [ -n "$ts" ] || { echo -1; return; }
    now=$(date +%s)
    diff=$((now - ts))
    [ "$diff" -lt 0 ] && diff=0
    echo "$diff"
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

    # 读取健康状态（优先使用跨平台 epoch 秒，兼容 Alpine busybox；超过 5 分钟视为过期）
    local h_status h_checked h_epoch h_cf_rst h_rel h_dom cur_dom h_age=-1 h_stale=0 now_ep
    h_status=$(json_val "$BASE_DIR/health.json" "status")
    h_checked=$(json_val "$BASE_DIR/health.json" "checked")
    h_epoch=$(json_val "$BASE_DIR/health.json" "checked_epoch")
    h_dom=$(json_val "$BASE_DIR/health.json" "domain")
    h_cf_rst=$(json_val "$BASE_DIR/health.json" "cloudflared_restarts")
    [ -n "$h_cf_rst" ] || h_cf_rst=0
    cur_dom=$(tr -d ' \t\r\n' 2>/dev/null < "$BASE_DIR/tunnel.domain" || true)
    if [ -n "$cur_dom" ] && [ -n "$h_dom" ] && [ "$h_dom" != "$cur_dom" ]; then
        h_status=""
    fi
    if [[ $h_epoch =~ ^[0-9]+$ ]]; then
        now_ep=$(date +%s)
        h_age=$((now_ep - h_epoch))
        [ "$h_age" -lt 0 ] && h_age=0
        if [ "$h_age" -lt 60 ]; then h_rel="${h_age} 秒前"
        elif [ "$h_age" -lt 3600 ]; then h_rel="$((h_age / 60)) 分钟前"
        elif [ "$h_age" -lt 86400 ]; then h_rel="$((h_age / 3600)) 小时前"
        else h_rel="$((h_age / 86400)) 天前"
        fi
    else
        h_rel=$(rel_time "$h_checked")
        h_age=$(ts_age_sec "$h_checked")
    fi
    if [ -n "$h_status" ] && [ "$h_age" -gt 300 ]; then
        h_stale=1
    fi

    # 内存占用（MB）
    local mem_total=0 mem_avail=0 mem_used=0 mem_pct=0 mem_color="$CYAN" mem_str="未知"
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
            mem_str="${mem_used} / ${mem_total} MB"
        fi
    fi

    # 优选地址
    local opt_dom="cf.090227.xyz"
    if [ -f "$BASE_DIR/opt-domain" ]; then
        opt_dom=$(tr -d ' \t\r\n' < "$BASE_DIR/opt-domain" 2>/dev/null || echo "cf.090227.xyz")
        [ -n "$opt_dom" ] || opt_dom="cf.090227.xyz"
    fi

    # 自愈守护任务数量（结合定时器存活与服务上次执行结果）
    local timer_ok=0 guard_str
    if [ "$init_mode" = "systemd" ] || [ "$init_mode" = "openrc" ]; then
        is_guard_ok "watchdog" "$init_mode" && timer_ok=$((timer_ok + 1))
        is_guard_ok "health" "$init_mode" && [ "$h_stale" -eq 0 ] && timer_ok=$((timer_ok + 1))
        is_guard_ok "opt-node" "$init_mode" && timer_ok=$((timer_ok + 1))
    fi
    case "$timer_ok" in
        3) guard_str="${GREEN}3/3 正常${RESET}" ;;
        0) guard_str="${RED}0/3 停止${RESET}" ;;
        *) guard_str="${YELLOW}${timer_ok}/3 异常${RESET}" ;;
    esac

    local dom_updated dom_rel="未知"
    if [ -f "$BASE_DIR/tunnel.meta" ]; then
        dom_updated=$(sed -n 's/^updated=//p' "$BASE_DIR/tunnel.meta" 2>/dev/null | head -n1)
        dom_rel=$(rel_time "$dom_updated")
    fi

    local state detail xray_str cf_str guard_width=20
    DEF_CHOICE=2
    if [ ! -f "$BASE_DIR/info" ]; then
        DEF_CHOICE=1
        state="${YELLOW}○ 尚未部署${RESET}"
        detail="选择 1 部署节点"
        xray_str="${MUTED}未安装${RESET}"
        cf_str=$xray_str
        guard_str="${MUTED}未启用${RESET}"
        guard_width=18
    else
        xray_str="${GREEN}运行中${RESET}"
        cf_str="${GREEN}运行中${RESET}"
        if (( !xray_ok || !cf_ok )); then
            state="${RED}● 服务异常${RESET}"
            (( xray_ok )) || xray_str="${RED}已停止${RESET}"
            (( cf_ok )) || cf_str="${RED}已停止${RESET}"
            detail="4 重启服务 · 5 查看日志"
        elif [ -z "$h_status" ]; then
            state="${YELLOW}○ 等待校验${RESET}"
            detail="等待首次链路体检"
        elif [ "$h_status" != ok ]; then
            state="${RED}● 链路异常${RESET}"
            detail="4 重启服务 · 5 查看日志"
            if [ "$h_cf_rst" -gt 0 ]; then
                detail="隧道已重启 ${h_cf_rst} 次 · 5 查日志"
            fi
        elif [ "$h_stale" -eq 1 ]; then
            state="${YELLOW}● 体检过期${RESET}"
            detail="上次体检 ${h_rel} · 5 查看守护"
        elif (( timer_ok < 3 )); then
            state="${YELLOW}● 守护异常${RESET}"
            detail="链路正常 · 5 查看守护状态"
        else
            state="${GREEN}● 运行正常${RESET}"
            detail="链路校验通过 · ${h_rel}"
        fi
    fi

    panel_start
    local heading="${BOLD}${PINK}EasyNode${RESET}    ${state}"
    if (( WIDE )); then
        pair "$heading" 22 "${MUTED}${detail}${RESET}"
    else
        printf '  %s\n' "$heading"
    fi
    pu_line "$PANEL_W" "$((WIDE * COL))"
    if (( ! WIDE )); then printf '  %s%s%s\n' "$MUTED" "$detail" "$RESET"; fi
    rule
    pair "${MUTED}Xray        ${RESET}${xray_str}" 18 "${MUTED}隧道服务    ${RESET}${cf_str}"
    pair "${MUTED}自愈守护    ${RESET}${guard_str}" "$guard_width" "${MUTED}域名变更    ${RESET}${dom_rel}"
    # Keep the host suffix visible when a long address would wrap on mobile.
    if (( PANEL_W >= 24 && ${#opt_dom} > PANEL_W - 12 )); then
        opt_dom="${opt_dom:0:$((PANEL_W - 21))}…${opt_dom: -8}"
    fi
    printf '  %s优选地址    %s%s\n' "$MUTED" "$RESET" "$opt_dom"
    printf '  %s内存占用    %s' "$MUTED" "$RESET"
    if (( mem_total > 0 )); then
        if (( WIDE )); then
            local fill rest bar_width=$((COL - 20)) cells
            cells=$(((mem_pct * bar_width + 50) / 100))
            printf -v fill '%*s' "$cells" ''
            printf -v rest '%*s' "$((bar_width - cells))" ''
            printf '%s%s%s%s%s  ' "$mem_color" "${fill// /━}" "$RULE" "${rest// /─}" "$RESET"
            printf '%s%3d%%%s  ' "$mem_color" "$mem_pct" "$RESET"
        else
            printf '%s%d%%%s  ' "$mem_color" "$mem_pct" "$RESET"
        fi
    fi
    printf '%s\n' "$mem_str"
    rule
    printf '\n'
    local k1="${CYAN}[1]${RESET}" k2="${CYAN}[2]${RESET}"
    if (( DEF_CHOICE == 1 )); then
        k1="${BOLD}${PINK}[1]${RESET}"
    else
        k2="${BOLD}${PINK}[2]${RESET}"
    fi
    local one="$k1  部署 / 更新节点" two="$k2  查看 / 复制链接" three="${CYAN}[3]${RESET}  切换优选地址"
    local four="${CYAN}[4]${RESET}  重启 Xray / 隧道" five="${CYAN}[5]${RESET}  自愈记录与日志" six="${RED}[6]${RESET}  卸载清理"
    if (( WIDE )); then
        pair "${BOLD}节点管理${RESET}" 8 "${BOLD}服务维护${RESET}"
        printf '\n'
        pair "$one" 20 "$four"
        pair "$two" 20 "$five"
        pair "$three" 17 "$six"
    else
        printf '  %s\n' "$one" "$two" "$three" "$four" "$five" "$six"
    fi
}

pause_back(){
    echo
    printf '  %s❯%s 按回车返回  ' "$CYAN" "$RESET"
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
    local tunnel_dom opt_dom direct_link opt_link sub qr_choice

    while true; do
        tunnel_dom=$(tr -d ' \t\r\n' 2>/dev/null < "$BASE_DIR/tunnel.domain" || true)
        [ -n "$tunnel_dom" ] || tunnel_dom="未知"
        opt_dom=$(tr -d ' \t\r\n' 2>/dev/null < "$BASE_DIR/opt-domain" || echo "cf.090227.xyz")
        [ -n "$opt_dom" ] || opt_dom="cf.090227.xyz"
        direct_link=$(cat "$BASE_DIR/node.txt" 2>/dev/null || true)
        opt_link=$(cat "$BASE_DIR/node-opt.txt" 2>/dev/null || true)

        page_title '节点链接'
        printf '  %s[1]%s  复制直连链接\n       %s%s%s\n\n' "$PINK" "$RESET" "$MUTED" "$tunnel_dom" "$RESET"
        printf '  %s[2]%s  复制优选链接\n       %s%s%s\n\n' "$CYAN" "$RESET" "$MUTED" "$opt_dom" "$RESET"
        printf '  %s[3]%s  显示二维码\n       %s手机扫码导入%s\n' "$CYAN" "$RESET" "$MUTED" "$RESET"
        menu_prompt 1 返回
        read -r sub || exit 0
        sub=${sub:-1}
        case "$sub" in
            0) return 0 ;;
            1)
                direct_link=$(cat "$BASE_DIR/node.txt" 2>/dev/null || true)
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
                opt_link=$(cat "$BASE_DIR/node-opt.txt" 2>/dev/null || true)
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
                direct_link=$(cat "$BASE_DIR/node.txt" 2>/dev/null || true)
                opt_link=$(cat "$BASE_DIR/node-opt.txt" 2>/dev/null || true)
                echo
                case "$qr_choice" in
                    1)
                        if [ -n "$direct_link" ]; then
                            qrencode -t ANSIUTF8 "$direct_link"
                        else
                            echo -e "  ${RED}直连节点链接为空${RESET}"
                        fi
                        ;;
                    2)
                        if [ -n "$opt_link" ]; then
                            qrencode -t ANSIUTF8 "$opt_link"
                        else
                            echo -e "  ${RED}优选节点链接为空，请先部署或刷新优选节点${RESET}"
                        fi
                        ;;
                    *)
                        echo -e "  ${YELLOW}无效选择，请输入 1 或 2${RESET}"
                        ;;
                esac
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
    local cur_opt new_opt err_msg
    cur_opt=$(tr -d ' \t\r\n' 2>/dev/null < "$BASE_DIR/opt-domain" || echo "cf.090227.xyz")
    [ -n "$cur_opt" ] || cur_opt="cf.090227.xyz"
    page_title '切换优选地址'
    printf '  %s当前地址  %s%s\n\n' "$MUTED" "$RESET" "$cur_opt"
    printf '  %s❯%s 新域名或 IP  %s回车返回%s  ' "$CYAN" "$RESET" "$MUTED" "$RESET"
    read -r new_opt || exit 0
    new_opt=$(printf '%s' "$new_opt" | tr -d ' \t\r\n')
    [ -n "$new_opt" ] || return 0

    if [ ! -x /usr/local/lib/easynode/opt-node ]; then
        echo -e "  ${RED}未找到 /usr/local/lib/easynode/opt-node${RESET}"
        pause_back
        return 1
    fi

    if err_msg=$(/usr/local/lib/easynode/opt-node "$new_opt" 2>&1 >/dev/null); then
        echo -e "  ${GREEN}✓ 已切换优选地址为 ${new_opt}，node-opt.txt 已更新${RESET}"
    else
        echo -e "  ${RED}✗ 切换失败：${err_msg:-请检查输入地址与节点配置}${RESET}"
    fi
    pause_back
}

page_restart_services(){
    local init_mode restart_at old_dom new_dom="" cand="" cursor="" new_inv="" i
    local uuid="" ws_path="" node_line xray_rc=0 cf_rc=0 tmp
    init_mode=$(detect_init_mode)

    page_title '重启 Xray / 隧道'
    if [ "$init_mode" = "none" ]; then
        echo -e "  ${RED}未检测到 systemd 或 OpenRC${RESET}"
        pause_back
        return 1
    fi

    echo "  正在重启服务并等待新隧道域名..."

    # 在子作用域持锁执行重启与状态文件更新，pause_back 前释放锁
    (
        local lf="/run/easynode.lock" waited=0
        [ -w "$(dirname "$lf")" ] || lf="$BASE_DIR/.lock"
        if command -v flock >/dev/null 2>&1; then
            exec 9>>"$lf"
            chmod 600 "$lf" 2>/dev/null || true
            waited=0
            while ! flock -n 9; do
                [ "$waited" -ge 15 ] && break
                sleep 1
                waited=$((waited + 1))
            done
            if ! flock -n 9; then
                echo -e "  ${RED}✗ 另一个 EasyNode 操作正在进行，请稍后重试${RESET}"
                exit 1
            fi
        fi

        old_dom=$(tr -d ' \t\r\n' 2>/dev/null < "$BASE_DIR/tunnel.domain" || true)
        restart_at=$(date +"%Y-%m-%d %H:%M:%S")

        if [ "$init_mode" = "systemd" ]; then
            if command -v journalctl >/dev/null 2>&1; then
                cursor=$(journalctl -u easynode-cloudflared -n 1 --show-cursor --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n1 || true)
            fi
            systemctl restart easynode-xray >/dev/null 2>&1 || xray_rc=$?
            systemctl restart easynode-cloudflared >/dev/null 2>&1 || cf_rc=$?
            if [ "$cf_rc" -eq 0 ]; then
                new_inv=$(systemctl show -p InvocationID --value easynode-cloudflared.service 2>/dev/null || true)
            fi
        elif [ "$init_mode" = "openrc" ]; then
            rc-service easynode-xray restart >/dev/null 2>&1 || xray_rc=$?
            [ -f /etc/easynode/cloudflared.log ] && : > /etc/easynode/cloudflared.log 2>/dev/null || true
            rc-service easynode-cloudflared restart >/dev/null 2>&1 || cf_rc=$?
        fi

        if [ "$xray_rc" -ne 0 ]; then
            echo -e "  ${RED}✗ Xray 服务重启失败（退出码 ${xray_rc}）${RESET}"
        else
            echo -e "  ${GREEN}✓ Xray 服务已重启${RESET}"
        fi
        if [ "$cf_rc" -ne 0 ]; then
            echo -e "  ${RED}✗ 隧道服务重启失败（退出码 ${cf_rc}）${RESET}"
            exit 1
        fi

        local scoped=0
        for i in 1 2 3 4 5 6; do
            sleep 3
            cand=""
            scoped=0
            if [ "$init_mode" = "systemd" ] && command -v journalctl >/dev/null 2>&1; then
                if [ -n "$new_inv" ]; then
                    scoped=1
                    cand=$(journalctl _SYSTEMD_INVOCATION_ID="$new_inv" --no-pager 2>/dev/null \
                        | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
                elif [ -n "$cursor" ]; then
                    scoped=1
                    cand=$(journalctl -u easynode-cloudflared --after-cursor="$cursor" --no-pager 2>/dev/null \
                        | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
                else
                    cand=$(journalctl -u easynode-cloudflared --since "$restart_at" -n 200 --no-pager 2>/dev/null \
                        | grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' | tail -n1 || true)
                fi
            elif [ -f /etc/easynode/cloudflared.log ]; then
                scoped=1
                cand=$(grep -oE 'https://[-a-zA-Z0-9]+\.trycloudflare\.com' /etc/easynode/cloudflared.log 2>/dev/null | tail -n1 || true)
            fi
            cand=${cand#https://}
            if [ -n "$cand" ]; then
                if [ -z "$old_dom" ] || [ "$cand" != "$old_dom" ] || [ "$scoped" -eq 1 ]; then
                    new_dom="$cand"
                    break
                fi
            fi
        done

        if [ -n "$new_dom" ] && [ -f "$BASE_DIR/info" ]; then
            # shellcheck disable=SC1090
            . "$BASE_DIR/info"
            uuid="${UUID:-}"
            ws_path="${WS_PATH:-}"
            if [ -n "$uuid" ] && [ -n "$ws_path" ]; then
                umask 077
                tmp=$(mktemp "$BASE_DIR/tunnel.domain.XXXXXX")
                printf '%s\n' "$new_dom" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$BASE_DIR/tunnel.domain" || rm -f "$tmp"
                tmp=$(mktemp "$BASE_DIR/tunnel.meta.XXXXXX")
                printf 'domain=%s\nupdated=%s\n' "$new_dom" "$(date '+%Y-%m-%d %H:%M:%S')" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$BASE_DIR/tunnel.meta" || rm -f "$tmp"
                node_line="vless://${uuid}@${new_dom}:443?encryption=none&security=tls&type=ws&host=${new_dom}&path=%2F${ws_path}#easynode"
                tmp=$(mktemp "$BASE_DIR/node.txt.XXXXXX")
                printf '%s\n' "$node_line" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$BASE_DIR/node.txt" || rm -f "$tmp"
                rm -f "$BASE_DIR/health.json" "$BASE_DIR/health.state"
                [ -x /usr/local/lib/easynode/opt-node ] && /usr/local/lib/easynode/opt-node >/dev/null 2>&1 || true
                if [ "$xray_rc" -eq 0 ]; then
                    echo -e "  ${GREEN}✓ 隧道已重启，节点链接已同步新域名: ${new_dom}${RESET}"
                else
                    echo -e "  ${YELLOW}! 隧道新域名已同步: ${new_dom}（但 Xray 重启失败，请检查日志）${RESET}"
                fi
            else
                echo -e "  ${RED}✗ 配置文件 $BASE_DIR/info 不完整，未能同步节点链接${RESET}"
            fi
        else
            echo -e "  ${YELLOW}! 隧道服务已重启，但尚未确认新域名（稍后将由守护自动同步）${RESET}"
        fi
    ) || true
    pause_back
}

page_logs(){
    local init_mode h_status h_checked h_action h_xr h_cf t1 t2 t3
    init_mode=$(detect_init_mode)
    page_title '自愈记录与日志'
    local h_epoch h_age=-1 h_stale=0 now_ep
    if [ -f "$BASE_DIR/health.json" ]; then
        h_status=$(json_val "$BASE_DIR/health.json" "status")
        h_checked=$(json_val "$BASE_DIR/health.json" "checked")
        h_epoch=$(json_val "$BASE_DIR/health.json" "checked_epoch")
        h_action=$(json_val "$BASE_DIR/health.json" "action")
        h_xr=$(json_val "$BASE_DIR/health.json" "xray_restarts")
        h_cf=$(json_val "$BASE_DIR/health.json" "cloudflared_restarts")
        if [[ $h_epoch =~ ^[0-9]+$ ]]; then
            now_ep=$(date +%s)
            h_age=$((now_ep - h_epoch))
        else
            h_age=$(ts_age_sec "$h_checked")
        fi
        [ "$h_age" -gt 300 ] && h_stale=1
        printf '  %s最近体检  %s%s%s\n' "$MUTED" "$RESET" "${h_checked:-未知}" "$([ "$h_stale" -eq 1 ] && printf ' (已过期)' || true)"
        printf '  %s体检结果  %s%s    %s动作  %s%s\n' "$MUTED" "$RESET" "${h_status:-未知}" "$MUTED" "$RESET" "${h_action:-none}"
        printf '  %s累计重启  %sXray %s 次 · Cloudflared %s 次\n' "$MUTED" "$RESET" "${h_xr:-0}" "${h_cf:-0}"
    else
        echo "  尚无体检记录 (/etc/easynode/health.json 未生成)"
    fi

    if [ "$init_mode" = "systemd" ] || [ "$init_mode" = "openrc" ]; then
        is_guard_ok "watchdog" "$init_mode" && t1="正常" || t1="异常/停止"
        if is_guard_ok "health" "$init_mode"; then
            [ "$h_stale" -eq 1 ] && t2="体检过期" || t2="正常"
        else
            t2="异常/停止"
        fi
        is_guard_ok "opt-node" "$init_mode" && t3="正常" || t3="异常/停止"
    else
        t1="未知"; t2="未知"; t3="未知"
    fi
    printf '\n  %s守护任务%s\n' "$BOLD" "$RESET"
    printf '  %swatchdog  %s%s\n  %shealth    %s%s\n  %sopt-node  %s%s\n' "$MUTED" "$RESET" "$t1" "$MUTED" "$RESET" "$t2" "$MUTED" "$RESET" "$t3"
    printf '\n  %s最近服务日志%s\n' "$BOLD" "$RESET"
    rule
    if [ "$init_mode" = "systemd" ] && command -v journalctl >/dev/null 2>&1; then
        journalctl -u easynode-xray -u easynode-cloudflared -n 5 --no-pager 2>/dev/null | sed 's/^/  /'
    elif [ -f /etc/easynode/cloudflared.log ]; then
        tail -n 5 /etc/easynode/cloudflared.log 2>/dev/null | sed 's/^/  /'
    else
        echo "  暂无可用日志"
    fi
    pause_back
}

page_deploy(){
    local direct_link opt_link tmp_script='' tmp_ea='' deploy_url deploy_rc=0 got_sha got_script_sha ans
    page_title '部署 / 更新节点'
    tmp_script=$(mktemp "${BASE_DIR}/.deploy.XXXXXX") || {
        printf '  %s无法创建临时文件，已取消部署。%s\n' "$RED" "$RESET"
        rm -f "$tmp_script" "$tmp_ea"
        pause_back
        return 1
    }
    tmp_ea=$(mktemp "${BASE_DIR}/.deploy-ea.XXXXXX") || {
        rm -f "$tmp_script"
        printf '  %s无法创建临时文件，已取消部署。%s\n' "$RED" "$RESET"
        rm -f "$tmp_script" "$tmp_ea"
        pause_back
        return 1
    }

    if [[ $PU_ACTIVE == 1 ]]; then
        if ! pu_fetch >/dev/null 2>&1; then
            if pu_verify "$PU_DIR/stable"; then
                printf '  %s⚠️ 无法获取最新发布清单，本地缓存版本：v%s (r%s, %s)%s\n' \
                    "$YELLOW" "$PU_NEW" "$PU_NEXT" "${PU_COMMIT:0:7}" "$RESET"
                printf '  是否使用缓存版本继续部署？[y/N]  '
                read -r ans || { rm -f "$tmp_script" "$tmp_ea"; return 1; }
                case "$ans" in
                    y|Y|yes|YES) ;;
                    *)
                        printf '  已取消部署。\n'
                        rm -f "$tmp_script" "$tmp_ea"
                        pause_back
                        return 1
                        ;;
                esac
            else
                printf '  %s无法获取发布清单且无可用缓存，已取消部署。%s\n' "$RED" "$RESET"
                rm -f "$tmp_script" "$tmp_ea"
                pause_back
                return 1
            fi
        elif ! pu_verify "$PU_DIR/stable"; then
            printf '  %s发布清单校验失败，已取消部署。%s\n' "$RED" "$RESET"
            rm -f "$tmp_script" "$tmp_ea"
            pause_back
            return 1
        fi
        deploy_url="https://raw.githubusercontent.com/se-tang/$PU_PROJECT/$PU_COMMIT/easynode.sh"
        printf '  正在下载已校验版本：v%s (commit %s)...\n' "$PU_NEW" "${PU_COMMIT:0:7}"
    else
        # 非托管模式也先拉取并校验官方发布清单，避免无校验直接执行 main
        local tmp_manifest
        tmp_manifest=$(mktemp "${BASE_DIR}/.deploy-ver.XXXXXX") || { rm -f "$tmp_script" "$tmp_ea"; pause_back; return 1; }
        if ! curl -qfsSL --proto '=https' --connect-timeout 5 --max-time 10 --max-filesize 8192 \
            -o "$tmp_manifest" "$PU_URL/version" || ! pu_verify "$tmp_manifest"; then
            rm -f "$tmp_manifest"
            printf '  %s无法获取或校验官方发布清单，已取消部署。%s\n' "$RED" "$RESET"
            rm -f "$tmp_script" "$tmp_ea"
            pause_back
            return 1
        fi
        rm -f "$tmp_manifest"
        deploy_url="https://raw.githubusercontent.com/se-tang/$PU_PROJECT/$PU_COMMIT/easynode.sh"
        printf '  正在下载已校验版本：v%s (commit %s)...\n' "$PU_NEW" "${PU_COMMIT:0:7}"
    fi

    if ! curl -qfsSL --proto '=https' --connect-timeout 5 --max-time 30 --max-filesize 2097152 \
        -o "$tmp_script" "$deploy_url" ||
        ! grep -Fxq '# EasyNode ownership schema: 1' "$tmp_script" ||
        ! bash -n "$tmp_script" 2>/dev/null; then
        printf '  %s下载失败或脚本语法校验未通过，已取消部署。%s\n' "$RED" "$RESET"
        rm -f "$tmp_script" "$tmp_ea"
        pause_back
        return 1
    fi

    sed -n "/bin\/ea.*<<'PEOF'/,/^PEOF$/p" "$tmp_script" | sed '1d;$d' > "$tmp_ea"
    got_sha=$(sha256sum < "$tmp_ea" | cut -d' ' -f1)
    got_script_sha=$(sha256sum < "$tmp_script" | cut -d' ' -f1)
    if [[ ! -s $tmp_ea || $got_sha != "$PU_SOURCE" ]] ||
       { [[ -z ${PU_SCRIPT_HASH:-} ]] || [[ $got_script_sha != "$PU_SCRIPT_HASH" ]]; }; then
        printf '  %s部署脚本摘要与发布清单不符，已拒绝执行。%s\n' "$RED" "$RESET"
        rm -f "$tmp_script" "$tmp_ea"
        pause_back
        return 1
    fi
    rm -f "$tmp_ea"

    bash "$tmp_script" deploy --no-panel || deploy_rc=$?
    rm -f "$tmp_script"

    if [ "$deploy_rc" -eq 0 ] || [ "$deploy_rc" -eq 2 ]; then
        if [ "$deploy_rc" -eq 2 ]; then
            echo -e "  ${YELLOW}⚠️ 部署已完成，但端到端链路校验未通过，链接可能暂时不可用；守护任务会自动重试（详情见 /etc/easynode/install.log）${RESET}"
        fi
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
        echo -e "  ${RED}✗ 部署失败，请查看 /etc/easynode/install.log${RESET}"
    fi
    pause_back
    if [ -x /usr/local/bin/ea ] && [ -r /dev/tty ]; then
        exec /usr/local/bin/ea </dev/tty
    fi
}

page_uninstall(){
    local ans rc=0
    page_title '卸载清理' "$RED"
    printf '  仅清理本次 EasyNode 安装的资源。\n'
    if [ -f "$BASE_DIR/.swap-inode" ]; then
        printf '  %s将停用 EasyNode 专用交换文件。%s\n' "$YELLOW" "$RESET"
    fi
    printf '\n  %s❯%s 确认卸载？%s[y/N]%s  ' "$RED" "$RESET" "$MUTED" "$RESET"
    read -r ans || exit 0
    case "$ans" in
        y|Y|yes|YES)
            printf '\n'
            EASY_FROM_PANEL=1 COLUMNS=$((PANEL_W + 4)) /usr/local/lib/easynode/uninstall || rc=$?
            if [ "$rc" -eq 2 ]; then
                printf '\n  %s! 已保留非清单文件与卸载入口，请清理上述残留后重新运行卸载。%s\n' "$YELLOW" "$RESET" >&2
                pause_back
                return 0
            elif [ "$rc" -ne 0 ]; then
                printf '\n  %s✗ 卸载中断，请检查上方错误。%s\n\n' "$RED" "$RESET" >&2
                exit 1
            fi
            exit 0
            ;;
        *)
            return 0
            ;;
    esac
}

# Stable panel releases. Local preferences and manifests are data, never shell code.
PANEL_VERSION=1.5.0
PANEL_REV=0
PANEL_KEY=''
PU_PROJECT=EasyNode
PU_URL="https://raw.githubusercontent.com/se-tang/$PU_PROJECT/panel-stable"
PU_STATUS=未检查 PU_AUTO=off PU_PID='' PU_WHEN=尚未检查 PU_NEW='' PU_NOTE='' PU_NEXT=0
PU_DIR='' PU_AVAILABLE=0 PU_ACTIVE=0 PU_COLOR='' PU_ID=''

# A private, installation-specific directory keeps cache and preferences out of backups.
pu_init() {
    pu_identify || return 1
    PU_DIR="$PU_ROOT/.panel-$PU_ID"
    if [[ ! -e $PU_DIR && ! -L $PU_DIR ]]; then mkdir -m 700 "$PU_DIR" || return 1; fi
    [[ -d $PU_DIR && -O $PU_DIR && ! -L $PU_DIR && $(stat -c %a "$PU_DIR") == 700 &&
       $(readlink -f "$PU_DIR") == "$PU_DIR" ]] || return 1
    local f
    for f in "$PU_DIR"/{mode,stable}; do
        [[ ! -L $f && ( ! -e $f || ( -f $f && -O $f ) ) ]] || return 1
    done
    PU_ACTIVE=1
    PU_AUTO=off
    if [[ -f $PU_DIR/mode && $(<"$PU_DIR/mode") == on ]]; then PU_AUTO=on; fi
}

pu_mode() {
    local tmp
    [[ $PU_ACTIVE == 1 && ( $1 == on || $1 == off ) ]] || return 1
    tmp=$(mktemp "$PU_DIR/pref.XXXXXX") || return 1
    if printf '%s\n' "$1" > "$tmp" && mv -f "$tmp" "$PU_DIR/mode"; then PU_AUTO=$1
    else rm -f "$tmp"; return 1; fi
}

pu_ask() {
    local answer
    pu_title
    printf '  首次使用 · 面板更新偏好\n\n  主面板缓存 6 小时，按 U 即时检查。\n  仅更新管理脚本，不重启节点。\n\n  开启自动更新？[y/N]  '
    read -r answer || exit 0
    case $answer in y|Y|yes|YES) pu_mode on ;; *) pu_mode off ;; esac
}

# The signature covers the exact header and one UTF-8 changelog line, including LF.
pu_verify() {
    local file=$1 header project channel extra signature
    local -a lines
    [[ -f $file && ! -L $file && $(stat -c %s "$file") -le 8192 ]] || return 1
    mapfile -t lines < "$file" || return 1
    [[ ${#lines[@]} == 3 ]] || return 1
    header=${lines[0]} signature=${lines[2]}
    # Only a pinned key authorizes a release archive or remote changelog.
    # Otherwise the source must independently match the official main branch.
    if [[ -n $PANEL_KEY ]]; then
        [[ $signature =~ ^[A-Za-z0-9+/]+=*$ && ! ${lines[1]} =~ [[:cntrl:]] ]] || return 1
        openssl dgst -sha256 -verify <(printf '%s' "$PANEL_KEY" | openssl base64 -d -A) \
            -signature <(printf '%s' "$signature" | openssl base64 -d -A) \
            < <(printf '%s\n' "$header" "${lines[1]}") >/dev/null 2>&1 || return 1
    fi
    read -r project channel PU_NEW PU_NEXT PU_COMMIT PU_HASH PU_SOURCE PU_SCRIPT_HASH extra <<< "$header"
    [[ $project == "$PU_PROJECT" && $channel == stable && -z $extra &&
       $PU_NEW =~ ^[0-9]{1,4}(\.[0-9]{1,4}){1,2}$ && $PU_NEXT =~ ^[1-9][0-9]{0,11}$ &&
       $PU_COMMIT =~ ^[0-9a-f]{40}$ && $PU_HASH =~ ^[0-9a-f]{64}$ && $PU_SOURCE =~ ^[0-9a-f]{64}$ &&
       ( -z $PU_SCRIPT_HASH || $PU_SCRIPT_HASH =~ ^[0-9a-f]{64}$ ) ]] || return 1
    if [[ -z $PANEL_KEY ]]; then
        if [[ $signature == unsigned ]]; then
            [[ $PU_HASH =~ ^0{64}$ ]] || return 1
        else
            [[ $signature =~ ^[A-Za-z0-9+/]+=*$ && ! $PU_HASH =~ ^0{64}$ ]] || return 1
        fi
    fi
    PU_HEADER=$header PU_NOTE=''
    if [[ -n $PANEL_KEY ]]; then PU_NOTE=${lines[1]}; fi
}

pu_fetch() (
    local tmp floor=0
    tmp=$(mktemp "$PU_DIR/check.XXXXXX") || exit 1
    trap 'rm -f "$tmp"' EXIT
    curl -qfsSL --proto '=https' --connect-timeout 3 --max-time 3 --max-filesize 8192 \
        -o "$tmp" "$PU_URL/version" || exit 1
    # Reject a replay of an older revision, even after the cache expires.
    if pu_verify "$PU_DIR/stable"; then floor=$PU_NEXT; fi
    pu_verify "$tmp" || exit 2
    (( PU_NEXT >= floor )) || exit 3
    touch "$tmp" && mv -f "$tmp" "$PU_DIR/stable"
)

pu_cached() {
    local ts age
    [[ -f $PU_DIR/stable && ! -L $PU_DIR/stable ]] || return 1
    ts=$(stat -c %Y "$PU_DIR/stable") || return 1
    age=$(( $(date +%s) - ts ))
    PU_WHEN=$(date -r "$PU_DIR/stable" '+%m-%d %H:%M' 2>/dev/null || printf '%s 分钟前' "$((age/60))")
    (( age >= 0 && age < 21600 ))
}

pu_result() {
    PU_AVAILABLE=0 PU_COLOR=$PU_WARN PU_STATUS=检查失败 PU_NEW='' PU_NOTE='' PU_NEXT=0
    case $1 in
        1) return 0 ;;
        2) PU_STATUS=校验失败; return 0 ;;
        3) PU_STATUS=发布版本过旧; return 0 ;;
    esac
    if ! pu_cached || ! pu_verify "$PU_DIR/stable"; then
        PU_STATUS=校验失败 PU_NEW='' PU_NEXT=0; return 0
    fi
    if ! pu_owned; then PU_STATUS=本地已修改; return 0; fi
    if (( PU_NEXT < PANEL_REV )) || [[ $(printf '%s\n' "$PANEL_VERSION" "$PU_NEW" | sort -V | head -1) != "$PANEL_VERSION" ]]; then
        PU_STATUS=本机版本较新
    elif (( PU_NEXT == PANEL_REV )) || { (( PANEL_REV == 0 )) && [[ $(pu_digest) == "$PU_SOURCE" ]]; }; then
        PU_STATUS=已是最新 PU_COLOR=$PU_OK
    else
        PU_AVAILABLE=1 PU_STATUS="可更新至 v$PU_NEW"
        [[ $PU_NEW != "$PANEL_VERSION" ]] || PU_STATUS="有新修订 r$PU_NEXT"
    fi
}

pu_check() {
    PU_AVAILABLE=0 PU_COLOR=$PU_WARN PU_NEW='' PU_NOTE='' PU_NEXT=0
    if (( ! PU_ACTIVE )); then PU_STATUS=非托管面板; return; fi
    if ! pu_owned; then PU_STATUS=本地已修改; return; fi
    if ! command -v curl >/dev/null || { [[ -n $PANEL_KEY ]] && ! command -v openssl >/dev/null; }; then PU_STATUS=缺少依赖; return; fi
    if pu_cached && [[ $1 != force ]] && pu_verify "$PU_DIR/stable"; then pu_result 0; return; fi
    PU_STATUS=检查中… PU_COLOR=$PU_DIM
    pu_fetch </dev/null >/dev/null 2>&1 &
    PU_PID=$!
}

pu_finish() {
    local rc=0
    [[ -n $PU_PID ]] || return 0
    wait "$PU_PID" || rc=$?
    PU_PID=''
    pu_result "$rc"
}

# Never replace scripts from a background process or while a submenu is in use.
pu_apply() (
    set -o pipefail
    [[ $PU_AVAILABLE == 1 ]] || exit 1
    local expected=$PU_HEADER stage rel digest member mode_char
    local -a extract_list=()
    exec 8< "$PU_DIR" || exit 1
    flock -n 8 || exit 3
    # 与部署/卸载/守护进程共享全局锁，避免并发修改 ea 与卸载脚本
    local glock="/run/easynode.lock"
    [ -w "$(dirname "$glock")" ] || glock="$BASE_DIR/.lock"
    exec 9>>"$glock" || exit 1
    chmod 600 "$glock" 2>/dev/null || true
    if [[ $1 == auto ]]; then
        flock -n 9 || exit 3
    else
        waited=0
        while ! flock -n 9; do
            [ "$waited" -ge 30 ] && exit 3
            sleep 1
            waited=$((waited + 1))
        done
    fi
    pu_cached && pu_verify "$PU_DIR/stable" && [[ $expected == "$PU_HEADER" ]] &&
        (( PU_NEXT > PANEL_REV )) && pu_owned || exit 1
    if [[ $1 == auto ]]; then [[ -f $PU_DIR/mode && $(<"$PU_DIR/mode") == on ]] || exit 1; fi
    stage=$(mktemp -d "$PU_DIR/stage.XXXXXX") || exit 1
    trap 'pu_clear_stage "$stage"' EXIT
    if [[ -n $PANEL_KEY ]]; then
        curl -qfsSL --proto '=https' --connect-timeout 3 --max-time 30 --max-filesize 2097152 \
            -o "$stage/bundle" "$PU_URL/$PU_COMMIT.tar.gz" || exit 1
        digest=$(sha256sum < "$stage/bundle") || exit 1
        [[ ${digest%% *} == "$PU_HASH" ]] || exit 1
        # 严格校验归档成员白名单，拒绝任何符号链接、路径穿越或白名单外文件
        local line
        while IFS= read -r line; do
            mode_char=${line:0:1}
            member=${line##* }
            member=${member#./}
            [[ $mode_char == - ]] || exit 1
            case "$member" in
                ea|uninstall) extract_list+=("$member") ;;
                *) exit 1 ;;
            esac
        done < <(tar -tvzf "$stage/bundle") || exit 1
        (( ${#extract_list[@]} > 0 )) || exit 1
        tar -xzf "$stage/bundle" -C "$stage" "${extract_list[@]}" || exit 1
    else
        pu_stage_source "$stage" || exit 1
    fi
    for rel in "${PU_FILES[@]}"; do
        [[ -f $stage/$rel && ! -L $stage/$rel ]] && bash -n "$stage/$rel" || exit 1
    done
    if [[ -z $PANEL_KEY ]]; then
        # 无签名模式同时校验全文件摘要（防止篡改面板 heredoc 之外的代码）与内嵌面板摘要
        [[ -n ${PU_SCRIPT_HASH:-} ]] || exit 5
        local full_sha
        full_sha=$(sha256sum < "$stage/bundle" | cut -d' ' -f1) || exit 1
        [[ $full_sha == "$PU_SCRIPT_HASH" ]] || exit 5
        # The manifest cannot select a URL, a commit to execute or a public key.
        [[ $(pu_digest "$stage") == "$PU_SOURCE" ]] || exit 5
        # A first signing key must come from the verified main source. Verify
        # its signature before running the probe. This scope is a subshell.
        PANEL_KEY=$(sed -n "s/^PANEL_KEY='\([^']*\)'$/\1/p" "$stage/$PU_META") || exit 1
        [[ -n $PANEL_KEY || $PU_HASH =~ ^0{64}$ ]] || exit 1
        pu_verify "$PU_DIR/stable" && [[ $expected == "$PU_HEADER" ]] || exit 1
        sed -i "s/^PANEL_REV=0$/PANEL_REV=$PU_NEXT/" "$stage/$PU_META" || exit 1
        pu_build_uninstaller "$stage/bundle" "$stage/uninstall" || exit 6
    fi
    [[ -f $stage/uninstall && ! -L $stage/uninstall ]] || exit 6
    bash -n "$stage/uninstall" || exit 6
    pu_probe "$stage/$PU_ENTRY" && pu_owned || exit 1
    if [[ $1 == auto ]]; then [[ -f $PU_DIR/mode && $(<"$PU_DIR/mode") == on ]] || exit 1; fi
    pu_verify "$PU_DIR/stable" && [[ $expected == "$PU_HEADER" ]] || exit 1
    pu_replace "$stage"
)

pu_install() {
    local rc=0
    (( PU_AVAILABLE )) || return 0
    if ! command -v flock >/dev/null; then PU_STATUS='缺少 flock'; return; fi
    if [[ -n $PANEL_KEY ]] && ! command -v tar >/dev/null; then PU_STATUS='缺少 tar'; return; fi
    printf '\n  %s正在验证并更新面板…%s\n' "$PU_ACCENT" "$PU_END"
    pu_apply "$1" 2>/dev/null || rc=$?
    case $rc in
        0) export PANEL_REOPEN="$PU_PROJECT:$PU_NEXT"; exec bash "$PU_EXE" ;;
        2) PU_STATUS=已回退至原版 ;;
        3) PU_STATUS=正在更新中 ;;
        4) PU_STATUS=回退异常请检查 ;;
        5) PU_STATUS=源码与发布版本不符 ;;
        6) PU_STATUS=卸载脚本刷新失败 ;;
        *) PU_STATUS=更新失败 ;;
    esac
    PU_COLOR=$PU_WARN
    if (( rc == 4 )); then PU_AVAILABLE=0
    elif ! pu_owned; then PU_STATUS=本地已修改 PU_AVAILABLE=0; fi
}

pu_start() {
    [[ -t 0 && -t 1 ]] || return 0
    pu_init || { PU_STATUS=非托管面板; return 0; }
    if [[ ${PANEL_REOPEN:-} == "$PU_PROJECT:$PANEL_REV" ]]; then
        unset PANEL_REOPEN
        pu_result 0
        PU_STATUS=更新完成 PU_COLOR=$PU_OK
        return 0
    fi
    pu_check normal
    if [[ -n $PANEL_KEY && ! -f $PU_DIR/mode ]]; then pu_ask || PU_AUTO=off; fi
    if [[ -z $PU_PID && $PU_AUTO == on ]]; then pu_install auto; fi
}

# Keep the version and product on the same grid. Count terminal cells before color.
pu_line() {
    local width=$1 col=${2:-0} status=$PU_STATUS label=版本管理 mark=○
    local version="面板 v$PANEL_VERSION" gap=$((6 - ${#PANEL_VERSION}))
    if (( gap < 1 )); then version="v$PANEL_VERSION"; gap=$((gap + 5)); fi
    if (( gap < 1 )); then version=面板; gap=8; fi
    if (( PU_AVAILABLE )); then label=查看更新; mark=↑
    elif [[ $status == 已是最新 || $status == 更新完成 ]]; then mark=●; fi

    # Status strings contain ASCII, full-width Chinese and a single-cell ellipsis.
    local LC_ALL=C text=${status//…/.} ascii used
    ascii=${text//[! -~]/}
    used=$((14 + ${#ascii} + (${#text} - ${#ascii}) * 2 / 3))
    if (( (col && used + 2 > col) || used + 5 > width )); then
        case $status in
            可更新至*|有新修订*) status=发现新版; used=22 ;;
        esac
    fi
    printf '  %s%s%s%*s%s%s %s%s' "$PU_DIM" "$version" "$PU_END" "$gap" '' "$PU_COLOR" "$mark" "$status" "$PU_END"
    if (( col > 0 )); then
        (( col >= used + 2 )) || col=$((used + 2))
        printf '%*s%s[U]%s %s\n' "$((col - used))" '' "$PU_ACCENT" "$PU_END" "$label"
    elif (( used + 5 <= width )); then
        printf '%*s%s[U]%s\n' "$((width - used - 3))" '' "$PU_ACCENT" "$PU_END"
    else
        printf '\n  %s[U]%s %s\n' "$PU_ACCENT" "$PU_END" "$label"
    fi
}

pu_details() {
    local mode=仅提醒 action=开启 remote=待确认 localver="v$PANEL_VERSION"
    [[ $PU_AUTO != on ]] || { mode=已开启; action=关闭; }
    [[ -z $PU_NEW ]] || remote="v$PU_NEW  r$PU_NEXT"
    (( PANEL_REV == 0 )) || localver+="  r$PANEL_REV"
    pu_title
    printf '  %s本机版本%s    %s\n  %s稳定版本%s    %s\n' "$PU_DIM" "$PU_END" "$localver" "$PU_DIM" "$PU_END" "$remote"
    printf '  %s检查结果%s    %s%s%s\n' "$PU_DIM" "$PU_END" "$PU_COLOR" "$PU_STATUS" "$PU_END"
    printf '  %s自动更新%s    %s\n  %s上次检查%s    %s\n' "$PU_DIM" "$PU_END" "$mode" "$PU_DIM" "$PU_END" "$PU_WHEN"
    pu_rule
    case $PU_STATUS in
        本地已修改) printf '  已保留本地修改，暂停更新。\n' ;;
        检查失败) printf '  无法连接发布源，继续使用本机版。\n' ;;
        已回退至原版) printf '  新版未通过启动检查，已恢复旧版。\n' ;;
        更新失败) printf '  下载或校验失败，保留原版。\n' ;;
        校验失败) printf '  发布信息或签名异常，暂停更新。\n' ;;
        源码与发布版本不符) printf '  已保留原版，请稍后按 1 复查。\n' ;;
        卸载脚本刷新失败) printf '  卸载脚本生成或刷新失败，面板可能已更新；请重新部署一次以刷新卸载脚本。\n' ;;
        缺少依赖) printf '  检查需要 curl 和 openssl。\n' ;;
        非托管面板) printf '  请通过安装脚本打开受管面板。\n' ;;
        *) [[ -z $PU_NOTE ]] || printf '  %s\n' "$PU_NOTE" ;;
    esac
    printf '  %s只更新管理脚本，不重启节点。%s\n\n' "$PU_DIM" "$PU_END"
    pu_option 1 重新检查
    if (( PU_AVAILABLE )); then pu_option 2 立即更新; fi
    if [[ $PU_ACTIVE == 1 ]]; then pu_option 3 "${action}自动更新"; fi
    pu_option 0 返回主面板
}

pu_menu_check() {
    printf '  正在检查稳定版…\n'
    # Share a live startup request. Reap a check that finished in another menu.
    if [[ -n $PU_PID ]] && ! kill -0 "$PU_PID" 2>/dev/null; then pu_finish; fi
    if [[ -z $PU_PID ]]; then pu_check force; fi
    pu_finish
}

pu_menu() {
    local reply mode
    pu_menu_check
    while true; do
        pu_details
        pu_prompt
        read -r reply || exit 0
        case $reply in
            0|'') return 0 ;;
            1) pu_menu_check ;;
            2) pu_install manual ;;
            3) [[ $PU_ACTIVE == 1 ]] || continue
               mode=on; [[ $PU_AUTO != on ]] || mode=off
               pu_mode "$mode" || PU_STATUS=设置保存失败 ;;
        esac
    done
}

# Wait only while the prompt is idle. Never consume a partial command on timeout.
pu_refresh() {
    [[ -n $PU_PID ]] || return 1
    while kill -0 "$PU_PID" 2>/dev/null; do
        if read -r -t 0; then return 1; fi
        sleep 0.1
    done
    pu_finish
    if [[ $PU_AUTO == on ]]; then pu_install auto; fi
    return 0
}

pu_probe() {
    local result
    result=$(bash "$1" --panel-probe) && [[ $result == "$PU_PROJECT $PU_NEW $PU_NEXT $PANEL_KEY" ]]
}

PU_ROOT=$BASE_DIR PU_EXE=/usr/local/bin/ea PU_ENTRY=ea PU_META=ea PU_FILES=(ea)
PU_ACCENT=$CYAN PU_DIM=$MUTED PU_WARN=$YELLOW PU_OK=$GREEN PU_END=$RESET
pu_title() { page_title 面板更新; }
pu_rule() { rule; }
pu_option() { printf '  %s[%s]%s  %s\n' "$CYAN" "$1" "$RESET" "$2"; }
pu_prompt() { printf '\n  %s❯%s 输入编号  %s回车返回%s  ' "$CYAN" "$RESET" "$MUTED" "$RESET"; }
pu_identify() {
    [[ -O $BASE_DIR && ! -L $BASE_DIR && -f $BASE_DIR/.install-id && ! -L $BASE_DIR/.install-id &&
        $(readlink -f "${BASH_SOURCE[0]}") == "$PU_EXE" ]] &&
        read -r PU_ID < "$BASE_DIR/.install-id" && [[ $PU_ID =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]
}
pu_stage_source() {
    local stage=$1
    [[ ${PU_COMMIT:-} =~ ^[0-9a-f]{40}$ ]] || return 1
    curl -qfsS --proto '=https' --connect-timeout 5 --max-time 30 --max-filesize 2097152 \
        -o "$stage/bundle" "https://raw.githubusercontent.com/se-tang/$PU_PROJECT/$PU_COMMIT/easynode.sh" || return 1
    # Extract only the panel heredoc. Never run the installer or deployment logic.
    sed -n "/bin\/ea.*<<'PEOF'/,/^PEOF$/p" "$stage/bundle" | sed '1d;$d' > "$stage/ea" && [[ -s $stage/ea ]]
}
pu_digest() {
    local file=$PU_EXE
    if [[ -n ${1:-} ]]; then file=$1/ea; fi
    sha256sum < "$file" | cut -d' ' -f1
}
pu_owned() {
    local receipt=$BASE_DIR/.sha-ea pending=$BASE_DIR/.sha-ea.pending digest
    [[ -f $PU_EXE && -O $PU_EXE && ! -L $PU_EXE &&
       $(<"$BASE_DIR/.install-id") == "$PU_ID" && $(readlink /usr/local/bin/easynode) == "$PU_EXE" ]] || return 1
    digest=$(sha256sum "$PU_EXE") || return 1
    if [[ -f $receipt && -O $receipt && ! -L $receipt && $(<"$receipt") == "$PU_ID $digest" ]]; then
        rm -f "$pending" 2>/dev/null || true
    elif [[ -f $pending && -O $pending && ! -L $pending && $(<"$pending") == "$PU_ID $digest" ]]; then
        mv -f "$pending" "$receipt" || return 1
    else
        return 1
    fi
    grep -Fxq "PANEL_REV=$PANEL_REV" "$PU_EXE"
}
# 纯文本提取卸载脚本（绝不 source 或执行下载的 easynode.sh）
pu_build_uninstaller() (
    local src=$1 dest=$2
    [[ -f $src && ! -L $src ]] || return 1
    awk '
    BEGIN {
        print "#!/bin/bash"
        print "set -eo pipefail"
        print "RED= RESET="
        split("check_root detect_init flock_wait acquire_global_lock release_global_lock ownership_error load_owner check_managed check_entrypoints check_units uninstall_step uninstall check_swap remove_swap stop_owned_units", fns, " ")
        for (i in fns) want[fns[i]] = 1
        in_fn = 0
        found = 0
    }
    !in_fn && /^(BASE_DIR|BIN_DIR|OWNER|LOCK_FILE)=/ {
        if (!seen_var[$0]++) print $0
        next
    }
    !in_fn && /^[A-Za-z_][A-Za-z0-9_]*\(\)\{/ {
        name = $0
        sub(/\(\)\{.*/, "", name)
        if (name in want) {
            in_fn = 1
            found++
            print $0
            next
        }
    }
    in_fn {
        print $0
        if ($0 == "}") in_fn = 0
        next
    }
    END {
        if (found < 15) exit 1
        print "uninstall"
    }
    ' "$src" > "$dest" && chmod 700 "$dest" && bash -n "$dest"
)
pu_clear_stage() { rm -f "$1"/{ea,uninstall,bundle,receipt,uninstall-receipt,new,new-uninstall}; rmdir "$1"; }
pu_replace() (
    local stage=$1 work digest receipt=$BASE_DIR/.sha-ea pending=$BASE_DIR/.sha-ea.pending
    local ubin=/usr/local/lib/easynode ufile=/usr/local/lib/easynode/uninstall urec=$BASE_DIR/.sha-uninstall upend=$BASE_DIR/.sha-uninstall.pending do_uninst=0
    work=$(mktemp -d "${PU_EXE}.XXXXXX") || exit 1
    trap 'rm -f "$work"/{old,new,uold,unew}; rmdir "$work"' EXIT
    install -m 755 "$stage/ea" "$work/new" && ln "$PU_EXE" "$work/old" &&
        ln "$receipt" "$stage/receipt" && pu_owned || exit 1
    [[ -f $stage/uninstall && ! -L $stage/uninstall && -d $ubin && -O $ubin && ! -L $ubin &&
       -f $ubin/.install-id && $(<"$ubin/.install-id") == "$PU_ID" ]] || exit 6
    if [[ -f $ufile && ! -L $ufile && -f $urec && ! -L $urec ]]; then
        digest=$(sha256sum "$ufile") && [[ $(<"$urec") == "$PU_ID $digest" ]] && do_uninst=1
    elif [[ ! -e $ufile && ! -L $ufile ]]; then
        do_uninst=1
    fi
    (( do_uninst )) || exit 6
    if (( do_uninst )); then
        install -m 700 "$stage/uninstall" "$work/unew" || exit 6
        if [[ -f $ufile ]]; then
            cp -p "$ufile" "$work/uold" && cp -p "$urec" "$stage/uninstall-receipt" || exit 6
        fi
        digest=$(sha256sum "$work/unew" | awk '{print $1}') || exit 6
        printf '%s %s  %s\n' "$PU_ID" "$digest" "$ufile" > "$stage/new-uninstall" &&
            sync "$work/unew" "$stage/new-uninstall" 2>/dev/null || true
        mv -f "$stage/new-uninstall" "$upend" || exit 6
    fi
    digest=$(sha256sum "$work/new" | awk '{print $1}') || exit 1
    printf '%s %s  %s\n' "$PU_ID" "$digest" "$PU_EXE" > "$stage/new" || exit 1
    sync "$work/new" "$stage/new" 2>/dev/null || true
    mv -f "$stage/new" "$pending" || exit 1
    sync "$BASE_DIR" 2>/dev/null || true
    trap '' INT TERM HUP
    mv -f "$work/new" "$PU_EXE" || { rm -f "$pending" "$upend"; exit 1; }
    sync "$(dirname "$PU_EXE")" 2>/dev/null || true
    if mv -f "$pending" "$receipt"; then sync "$BASE_DIR" 2>/dev/null || true; fi
    if pu_probe "$PU_EXE"; then
        if (( do_uninst )); then
            # sync 只是落盘提示：失败不能触发回滚，否则新面板已提交、
            # 卸载脚本却被回滚，形成半更新。判定链只看 mv 是否成功。
            local uok=1
            mv -f "$work/unew" "$ufile" || uok=0
            if (( uok )); then
                sync "$ubin" 2>/dev/null || true
                mv -f "$upend" "$urec" || uok=0
            fi
            if (( uok )); then
                sync "$BASE_DIR" 2>/dev/null || true
            else
                rm -f "$upend"
                if [[ -f $work/uold ]]; then
                    mv -f "$work/uold" "$ufile" 2>/dev/null || true
                    mv -f "$stage/uninstall-receipt" "$urec" 2>/dev/null || true
                fi
                exit 6
            fi
        fi
        exit 0
    fi
    rm -f "$pending" "$upend"
    if mv -f "$work/old" "$PU_EXE" && { [[ $stage/receipt -ef $receipt ]] || mv -f "$stage/receipt" "$receipt"; }; then exit 2; fi
    trap - EXIT
    exit 4
)

DEF_CHOICE=1
if [[ ${1:-} == --panel-probe ]]; then
    declare -F pu_start pu_menu pu_line >/dev/null || exit 1
    printf '%s %s %s %s\n' "$PU_PROJECT" "$PANEL_VERSION" "$PANEL_REV" "$PANEL_KEY"
    exit 0
fi
pu_start
while true; do
    render_main_panel
    menu_prompt "$DEF_CHOICE" 退出
    if pu_refresh; then continue; fi
    read -r choice || exit 0
    choice=${choice:-$DEF_CHOICE}
    case "$choice" in
        0) exit 0 ;;
        1) page_deploy ;;
        2) page_nodes ;;
        3) page_switch_opt ;;
        4) page_restart_services ;;
        5) page_logs ;;
        6) pu_finish; page_uninstall ;;
        u|U) pu_menu ;;
        *)
            echo -e "  ${YELLOW}请输入 0-6 或 U${RESET}"
            sleep 1
            ;;
    esac
done
PEOF
if [[ ! -L /usr/local/bin/easynode ]]; then
    ln -s /usr/local/bin/ea /usr/local/bin/easynode
fi
install_uninstaller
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
detect_init
if [ "$INIT" = "none" ]; then
    echo -e "${RED}未检测到 systemd 或 OpenRC，无法创建系统服务，退出${RESET}"
    exit 1
fi
acquire_global_lock wait 180 || exit 1
prepare_owner
check_units
exec 3>&1
if [ "$VERBOSE" -eq 0 ]; then
    : > "$INSTALL_LOG"
    exec 1>>"$INSTALL_LOG"
    trap 'rc=$?; release_global_lock; if [ "$rc" -ne 0 ]; then printf "\r\033[K" >&3; echo -e "${RED}✗ 部署中断（详情见 ${INSTALL_LOG}，或加 --verbose 重跑）${RESET}" >&3; fi' EXIT
else
    trap 'release_global_lock' EXIT
    show_logo
fi

detect_os
detect_arch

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

# 先安装守护任务、面板与卸载脚本，再等待隧道域名：即使域名获取超时，守护与面板也已就绪
step_prog "安装守护与面板..."
install_watchdog
install_health_guard
install_opt_node
install_panel

step_prog "等待隧道域名..."
get_tunnel_domain
generate_node
/usr/local/lib/easynode/opt-node >/dev/null 2>&1 || true

step_prog "校验链路..."
verify_tunnel
if [ "$VERBOSE" -eq 0 ]; then
    [ -t 3 ] && printf '\r\033[K' >&3
    trap - EXIT
    exec 1>&3 3>&-
else
    trap - EXIT
    echo
fi
release_global_lock

if [ "$VERIFY_OK" -eq 1 ]; then
    if [ "$NO_PANEL" -eq 0 ] && [ -r /dev/tty ] && [ -w /dev/tty ] && [ "$VERBOSE" -eq 0 ]; then
        exec /usr/local/bin/ea </dev/tty
    fi
    if [ "$NO_PANEL" -eq 1 ]; then
        echo -e "  ${GREEN}✓ 部署完成，链路校验通过${RESET}"
    else
        echo -e "${GREEN}部署完成。${RESET}输入 ${GREEN}ea${RESET} 打开面板。"
    fi
else
    echo -e "${YELLOW}部署完成，但链路校验未通过${RESET}"
    echo "可能原因：Cloudflare 临时隧道仍在建立中，或本机出站网络受限。"
    if [ "$INIT" = "openrc" ]; then
        echo "排查命令：rc-service easynode-xray status && rc-service easynode-cloudflared status && tail -n 20 /etc/easynode/cloudflared.log"
    else
        echo "排查命令：systemctl status easynode-xray easynode-cloudflared && journalctl -u easynode-cloudflared -n 20 --no-pager"
    fi
    return 2
fi
}


#############################################
# 一键卸载
#############################################

stop_owned_units(){
    local file unit out
    for file in "${UNITS[@]}"; do
        unit=${file##*/}
        check_managed "$file"
        if [[ $INIT == systemd ]]; then
            out=$(systemctl stop "$unit" 2>&1) || { [ -n "$out" ] && printf '%s\n' "$out" >&2; return 1; }
            case $unit in
                *.timer|easynode-xray.service|easynode-cloudflared.service)
                    out=$(systemctl disable "$unit" 2>&1) || { [ -n "$out" ] && printf '%s\n' "$out" >&2; return 1; } ;;
            esac
        else
            out=$(rc-service "$unit" stop 2>&1) || { [ -n "$out" ] && printf '%s\n' "$out" >&2; return 1; }
            if [[ -L /etc/runlevels/default/$unit ]]; then
                out=$(rc-update del "$unit" default 2>&1) || { [ -n "$out" ] && printf '%s\n' "$out" >&2; return 1; }
            fi
        fi
    done
}

check_swap(){
    local stamp="$BASE_DIR/.swap-inode"
    if [[ -e $SWAP_FILE || -L $SWAP_FILE ]]; then
        [[ -f $SWAP_FILE && ! -L $SWAP_FILE && -f $stamp && ! -L $stamp ]] &&
            [[ $(stat -c '%d:%i' "$SWAP_FILE") == "$(<"$stamp")" ]] || ownership_error "$SWAP_FILE"
        [[ -r /proc/swaps ]] || ownership_error /proc/swaps
    fi
    if [[ -f /etc/fstab ]] && awk -v p="$SWAP_FILE" -v line="$SWAP_ENTRY" '$1==p && $0!=line {changed=1} END {exit !changed}' /etc/fstab; then
        ownership_error /etc/fstab
    fi
}

remove_swap(){
    local stamp="$BASE_DIR/.swap-inode"
    check_swap
    if [[ -f $SWAP_FILE ]]; then
        if awk -v p="$SWAP_FILE" '$1==p {active=1} END {exit !active}' /proc/swaps; then
            swapoff "$SWAP_FILE"
        fi
        rm -f "$SWAP_FILE"
    fi
    if [[ -f $stamp && -f /etc/fstab ]] && grep -Fxq "$SWAP_ENTRY" /etc/fstab; then
        # SWAP_ENTRY 仅含固定字符及校验过的 UUID；只删整行精确匹配。
        sed -i "\\|^${SWAP_ENTRY}\$|d" /etc/fstab
    fi
    rm -f "$stamp"
}

uninstall_step(){
    printf '  %s[%s/4]%s  %s' "$accent" "$1" "$reset" "$2"
    if (( width >= 56 )); then
        printf '      %s%s%s' "$muted" "$3" "$reset"
    fi
    printf '\n'
}

uninstall(){
check_root
detect_init

# 从面板启动时沿用确认页宽度，不重复打印标题。
local cols=${COLUMNS:-80} width line rows
local pink='' accent='' muted='' border='' done_color='' reset=''
if [ -t 1 ] && [ "${EASY_FROM_PANEL:-}" != 1 ]; then
    read -r rows cols < <(stty size 2>/dev/null </dev/tty) || cols=${COLUMNS:-80}
fi
[[ $cols =~ ^[1-9][0-9]*$ ]] || cols=80
width=$((cols - 4))
(( width > 68 )) && width=68
(( width < 1 )) && width=1
printf -v line '%*s' "$width" ''
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]; then
    reset=$'\033[0m'
    case "${TERM:-}:${COLORTERM:-}" in
        *256color*|*:truecolor|*:24bit)
            pink=$'\033[1;38;5;211m' accent=$'\033[38;5;117m' muted=$'\033[38;5;146m'
            border=$'\033[38;5;60m' done_color=$'\033[38;5;114m' ;;
        *)  pink=$'\033[1;35m' accent=$'\033[36m' muted=$'\033[2m'
            border=$muted done_color=$'\033[32m' ;;
    esac
fi
if [ "${EASY_FROM_PANEL:-}" != 1 ]; then
    printf '\n  %sEasyNode%s  %s/%s  卸载清理\n' "$pink" "$reset" "$muted" "$reset"
    printf '  %s%s%s\n\n' "$border" "${line// /─}" "$reset"
fi

local file name leftovers=0
local -a programs=(xray cloudflared health health-loop watchdog watchdog-loop opt-node opt-node-loop)
uninstall_step 1 '核对安装标识  ' '命令入口 · 服务 · 私有程序'
acquire_global_lock wait 180 || exit 1
load_owner
check_entrypoints
check_swap
check_units
for name in "${programs[@]}" uninstall; do
    check_managed "$BIN_DIR/$name"
done

uninstall_step 2 '停止专属服务  ' '定时器 · 守护任务 · 节点'
stop_owned_units
uninstall_step 3 '检查专用交换区' '保留系统原有 Swap'
remove_swap

uninstall_step 4 '清理安装文件  ' '程序 · 配置 · 运行日志'
for file in "${UNITS[@]}"; do
    check_managed "$file"
    rm -f "$file" "$BASE_DIR/.sha-${file##*/}" "$BASE_DIR/.sha-${file##*/}.pending"
done
if [[ $INIT == systemd && ${#UNITS[@]} -gt 0 ]]; then
    systemctl daemon-reload
fi
for name in info config.json; do
    check_managed "$BASE_DIR/$name"
    rm -f "$BASE_DIR/$name" "$BASE_DIR/.sha-$name" "$BASE_DIR/.sha-$name.pending"
done
for name in node.txt node-opt.txt health.json health.state tunnel.meta tunnel.domain opt-domain opt-meta cloudflared.log install.log; do
    rm -f "$BASE_DIR/$name" "$BASE_DIR/$name.tmp"
done
rm -f "$BASE_DIR"/.deploy.* "$BASE_DIR/.lock"
if [[ -d $BASE_DIR/cloudflared-home ]]; then
    rmdir "$BASE_DIR/cloudflared-home" 2>/dev/null || leftovers=1
fi
check_entrypoints
local update_dir="$BASE_DIR/.panel-$INSTALL_ID"
if [[ -d $update_dir && ! -L $update_dir && -O $update_dir && $(stat -c %a "$update_dir") == 700 ]]; then
    rm -f "$update_dir"/{mode,stable}
    rmdir "$update_dir" 2>/dev/null || leftovers=1
fi
for name in "${programs[@]}"; do
    check_managed "$BIN_DIR/$name"
    rm -f "$BIN_DIR/$name" "$BASE_DIR/.sha-$name" "$BASE_DIR/.sha-$name.pending"
done
rm -f "$BIN_DIR/xray.zip" "$BIN_DIR/cloudflared.part" "$BIN_DIR/cloudflared.api.json" "$BIN_DIR/xray.part" "$BIN_DIR/xray.zip.dgst"

# 在删除卸载入口和安装标识之前，先检查是否存在未知残留文件；若有残留则保留卸载入口以便清理后重试
local entry base_entry
if [[ -d $BIN_DIR ]]; then
    for entry in "$BIN_DIR"/* "$BIN_DIR"/.*; do
        base_entry=${entry##*/}
        [[ -e $entry || -L $entry ]] || continue
        case "$base_entry" in
            .|..|.install-id|uninstall) ;;
            *) leftovers=1 ;;
        esac
    done
fi
for entry in "$BASE_DIR"/* "$BASE_DIR"/.*; do
    base_entry=${entry##*/}
    [[ -e $entry || -L $entry ]] || continue
    case "$base_entry" in
        .|..|.install-id|.lock|.lock.d|.sha-ea|.sha-ea.pending|.sha-uninstall|.sha-uninstall.pending) ;;
        *) leftovers=1 ;;
    esac
done

if (( leftovers )); then
    release_global_lock
    printf '\n  %s%s%s\n' "$border" "${line// /─}" "$reset"
    printf '  已保留非清单文件与卸载入口，请清理后重新运行卸载：\n  %s\n  %s\n' "$BASE_DIR" "$BIN_DIR" >&2
    return 2
fi

rm -f /usr/local/bin/easynode /usr/local/bin/ea "$BASE_DIR/.sha-ea" "$BASE_DIR/.sha-ea.pending"
check_managed "$BIN_DIR/uninstall"
rm -f "$BIN_DIR/uninstall" "$BASE_DIR/.sha-uninstall" "$BASE_DIR/.sha-uninstall.pending"
if [[ -d $BIN_DIR ]]; then
    rm -f "$BIN_DIR/.install-id"
    rmdir "$BIN_DIR" 2>/dev/null || leftovers=1
fi
rm -f "$OWNER"
if [ -n "${EASYNODE_DIR_LOCK:-}" ]; then
    # 目录锁位于 BASE_DIR 内时须先释放并移除锁目录，否则 rmdir 必然失败
    release_global_lock
    rm -f "$BASE_DIR/.lock.d/pid" 2>/dev/null || true
    rmdir "$BASE_DIR/.lock.d" 2>/dev/null || true
fi
rm -f "$BASE_DIR/.lock"
rmdir "$BASE_DIR" 2>/dev/null || leftovers=1
release_global_lock
printf '\n  %s%s%s\n' "$border" "${line// /─}" "$reset"
if (( leftovers )); then
    printf '  已保留非清单文件，请检查：\n  %s\n  %s\n' "$BASE_DIR" "$BIN_DIR" >&2
    return 2
fi
printf '  %s✓%s %sEasyNode%s 专属资源已清理。\n\n' "$done_color" "$reset" "$pink" "$reset"
}


#############################################
# 只安装/重装健康守护（仅限已有安装标识的实例）
# 用法： curl -fsSL <脚本地址> | bash -s -- health
#############################################

install_health_only(){
show_logo
check_root
detect_init
[ "$INIT" = "none" ] && { echo -e "${RED}未检测到 systemd 或 OpenRC，退出${RESET}"; exit 1; }
acquire_global_lock wait 180 || exit 1
trap 'release_global_lock' EXIT
load_owner
check_units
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
if acquire_global_lock nowait; then
    prepare_owner
    if [[ ! -f /usr/local/bin/ea ]] || ! grep -q "^PANEL_KEY='[A-Za-z0-9]" /usr/local/bin/ea; then
        install_panel >/dev/null
    fi
    release_global_lock
elif [[ ! -f /usr/local/bin/ea ]] || ! grep -q "^PANEL_KEY='[A-Za-z0-9]" /usr/local/bin/ea; then
    # 面板尚不存在/非托管且锁被占用：等待持锁操作完成后再安装
    acquire_global_lock wait 180 || exit 1
    prepare_owner
    if [[ ! -f /usr/local/bin/ea ]] || ! grep -q "^PANEL_KEY='[A-Za-z0-9]" /usr/local/bin/ea; then
        install_panel >/dev/null
    fi
    release_global_lock
fi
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

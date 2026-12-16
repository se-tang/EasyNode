#!/bin/bash
# Offline fixture: redirect all installation paths before loading any functions.
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n easynode.sh
! grep -Eq 'pkill|killall|/usr/local/bin/(xray|cloudflared)|/etc/crontabs|/swapfile|rm -rf' easynode.sh || exit 1
root=$(mktemp -d /tmp/easynode-test.XXXXXXXX)
export root
cleanup(){
    if [[ ${other:-} ]]; then kill "$other" 2>/dev/null || true; fi
    [[ $root == /tmp/easynode-test.???????? ]] && rm -rf -- "$root"
}
trap cleanup EXIT
mkdir -p "$root"/{etc/{systemd/system,init.d,runlevels/default},usr/local/bin,proc,run}
sed -e '/^case "${ACTION_ARG:-}" in/,$d' -e "s|/usr/local/|$root/usr/local/|g;s|/etc/|$root/etc/|g;s|/run/|$root/run/|g;s|/proc/swaps|$root/proc/swaps|g" easynode.sh > "$root/functions"
source "$root/functions"
[[ $BASE_DIR == "$root/etc/easynode" && $BIN_DIR == "$root/usr/local/lib/easynode" ]]
check_root(){ :; }
detect_init(){ INIT=$MODE; }
systemctl(){
    if [[ $1 == show ]]; then
        case $3 in
            LoadState) echo not-found ;;
            FragmentPath) echo "$root/etc/systemd/system/$5" ;;
            DropInPaths) echo "${override:-}" ;;
        esac
        return 0
    fi
    echo "$*" >> "$root/operations"
    [[ "$*" != "${fail:-}" ]]
}
rc-service(){ echo "$*" >> "$root/operations"; }
rc-update(){ echo "$*" >> "$root/operations"; }
swapoff(){ echo "swapoff $1" >> "$root/operations"; return 1; }
export -f systemctl rc-service rc-update swapoff
export MODE=systemd
bin=$root/usr/local/bin
export PATH="$bin:$PATH"
ARCH_NAME=amd64
curl(){
    local output=${!#}
    case $output in
        "$BIN_DIR/xray.zip") printf 'fixture\n' > "$output" ;;
        "$BIN_DIR/xray.zip.dgst") printf 'SHA256= %s\n' "$(sha256sum "$BIN_DIR/xray.zip" | awk '{print $1}')" > "$output" ;;
        "$BIN_DIR/cloudflared.part") printf '#!/bin/sh\necho cloudflared version fixture\n' > "$output" ;;
        "$BIN_DIR/cloudflared.api.json") printf '{"assets":[{"name": "cloudflared-linux-amd64","digest": "sha256:%s"}]}\n' "$(sha256sum "$BIN_DIR/cloudflared.part" | awk '{print $1}')" > "$output" ;;
        *) return 1 ;;
    esac
}
unzip(){ printf '#!/bin/sh\necho Xray fixture\n'; }
# Force the buffered fallback so a short fixture works on direct-I/O file systems.
dd(){
    [[ "$*" != *oflag=direct* ]] || return 1
    [[ $1 == "of=$BIN_DIR/xray.part" ]] || return 1
    command dd "$@"
}
cp /bin/bash "$bin/xray"
cp /bin/true "$bin/cloudflared"
mkfifo "$root/wait"
"$bin/xray" -c 'read -r -t 300' <> "$root/wait" & other=$!
kill -0 "$other"
echo keep > "$root/swapfile"
echo keep > "$root/etc/other.conf"
printf '%s\n' '/swapfile none swap sw 0 0' '# swapfile user comment' > "$root/etc/fstab"
touch "$root/proc/swaps" "$root/operations"
sha256sum "$bin/xray" "$bin/cloudflared" "$root/swapfile" "$root/etc/other.conf" "$root/etc/fstab" > "$root/expected"
preserved(){
    kill -0 "$other"
    sha256sum -c "$root/expected" >/dev/null 2>&1
    ! grep -Eq '(^| )(xray|cloudflared)(\.service)?( |$)' "$root/operations" || exit 1
}
reject(){
    local status=0
    (set -e; "$@") > "$root/reject" 2>&1 || status=$?
    [[ $status != 0 ]] || { echo "unexpected success: $*"; exit 1; }
    preserved
}

# Unmarked legacy installs and foreign entrypoints must not be adopted.
mkdir "$BASE_DIR"
touch "$BASE_DIR/info"
reject uninstall
reject prepare_owner
[[ -f $BASE_DIR/info && ! -e $OWNER ]]
rm "$BASE_DIR/info"
rmdir "$BASE_DIR"
touch "$bin/ea"
reject prepare_owner
rm "$bin/ea"
echo 'PASS: legacy and foreign files refused'

for MODE in systemd openrc; do
    export MODE
    INIT=$MODE
    prepare_owner
    check_units
    install_panel
    mkdir -m 700 "$BASE_DIR/.panel-$INSTALL_ID"
    touch "$BASE_DIR/.panel-$INSTALL_ID"/{mode,stable}
    original=$INSTALL_ID
    prepare_owner
    install_panel
    [[ $original == "$INSTALL_ID" ]]
    bash -n "$bin/ea"
    bash -n "$BIN_DIR/uninstall"
    write_managed "$BASE_DIR/info" 600 <<< $'PORT=12345\nUUID=test\nWS_PATH=demo'
    write_managed "$BASE_DIR/config.json" 600 <<< '{}'
    printf 'test.example.org\n' > "$BASE_DIR/tunnel.domain"
    printf 'test\n' > "$BASE_DIR/node.txt"
    install_xray
    install_cloudflared
    install_xray
    install_cloudflared
    [[ $XRAY_VER == fixture && $CF_VER == fixture ]]
    preserved
    create_service
    create_cloudflared_service
    install_watchdog
    install_health_guard
    install_opt_node
    check_units
    if [[ $MODE == systemd ]]; then
        [[ ${#UNITS[@]} == 8 ]]
        override=/foreign.conf reject "$BIN_DIR/uninstall"
    else
        [[ ${#UNITS[@]} == 5 ]]
    fi
    grep -Fq "$BIN_DIR/xray" "${UNITS[-2]}"
    grep -Fq "$BIN_DIR/cloudflared" "${UNITS[-1]}"
    : > "$root/operations"
    echo changed >> "$BASE_DIR/config.json"
    reject "$BIN_DIR/uninstall"
    sed -i '$d' "$BASE_DIR/config.json"
    [[ ! -s $root/operations ]]
    printf 'edited\n' >> "${UNITS[0]}"
    reject "$BIN_DIR/uninstall"
    [[ ! -s $root/operations ]]
    sed -i '$d' "${UNITS[0]}"
    mv "$BIN_DIR/xray" "$BIN_DIR/saved"
    ln -s "$bin/xray" "$BIN_DIR/xray"
    reject "$BIN_DIR/uninstall"
    rm "$BIN_DIR/xray"
    mv "$BIN_DIR/saved" "$BIN_DIR/xray"
    if [[ $MODE == systemd ]]; then
        fail='stop easynode-health.timer' reject "$BIN_DIR/uninstall"
        [[ -f $BIN_DIR/xray && -f ${UNITS[0]} ]]
    fi
    : > "$root/operations"
    touch "$SWAP_FILE"
    echo 'other-file' > "$BASE_DIR/.swap-inode"
    reject "$BIN_DIR/uninstall"
    [[ ! -s $root/operations && -f $SWAP_FILE ]]
    stat -c '%d:%i' "$SWAP_FILE" > "$BASE_DIR/.swap-inode"
    echo "$SWAP_ENTRY" >> "$root/etc/fstab"
    echo "$SWAP_FILE file 42 0 -1" > "$root/proc/swaps"
    if "$BIN_DIR/uninstall" > "$root/swap-error" 2>&1; then exit 1; fi
    [[ -f $SWAP_FILE && -f $BIN_DIR/uninstall ]]
    : > "$root/proc/swaps"
    : > "$root/operations"
    touch "$INSTALL_LOG" "$BIN_DIR/xray.part" "$BIN_DIR/cloudflared.part" "$BIN_DIR/xray.zip"
    "$BIN_DIR/uninstall"
    [[ ! -e $BASE_DIR && ! -e $BIN_DIR && ! -L $bin/easynode && ! -e $bin/ea ]]
    for f in "${UNITS[@]}"; do [[ ! -e $f ]]; done
    [[ $(head -n1 "$root/operations") == *easynode-health* ]]
    preserved
    echo "PASS: $MODE, local uninstaller, isolated programs, service failure and Swap"
done
prepare_owner
install_panel
"$bin/ea" <<< $'6\nn\n0' > "$root/cancelled"
[[ -f $OWNER && -f $bin/ea ]]
"$bin/ea" <<< $'6\ny' > "$root/confirmed"
[[ ! -e $BASE_DIR && ! -e $BIN_DIR && ! -e $bin/ea ]]
preserved
echo 'PASS: menu cancellation and offline panel-only uninstall'
prepare_owner
install_panel
echo keep > "$BASE_DIR/my-notes"
reject "$BIN_DIR/uninstall"
[[ $(<"$BASE_DIR/my-notes") == keep ]]
echo 'PASS: unknown file retained, external process still running'

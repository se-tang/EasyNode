#!/usr/bin/env bash
# Offline regression tests covering logical bugs (Issues 1-14).
set -euo pipefail
cd "$(dirname "$0")/.."

root=$(mktemp -d /tmp/easynode-logic.XXXXXXXX)
cleanup(){
    [[ $root == /tmp/easynode-logic.???????? ]] && rm -rf -- "$root"
}
trap cleanup EXIT

mkdir -p "$root"/{etc/{systemd/system,init.d,runlevels/default,ssl/certs},usr/local/bin,proc,run,mock}
touch "$root/proc/swaps" "$root/etc/fstab" "$root/etc/ssl/certs/ca-certificates.crt"

# Rewrite system paths to the temp fixture root
sed -e '/^case "${ACTION_ARG:-}" in/,$d' \
    -e "s|/usr/local/|$root/usr/local/|g;s|/etc/|$root/etc/|g;s|/run/|$root/run/|g;s|/proc/swaps|$root/proc/swaps|g" \
    easynode.sh > "$root/functions"
source "$root/functions"

check_root(){ :; }
export PATH="$root/mock:$root/usr/local/bin:$PATH"

# ------------------------------------------------------------------
# Issue 12: runtime init detection (command exists, runtime dir absent)
# ------------------------------------------------------------------
(
    printf '#!/bin/sh\nexit 0\n' > "$root/mock/systemctl"
    chmod 755 "$root/mock/systemctl"
    detect_init
    [[ $INIT == none ]]
    mkdir -p "$root/run/systemd/system"
    detect_init
    [[ $INIT == systemd ]]
    rmdir "$root/run/systemd/system"
    rm -f "$root/mock/systemctl"
)
echo "PASS: Issue 12 (runtime init detection)"

# Prepare a clean OpenRC fixture install for daemon tests
mkdir -p "$root/run/openrc"
cat > "$root/mock/rc-service" <<'EOF'
#!/bin/sh
echo "rc-service $*" >> "${OPS_LOG:-/dev/null}"
if [ "$2" = "status" ]; then exit 0; fi
exit 0
EOF
cat > "$root/mock/rc-update" <<'EOF'
#!/bin/sh
echo "rc-update $*" >> "${OPS_LOG:-/dev/null}"
exit 0
EOF
chmod 755 "$root/mock/rc-service" "$root/mock/rc-update"

export OPS_LOG="$root/ops.log"
: > "$OPS_LOG"
INIT=openrc
prepare_owner
write_managed "$BASE_DIR/info" 600 <<< $'UUID=11111111-2222-3333-4444-555555555555\nPORT=12345\nWS_PATH=abcd1234'
write_managed "$BASE_DIR/config.json" 600 <<< '{}'
install_watchdog
install_health_guard
install_opt_node
install_panel

# ------------------------------------------------------------------
# Issue 1: watchdog log rotation must not pin old domain or revert new domain
# ------------------------------------------------------------------
printf 'vless://11111111-2222-3333-4444-555555555555@old-dom.trycloudflare.com:443?encryption=none&security=tls&type=ws&host=old-dom.trycloudflare.com&path=%%2Fabcd1234#easynode\n' > "$BASE_DIR/node.txt"
printf 'old-dom.trycloudflare.com\n' > "$BASE_DIR/tunnel.domain"
# Create >5MB log with new domain at the tail
python3 -c "import sys; f=open(sys.argv[1],'wb'); f.write(b'x'*5300000); f.write(b'\nhttps://new-dom.trycloudflare.com\n'); f.close()" "$BASE_DIR/cloudflared.log"
"$BIN_DIR/watchdog"
[[ $(<"$BASE_DIR/tunnel.domain") == "new-dom.trycloudflare.com" ]]
grep -q "new-dom.trycloudflare.com" "$BASE_DIR/node.txt"
! grep -q "old-dom.trycloudflare.com" "$BASE_DIR/cloudflared.log"
# Running watchdog again must keep new-dom
"$BIN_DIR/watchdog"
[[ $(<"$BASE_DIR/tunnel.domain") == "new-dom.trycloudflare.com" ]]
echo "PASS: Issue 1 (watchdog log rotation does not pin old domain)"

# ------------------------------------------------------------------
# Issue 2: global lock prevents concurrent state mutations
# ------------------------------------------------------------------
printf 'https://locked-new.trycloudflare.com\n' > "$BASE_DIR/cloudflared.log"
(
    exec 8>>"$BASE_DIR/.lock"
    flock -x 8
    "$BIN_DIR/watchdog"
    "$BIN_DIR/opt-node" >/dev/null 2>&1 || true
    # Because lock was held, watchdog must have exited without changing tunnel.domain
    [[ $(<"$BASE_DIR/tunnel.domain") == "new-dom.trycloudflare.com" ]]
)
# Once lock released, watchdog updates normally
"$BIN_DIR/watchdog"
[[ $(<"$BASE_DIR/tunnel.domain") == "locked-new.trycloudflare.com" ]]
echo "PASS: Issue 2 (global lock excludes concurrent daemons)"

# ------------------------------------------------------------------
# Issue 3 & Issue 9: health xray gating, backoff, and consistent --resolve recheck
# ------------------------------------------------------------------
# Mock curl & sleep for fast health testing
cat > "$root/mock/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$root/mock/curl" <<'EOF'
#!/bin/sh
mode=$(cat "${CURL_MODE_FILE:-/dev/null}" 2>/dev/null || echo ok)
case "$*" in
    *127.0.0.1*)
        [ "$mode" = "xray_down" ] && { printf '000'; exit 0; }
        printf '404'; exit 0 ;;
    *--resolve*)
        [ "$mode" = "tunnel_down" ] && { printf '530'; exit 0; }
        printf '404'; exit 0 ;;
    *trycloudflare.com*)
        [ "$mode" = "dns_neg" ] && { printf '000'; exit 0; }
        [ "$mode" = "tunnel_down" ] && { printf '530'; exit 0; }
        printf '404'; exit 0 ;;
esac
printf '000'
EOF
chmod 755 "$root/mock/sleep" "$root/mock/curl"
export CURL_MODE_FILE="$root/curl.mode"

# 3a: Xray down must NOT restart cloudflared
echo "xray_down" > "$CURL_MODE_FILE"
: > "$OPS_LOG"
"$BIN_DIR/health" >/dev/null 2>&1 && exit 1 || true
grep -q "easynode-xray restart" "$OPS_LOG"
! grep -q "easynode-cloudflared restart" "$OPS_LOG"

# 3b: Tunnel down triggers restart once, then backs off on subsequent runs
echo "tunnel_down" > "$CURL_MODE_FILE"
: > "$OPS_LOG"
rm -f "$BASE_DIR/health.state"
"$BIN_DIR/health" >/dev/null 2>&1 && exit 1 || true
[[ $(grep -c "easynode-cloudflared restart" "$OPS_LOG") == 1 ]]
[[ -f $BASE_DIR/health.state ]]
# Immediate second run must back off (still only 1 restart total)
"$BIN_DIR/health" >/dev/null 2>&1 && exit 1 || true
[[ $(grep -c "easynode-cloudflared restart" "$OPS_LOG") == 1 ]]
grep -q '"action": "backoff"' "$BASE_DIR/health.json"

# 9a: DNS negative cache (--resolve returns 404, normal DNS returns 000) -> health ok & clears backoff
echo "dns_neg" > "$CURL_MODE_FILE"
printf 'https://locked-new.trycloudflare.com\n' > "$BASE_DIR/cloudflared.log"
"$BIN_DIR/health" >/dev/null 2>&1
grep -q '"status": "ok"' "$BASE_DIR/health.json"
[[ ! -f $BASE_DIR/health.state ]]
echo "PASS: Issue 3 & 9 (health xray gating, backoff, and consistent recheck)"

# ------------------------------------------------------------------
# Issue 13: opt-node input validation
# ------------------------------------------------------------------
printf 'cf.090227.xyz\n' > "$BASE_DIR/opt-domain"
for bad in 'a@b?x=1#y' '1.2.3.4:8443' '999.1.1.1' 'bad host' 'example.com/path' ''; do
    if "$BIN_DIR/opt-node" "$bad" >/dev/null 2>&1; then
        echo "FAIL: opt-node accepted invalid input: $bad" >&2
        exit 1
    fi
done
[[ $(<"$BASE_DIR/opt-domain") == "cf.090227.xyz" ]]
for good in 'cf.090227.xyz' '1.1.1.1' '2606:4700::1' '[2606:4700::1]'; do
    out=$("$BIN_DIR/opt-node" "$good")
    [[ $out == vless://* ]]
done
echo "PASS: Issue 13 (opt-node validation rejects injection/port and accepts valid hosts)"

# ------------------------------------------------------------------
# Issue 4 & 5: systemd InvocationID scoping & idempotent cloudflared reuse
# ------------------------------------------------------------------
(
    INIT=systemd
    mkdir -p "$root/run/systemd/system"
    cat > "$root/mock/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "${OPS_LOG:-/dev/null}"
if [ "$1" = "show" ] && [ "$3" = "InvocationID" ]; then
    echo "inv-new-999"
    exit 0
fi
if [ "$1" = "show" ] && [ "$3" = "LoadState" ]; then echo not-found; exit 0; fi
if [ "$1" = "is-active" ]; then exit 0; fi
exit 0
EOF
    cat > "$root/mock/journalctl" <<'EOF'
#!/bin/sh
case "$*" in
    *_SYSTEMD_INVOCATION_ID=inv-new-999*)
        echo "https://brand-new-inv.trycloudflare.com" ;;
    *)
        echo "https://stale-old-inv.trycloudflare.com" ;;
esac
EOF
    chmod 755 "$root/mock/systemctl" "$root/mock/journalctl"
    # First call creates unit and restarts -> gets InvocationID-scoped domain
    : > "$OPS_LOG"
    echo "ok" > "$CURL_MODE_FILE"
    create_cloudflared_service
    get_tunnel_domain
    [[ $DOMAIN == "brand-new-inv.trycloudflare.com" ]]
    printf '%s\n' "$DOMAIN" > "$BASE_DIR/tunnel.domain"
    # Second call with unchanged unit and healthy domain -> reuses without restart!
    : > "$OPS_LOG"
    create_cloudflared_service
    [[ $CF_REUSED == 1 ]]
    ! grep -q "systemctl restart easynode-cloudflared" "$OPS_LOG"
    get_tunnel_domain
    [[ $DOMAIN == "brand-new-inv.trycloudflare.com" ]]
    # Clean up systemd unit & receipts so openrc fixture stays clean
    rm -f "$root/etc/systemd/system/easynode-cloudflared.service" "$BASE_DIR/.sha-easynode-cloudflared.service"
    rmdir "$root/run/systemd/system"
    rm -f "$root/mock/systemctl" "$root/mock/journalctl"
)
echo "PASS: Issue 4 & 5 (InvocationID scoping and idempotent tunnel reuse)"

# ------------------------------------------------------------------
# Issue 5: watchdog recovers node.txt if initial deploy timed out before node.txt existed
# ------------------------------------------------------------------
rm -f "$BASE_DIR/node.txt" "$BASE_DIR/tunnel.domain"
printf 'https://recovered-after-timeout.trycloudflare.com\n' > "$BASE_DIR/cloudflared.log"
"$BIN_DIR/watchdog"
[[ -f $BASE_DIR/node.txt ]]
grep -q "recovered-after-timeout.trycloudflare.com" "$BASE_DIR/node.txt"
echo "PASS: Issue 5 (watchdog auto-creates node.txt after deploy timeout)"

# ------------------------------------------------------------------
# Issue 6 & 9: panel page_nodes fresh links, QR validation, stale health & guard check
# ------------------------------------------------------------------
(
    source <(sed '/^DEF_CHOICE=1$/,$d' "$root/usr/local/bin/ea")
    # 9b: Stale health.json (10 minutes ago) must not show 运行正常
    old_ts=$(date -d '10 minutes ago' '+%Y-%m-%d %H:%M:%S%z')
    cat > "$BASE_DIR/health.json" <<EOF
{
  "checked": "$old_ts",
  "status": "ok",
  "domain": "recovered-after-timeout.trycloudflare.com",
  "cloudflared_restarts": 0
}
EOF
    panel_out=$(COLUMNS=80 NO_COLOR=1 TERM=dumb render_main_panel)
    [[ $panel_out == *'体检过期'* ]]
    [[ $panel_out != *'运行正常'* ]]

    # 6a: page_nodes invalid QR choice '9' must not fall back to direct QR
    printf '#!/bin/sh\necho "QR:$*"\n' > "$root/mock/qrencode"
    chmod 755 "$root/mock/qrencode"
    qr_out=$(NO_COLOR=1 TERM=dumb page_nodes <<< $'3\n9\n\n0')
    [[ $qr_out == *'无效选择'* ]]
    [[ $qr_out != *'QR:'* ]]
    rm -f "$root/mock/qrencode"
)
echo "PASS: Issue 6 & 9 (panel stale health detection and QR choice validation)"

# ------------------------------------------------------------------
# Issue 7: crash recovery via .pending receipt & repeatable uninstall on leftovers
# ------------------------------------------------------------------
# Simulate crash between mv target and mv pending -> record
echo '{"recovered":true}' > "$BASE_DIR/config.json"
new_dig=$(sha256sum "$BASE_DIR/config.json")
printf '%s %s\n' "$INSTALL_ID" "$new_dig" > "$BASE_DIR/.sha-config.json.pending"
check_managed "$BASE_DIR/config.json"
[[ ! -e $BASE_DIR/.sha-config.json.pending ]]
[[ $(<"$BASE_DIR/.sha-config.json") == "$INSTALL_ID $new_dig" ]]

# Repeatable uninstall with leftovers
echo "user-keep" > "$BASE_DIR/my-notes"
rc=0
"$BIN_DIR/uninstall" >/dev/null 2>&1 || rc=$?
[[ $rc == 2 ]]
[[ -f $OWNER && -x $BIN_DIR/uninstall && -f $BASE_DIR/my-notes ]]
rm -f "$BASE_DIR/my-notes"
"$BIN_DIR/uninstall" >/dev/null 2>&1
[[ ! -e $BASE_DIR && ! -e $BIN_DIR ]]
echo "PASS: Issue 7 (atomic ownership crash recovery and repeatable uninstall)"

# ------------------------------------------------------------------
# Issue 8: swap self-healing (corrupted half-file & inactive swapfile)
# ------------------------------------------------------------------
(
    prepare_owner
    # Mock free (64MB RAM, 0 swap), df (2000MB free), dd, mkswap, swapon
    free(){ printf '              total\nMem:             64\nSwap:             0\n'; }
    df(){ printf 'Filesystem 1M-blocks Used Available Use%% Mounted on\n/dev/vda1 4000 2000 2000 50%% /\n'; }
    dd(){
        local out=""
        for a in "$@"; do case "$a" in of=*) out=${a#of=} ;; esac; done
        truncate -s 68000000 "$out"
    }
    mkswap(){ echo "mkswap $*" >> "$root/swap.ops"; }
    swapon(){ echo "swapon $*" >> "$root/swap.ops"; printf '%s file 65536 0 -1\n' "$1" > "$root/proc/swaps"; }

    # 8a: Pre-create corrupted 1KB swap file with valid inode stamp -> should recreate & enable
    printf 'half' > "$SWAP_FILE"
    stat -c '%d:%i' "$SWAP_FILE" > "$BASE_DIR/.swap-inode"
    : > "$root/swap.ops"
    : > "$root/proc/swaps"
    ensure_swap >/dev/null
    grep -q "swapon $SWAP_FILE" "$root/swap.ops"
    grep -q "$SWAP_FILE" "$root/proc/swaps"

    # 8b: Simulate reboot/swapoff (file exists & valid size, not in /proc/swaps) -> re-enable without dd
    : > "$root/proc/swaps"
    : > "$root/swap.ops"
    ensure_swap >/dev/null
    grep -q "swapon $SWAP_FILE" "$root/swap.ops"
    grep -q "$SWAP_FILE" "$root/proc/swaps"
    # Clean up
    : > "$root/proc/swaps"
    rm -f "$SWAP_FILE" "$BASE_DIR/.swap-inode"
    install_panel >/dev/null
    "$BIN_DIR/uninstall" >/dev/null 2>&1
)
echo "PASS: Issue 8 (swap self-healing for corrupted and inactive swap files)"

# ------------------------------------------------------------------
# Issue 11: pipefail catches corrupted xray.zip; optional qrencode failure only warns
# ------------------------------------------------------------------
(
    prepare_owner
    ARCH_NAME=amd64
    curl(){
        local out=${!#}
        printf 'corrupt' > "$out"
    }
    unzip(){ return 1; }
    dd(){ cat > /dev/null; return 0; }
    rc=0
    (install_xray) >/dev/null 2>&1 || rc=$?
    [[ $rc != 0 ]]

    # Optional qrencode failure does not fail install_dependencies
    PKG=apk
    apk(){
        case "$*" in
            *libqrencode-tools*) return 1 ;;
            *) return 0 ;;
        esac
    }
    dep_out=$(install_dependencies 2>&1)
    [[ $dep_out == *'可选依赖'*'跳过'* ]]
    install_panel >/dev/null
    "$BIN_DIR/uninstall" >/dev/null 2>&1
)
echo "PASS: Issue 11 (pipefail on unzip and optional qrencode failure)"

# ------------------------------------------------------------------
# Issue 12: OpenRC GOMEMLIMIT & small-memory tier without swap
# ------------------------------------------------------------------
(
    prepare_owner
    INIT=openrc
    write_managed "$BASE_DIR/info" 600 <<< $'UUID=11111111-2222-3333-4444-555555555555\nPORT=12345\nWS_PATH=abcd1234'
    # Test 64MB tier with 0 swap -> limits tightened below 64MB
    cat > "$root/meminfo.64" <<'EOF'
MemTotal:          60000 kB
SwapTotal:             0 kB
EOF
    # Override /proc/meminfo lookup in subshell by invoking select_mem_tier on patched function
    MEM_TEST=$(sed "s|/proc/meminfo|$root/meminfo.64|g" "$root/functions")
    (
        source <(printf '%s\n' "$MEM_TEST")
        select_mem_tier >/dev/null
        [[ $MEM_TIER == 64 ]]
        [[ $XRAY_MEM_MAX == 28M && $CF_MEM_MAX == 30M ]]
    )
    XRAY_GOMEMLIMIT=24MiB CF_GOMEMLIMIT=28MiB create_service >/dev/null
    XRAY_GOMEMLIMIT=24MiB CF_GOMEMLIMIT=28MiB create_cloudflared_service >/dev/null
    grep -q 'export GOMEMLIMIT="24MiB"' "$root/etc/init.d/easynode-xray"
    grep -q 'export GOMEMLIMIT="28MiB"' "$root/etc/init.d/easynode-cloudflared"
    install_panel >/dev/null
    "$BIN_DIR/uninstall" >/dev/null 2>&1
)
echo "PASS: Issue 12 (OpenRC GOMEMLIMIT and no-swap memory tier tightening)"

# ------------------------------------------------------------------
# Issue 10 & 14: signed panel update refreshes uninstaller; page_deploy rejects tampered script
# ------------------------------------------------------------------
(
    prepare_owner
    install_panel >/dev/null
    [[ -f $BIN_DIR/uninstall ]]
    # Verify release.sh packages both ea and uninstall
    openssl genrsa -out "$root/key.pem" 2048 2>/dev/null
    pub=$(openssl pkey -in "$root/key.pem" -pubout | openssl base64 -A)
    mkdir -p "$root/rel-repo" "$root/rel-out"
    cp -r easynode.sh scripts "$root/rel-repo/"
    sed -i "s|^PANEL_KEY=.*|PANEL_KEY='$pub'|" "$root/rel-repo/easynode.sh"
    commit=1111111111111111111111111111111111111111
    bash "$root/rel-repo/scripts/release.sh" "$root/rel-out" 5 "$commit" "test" < "$root/key.pem"
    tar -tzf "$root/rel-out/$commit.tar.gz" | grep -qx 'ea'
    tar -tzf "$root/rel-out/$commit.tar.gz" | grep -qx 'uninstall'

    # Issue 14: page_deploy rejects tampered easynode.sh
    source <(sed '/^DEF_CHOICE=1$/,$d' "$root/usr/local/bin/ea")
    PANEL_KEY="$pub"
    PU_ID="$INSTALL_ID"
    PU_DIR="$BASE_DIR/.panel-$INSTALL_ID"
    mkdir -m 700 "$PU_DIR"
    cp "$root/rel-out/version" "$PU_DIR/stable"
    PU_ACTIVE=1
    pause_back(){ :; }
    curl(){
        local out="" url=${!#}
        while (( $# )); do
            if [[ $1 == -o ]]; then out=$2; break; fi
            shift
        done
        case "$url" in
            */version) cp "$root/rel-out/version" "$out" ;;
            */easynode.sh)
                cp "$root/rel-repo/easynode.sh" "$out"
                # Tamper embedded panel inside easynode.sh
                sed -i '/^DEF_CHOICE=1$/i # TAMPERED' "$out"
                ;;
        esac
    }
    deploy_out=$(NO_COLOR=1 TERM=dumb page_deploy 2>&1) && exit 1 || true
    [[ $deploy_out == *'摘要与发布清单不符'* ]]

    "$BIN_DIR/uninstall" >/dev/null 2>&1
)
[[ ! -e easynode-opt-node ]]
grep -q 'tests/ownership.sh' .github/workflows/panel.yml
grep -q 'tests/logic.sh' .github/workflows/panel.yml
echo "PASS: Issue 10 & 14 (uninstaller in release bundle, page_deploy tamper rejection, CI coverage)"

echo "ALL LOGIC REGRESSION TESTS PASSED"

#!/usr/bin/env bash
# Offline release, install and rollback tests. No real host paths or services.
set -euo pipefail
if [[ ${1:-} != --source ]]; then bash "$0" --source; fi
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir "$root/repo" "$root/public"
openssl genrsa -out "$root/test.pem" 2048 2>/dev/null
pub=$(openssl pkey -in "$root/test.pem" -pubout | openssl base64 -A)
if [[ ${1:-} == --source ]]; then pub=''; fi
commit=0123456789012345678901234567890123456789
cp -r easynode.sh scripts "$root/repo/"
cd "$root/repo"
target=easynode.sh
sed -i -e "s|^PANEL_KEY=.*|PANEL_KEY='$pub'|" -e "s|/usr/local/bin/|$root/public/bin/|g;s|/usr/local/lib/easynode|$root/private/bin|g;s|/etc/easynode|$root/state|g" easynode.sh
mkdir -p "$root/state" "$root/public/bin" "$root/private/bin"
cat /proc/sys/kernel/random/uuid > "$root/state/.install-id"
sed -n "/bin\/ea.*<<'PEOF'/,/^PEOF$/p" easynode.sh | sed '1d;$d' > "$root/public/bin/ea"
chmod 755 "$root/public/bin/ea"
ln -s "$root/public/bin/ea" "$root/public/bin/easynode"
printf '%s %s\n' "$(<"$root/state/.install-id")" "$(sha256sum "$root/public/bin/ea")" > "$root/state/.sha-ea"
cp "$root/state/.install-id" "$root/private/bin/.install-id"
printf '#!/bin/bash\necho old-uninstall\n' > "$root/private/bin/uninstall"
chmod 700 "$root/private/bin/uninstall"
printf '%s %s\n' "$(<"$root/state/.install-id")" "$(sha256sum "$root/private/bin/uninstall")" > "$root/state/.sha-uninstall"
# Load the extracted panel functions without running the installer or menu loop.
source <(sed '/^DEF_CHOICE=1$/,$d' "$root/public/bin/ea")
pu_identify() { PU_ID=$(<"$BASE_DIR/.install-id"); }

# The two status labels must start in the same cell, even on narrow terminals.
(
    export LC_ALL=C.UTF-8
    PU_AVAILABLE=1 PU_STATUS='可更新至 v12.34.56'
    is_unit_active() { return 1; }
    render=render_main_panel
    for COLUMNS in 40 64 80; do
        for PANEL_VERSION in 2.0 1.5.0 12.34.56; do
            "$render" > "$root/layout"
            sed -E 's/\x1b\[[0-9;]*m//g' "$root/layout" > "$root/plain"
            title=$(sed -n '2p' "$root/plain")
            version=$(sed -n '3p' "$root/plain")
            [[ $title == *'○ 尚未部署'* ]]
            [[ $version == *'↑ '* && $version == *'[U]'* ]]
            # Display width via python3 (busybox wc -L counts bytes, not cells)
            width() { python3 -c 'import sys,unicodedata; print(max((sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in line) for line in sys.stdin.read().splitlines()), default=0))'; }
            [[ $(printf %s "${title%%○*}" | width) == "$(printf %s "${version%%↑*}" | width)" ]]
            (( $(width < "$root/plain") <= COLUMNS ))
        done
    done
)

# Stub curl only. Everything after the download, including signature verification, is real.
curl() {
    local output='' url=${!#}
    while (( $# )); do
        if [[ $1 == -o ]]; then output=$2; break; fi
        shift
    done
    echo "$url" >> "$root/requests"
    [[ ${offline:-0} == 0 ]] || return 28
    cp "$root/pub/${url##*/}" "$output"
}
systemctl() { echo unexpected >> "$root/events"; return 1; }
rc-service() { echo unexpected >> "$root/events"; return 1; }
release() {
    bash scripts/release.sh "$root/pub" "$1" "$commit" '改进面板显示' < "$root/test.pem"
    if [[ -z $PANEL_KEY ]]; then
        cp easynode.sh "$root/pub/easynode.sh"
    fi
}
pu_init
pu_owned
pu_ask <<< '' >/dev/null
[[ $(<"$PU_DIR/mode") == off ]]
release 11
pu_menu <<< $'3\n0' >/dev/null
[[ $PU_STATUS == 已是最新 && -z $PU_PID ]]
pu_init
[[ $PU_AUTO == on && $(stat -c %a "$PU_DIR") == 700 ]]
pu_mode off
cp "$root/pub/version" "$root/old-version"
pu_check normal
pu_finish
[[ $PU_STATUS == 已是最新 ]]
pu_check normal
[[ -z $PU_PID && $(wc -l < "$root/requests") == 1 ]]
# Entering U refreshes a valid cache once. Redrawing after a toggle does not.
touch -d "@$(( $(date +%s) - 18000 ))" "$PU_DIR/stable"
old_time=$(stat -c %Y "$PU_DIR/stable")
pu_menu <<< $'3\n3\n0' >/dev/null
[[ $(wc -l < "$root/requests") == 2 && $PU_AUTO == off ]]
[[ $(stat -c %Y "$PU_DIR/stable") -gt $old_time && $PU_WHEN == "$(date -r "$PU_DIR/stable" '+%m-%d %H:%M')" ]]
pu_check normal
[[ -z $PU_PID && $(wc -l < "$root/requests") == 2 ]]
pu_menu <<< $'1\n0' >/dev/null
[[ $(wc -l < "$root/requests") == 4 ]]
# A failed check must not renew the previous six-hour window.
touch -d "@$(( $(date +%s) - 18000 ))" "$PU_DIR/stable"
old_time=$(stat -c %Y "$PU_DIR/stable")
offline=1
pu_menu <<< 0 >/dev/null
[[ $PU_STATUS == 检查失败 && $(stat -c %Y "$PU_DIR/stable") == "$old_time" ]]
touch -d "@$(( $(date +%s) - 25200 ))" "$PU_DIR/stable"
pu_check normal
pu_finish
[[ $PU_STATUS == 检查失败 && $PU_AVAILABLE == 0 ]]
offline=0
printf '\n# changed\n' >> "$target"
sed -i '/^DEF_CHOICE=1$/i # changed panel' easynode.sh
release 12
sed -i 's/stable/beta/' "$root/pub/version"
pu_check force
pu_finish
[[ $PU_STATUS == 校验失败 && $PU_AVAILABLE == 0 ]]
release 12
# The old cache is still valid, but entering the menu must find r12.
touch "$PU_DIR/stable"
pu_check normal
[[ $PU_NEXT == 11 && -z $PU_PID ]]
pu_menu <<< 0 > "$root/fresh"
grep -q '立即更新' "$root/fresh"
[[ $PU_NEXT == 12 && $PU_AVAILABLE == 1 && $PU_STATUS == 有新修订* ]]
if [[ -z $pub ]]; then
    [[ -z $PU_NOTE && $PU_HASH =~ ^0{64}$ ]]
    # A different release with the same all-zero bundle hash cannot be installed.
    sed -i 's/ 12 / 13 /' "$PU_DIR/stable"
    if pu_apply manual; then exit 1; fi
    cp "$root/pub/version" "$PU_DIR/stable"
else
    # A signed client must never switch to unsigned source on verification failure.
    sed -i '3cunsigned' "$root/pub/version"
    pu_check force
    pu_finish
    [[ $PU_STATUS == 校验失败 && $PU_AVAILABLE == 0 ]]
    release 12
    pu_check normal
fi
cp "$root/pub/version" "$root/current"
cp "$root/old-version" "$root/pub/version"
pu_check force
pu_finish
[[ $PU_STATUS == 发布版本过旧 && $PU_AVAILABLE == 0 ]]
cp "$root/current" "$root/pub/version"
pu_check normal
pu_menu <<< $'0' >/dev/null
pu_owned
if pu_apply auto; then exit 1; fi
cp "$PU_EXE" "$root/original"
echo '# local edit' >> "$PU_EXE"
pu_check force
[[ $PU_STATUS == 本地已修改 && $PU_AVAILABLE == 0 ]]
cat "$root/original" > "$PU_EXE"
pu_check normal
pu_owned
if [[ -z $pub ]]; then
    # A valid script with different content must be rejected before its probe.
    sed -i '/^DEF_CHOICE=1$/i # not released yet' "$root/pub/easynode.sh"
    rc=0
    pu_apply manual || rc=$?
    [[ $rc == 5 ]]
else
    echo bad >> "$root/pub/$commit.tar.gz"
    if pu_apply manual; then exit 1; fi
fi
pu_owned
release 12
# Simulate a failure only at the post-install probe, after replacing every file.
(
    pu_probe() { [[ $1 != "$PU_EXE" ]]; }
    rc=0
    pu_apply manual || rc=$?
    [[ $rc == 2 ]]
)
pu_owned
cmp "$root/original" "$PU_EXE"
# Exercise the real shortcut and exec path in a pseudo-terminal, including a
# keystroke arriving while the background check is still running.
mkdir "$root/mock"
export root PATH="$root/mock:$PATH" TERM=dumb NO_COLOR=1
{ echo '#!/bin/bash'; declare -f curl; echo 'sleep 0.2; curl "$@"'; } > "$root/mock/curl"
for svc in rc-service systemctl; do
    printf '%s\n' '#!/bin/bash' '[[ $1 == is-active || $2 == status ]] || echo "$*" >> "$root/events"' 'exit 1' > "$root/mock/$svc"
done
chmod 755 "$root/mock/"*
shortcut="$root/public/bin/easynode"
touch -d "@$(( $(date +%s) - 25200 ))" "$PU_DIR/stable"
before=$(wc -l < "$root/requests")
script -qec "bash '$shortcut'" /dev/null <<< $'u\n0\n0' > "$root/menu"
grep -q '立即更新' "$root/menu"
[[ $(wc -l < "$root/requests") == $((before + 1)) ]]
# One numeric choice installs and reopens the new panel, without a y/N prompt.
script -qec "bash '$shortcut'" /dev/null <<< $'U\n2\n0' > "$root/manual"
grep -q '更新完成' "$root/manual"
[[ $(bash "$PU_EXE" --panel-probe) == "$PU_PROJECT $PANEL_VERSION 12 $pub" ]]
PANEL_REV=12
pu_owned
pu_check normal
[[ $PU_STATUS == 已是最新 && $PU_AVAILABLE == 0 ]]
pu_menu <<< $'3\n0' >/dev/null
[[ $PU_AUTO == on ]]
release 13
pu_check force
pu_finish
[[ $PU_NEXT == 13 && $PU_AVAILABLE == 1 ]]
script -qec "bash '$shortcut'" /dev/null <<< $'U\n0\n0' > "$root/screen"
[[ $(grep -c '正在验证并更新面板' "$root/screen") == 1 ]]
grep -q '更新完成' "$root/screen"
grep -q '关闭自动更新' "$root/screen"
PANEL_REV=13
pu_owned
pu_check normal
[[ $PU_STATUS == 已是最新 && $PU_AVAILABLE == 0 && ! -f $root/events ]]
[[ $(bash "$PU_EXE" --panel-probe) == "$PU_PROJECT $PANEL_VERSION 13 $pub" ]]
[[ $(<"$PU_DIR/mode") == on ]]
if [[ -z $pub ]]; then
    # First signed release: require a real signature under the key in main.
    pub=$(openssl pkey -in "$root/test.pem" -pubout | openssl base64 -A)
    sed -i "s|^PANEL_KEY=.*|PANEL_KEY='$pub'|" "$target"
    release 14
    cp "$root/pub/version" "$root/signed"
    sed -i '2cchanged' "$root/pub/version"
    pu_check force
    pu_finish
    [[ $PU_AVAILABLE == 1 && -z $PU_NOTE ]]
    if pu_apply manual; then exit 1; fi
    pu_owned
    cp "$root/signed" "$root/pub/version"
    pu_check force
    pu_finish
    pu_apply manual
    [[ $(bash "$PU_EXE" --panel-probe) == "$PU_PROJECT $PANEL_VERSION 14 $pub" ]]
fi
echo "$PU_PROJECT ${1:-signed} update tests passed"

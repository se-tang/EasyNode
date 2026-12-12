#!/usr/bin/env bash
# Offline release, install and rollback tests. No real host paths or services.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir "$root/repo" "$root/public"
openssl genrsa -out "$root/test.pem" 2048 2>/dev/null
pub=$(openssl pkey -in "$root/test.pem" -pubout | openssl base64 -A)
commit=0123456789012345678901234567890123456789
cp -r easynode.sh scripts "$root/repo/"
cd "$root/repo"
target=easynode.sh
sed -i -e "s|^PANEL_KEY=.*|PANEL_KEY='$pub'|" -e "s|/usr/local/bin/|$root/public/bin/|g;s|/etc/easynode|$root/state|g" easynode.sh
mkdir "$root/state" "$root/public/bin"
cat /proc/sys/kernel/random/uuid > "$root/state/.install-id"
sed -n "/bin\/ea.*<<'PEOF'/,/^PEOF$/p" easynode.sh | sed '1d;$d' > "$root/public/bin/ea"
chmod 755 "$root/public/bin/ea"
ln -s "$root/public/bin/ea" "$root/public/bin/easynode"
printf '%s %s\n' "$(<"$root/state/.install-id")" "$(sha256sum "$root/public/bin/ea")" > "$root/state/.sha-ea"
# Load the extracted panel functions without running the installer or menu loop.
source <(sed '/^DEF_CHOICE=1$/,$d' "$root/public/bin/ea")
pu_identify() { PU_ID=$(<"$BASE_DIR/.install-id"); }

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
release() { bash scripts/release.sh "$root/pub" "$1" "$commit" '改进面板显示' < "$root/test.pem"; }
pu_init
pu_owned
pu_ask <<< '' >/dev/null
[[ $(<"$PU_DIR/mode") == off ]]
pu_menu <<< $'3\n0' >/dev/null
pu_init
[[ $PU_AUTO == on && $(stat -c %a "$PU_DIR") == 700 ]]
pu_mode off
release 11
cp "$root/pub/version" "$root/old-version"
pu_check normal
pu_finish
[[ $PU_STATUS == 已是最新 ]]
pu_check normal
[[ -z $PU_PID && $(wc -l < "$root/requests") == 1 ]]
touch -d '7 hours ago' "$PU_DIR/stable"
offline=1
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
pu_check force
pu_finish
[[ $PU_NEXT == 12 && $PU_AVAILABLE == 1 && $PU_STATUS == 有新修订* ]]
(
    PANEL_KEY=''
    pu_check normal
    [[ $PU_STATUS == 发现新版 && $PU_AVAILABLE == 0 && -z $PU_NOTE ]]
    if pu_apply manual; then exit 1; fi
)
cp "$root/pub/version" "$root/current"
cp "$root/old-version" "$root/pub/version"
pu_check force
pu_finish
[[ $PU_STATUS == 发布版本过旧 && $PU_AVAILABLE == 0 ]]
cp "$root/current" "$root/pub/version"
pu_check normal
pu_menu <<< $'2\n\n0' >/dev/null
pu_owned
if pu_apply auto; then exit 1; fi
cp "$PU_EXE" "$root/original"
echo '# local edit' >> "$PU_EXE"
pu_check force
[[ $PU_STATUS == 本地已修改 && $PU_AVAILABLE == 0 ]]
cat "$root/original" > "$PU_EXE"
pu_check normal
pu_owned
cp "$root/pub/$commit.tar.gz" "$root/archive"
echo bad >> "$root/pub/$commit.tar.gz"
if pu_apply manual; then exit 1; fi
pu_owned
cp "$root/archive" "$root/pub/$commit.tar.gz"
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
touch -d '7 hours ago' "$PU_DIR/stable"
script -qec "bash '$shortcut'" /dev/null <<< $'u\n0\n0' > "$root/menu"
grep -q '立即更新' "$root/menu"
pu_mode on
script -qec "bash '$shortcut'" /dev/null <<< $'U\n0\n0' > "$root/screen"
[[ $(grep -c '正在验证并更新面板' "$root/screen") == 1 ]]
grep -q '更新完成' "$root/screen"
grep -q '关闭自动更新' "$root/screen"
PANEL_REV=12
pu_owned
pu_check normal
[[ $PU_STATUS == 已是最新 && $PU_AVAILABLE == 0 && ! -f $root/events ]]
[[ $(bash "$PU_EXE" --panel-probe) == "$PU_PROJECT $PANEL_VERSION 12 $pub" ]]
[[ $(<"$PU_DIR/mode") == on ]]
echo "$PU_PROJECT update tests passed"

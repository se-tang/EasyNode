#!/usr/bin/env bash
# Build in a temporary tree. The signing key is supplied on stdin, never in the archive.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:?output directory} revision=${2:?revision} commit=${3:?commit} note=${4:-管理面板更新}
[[ $revision =~ ^[1-9][0-9]{0,11}$ && $commit =~ ^[0-9a-f]{40}$ && ! $note =~ [[:cntrl:]] ]]
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/app"
project=EasyNode entry=ea meta=ea files=(ea uninstall)
sed -n "/bin\/ea.*<<'PEOF'/,/^PEOF$/p" easynode.sh | sed '1d;$d' > "$work/app/ea"
test -s "$work/app/ea"
(
    source <(sed '/^case "${ACTION_ARG:-}" in/,$d' easynode.sh) >/dev/null 2>&1
    {
        printf '%s\n' '#!/bin/bash' 'set -eo pipefail' 'RED= RESET='
        declare -p BASE_DIR BIN_DIR OWNER
        declare -f check_root detect_init acquire_global_lock release_global_lock ownership_error load_owner \
            check_managed check_entrypoints check_units uninstall_step uninstall check_swap remove_swap stop_owned_units
        printf '%s\n' 'uninstall'
    } > "$work/app/uninstall"
)
test -s "$work/app/uninstall"
source_hash=$(sha256sum < "$work/app/ea")
cd "$work/app"
version=$(sed -n 's/^PANEL_VERSION=//p' "$meta")
[[ $version =~ ^[0-9]{1,4}(\.[0-9]{1,4}){1,2}$ ]]
key=$(sed -n "s/^PANEL_KEY='\([^']*\)'$/\1/p" "$meta")
if [[ -z $key ]]; then
    # Source clients verify the official main scripts against this digest.
    printf '%s stable %s %s %s %064d %s\n\nunsigned\n' "$project" "$version" "$revision" "$commit" 0 "${source_hash%% *}" > "$out/version"
    exit 0
fi
sed -i "s/^PANEL_REV=0$/PANEL_REV=$revision/" "$meta"
for f in "${files[@]}"; do bash -n "$f"; done
[[ $(bash "$entry" --panel-probe) == "$project $version $revision $key" ]]
tar --mtime=@0 --owner=0 --group=0 --mode=755 -czf "$out/$commit.tar.gz" "${files[@]}"
hash=$(sha256sum < "$out/$commit.tar.gz")
printf '%s stable %s %s %s %s %s\n%s\n' "$project" "$version" "$revision" "$commit" "${hash%% *}" "${source_hash%% *}" "${note:0:80}" > "$work/header"
openssl dgst -sha256 -sign /dev/stdin -out "$work/sig" "$work/header"
openssl dgst -sha256 -verify <(printf '%s' "$key" | openssl base64 -d -A) -signature "$work/sig" "$work/header"
{ cat "$work/header"; openssl base64 -A -in "$work/sig"; printf '\n'; } > "$out/version"

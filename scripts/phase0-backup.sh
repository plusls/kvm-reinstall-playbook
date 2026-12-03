#!/bin/bash
# 阶段 0 后半:从远端取回存档到 backup/(远端侧全部只读)
set -euo pipefail
cd "$(dirname "$0")/.."
B=backup; mkdir -p "$B"; chmod 700 "$B"
S() { ssh -o BatchMode=yes -o ConnectTimeout=10 -p "${SSH_PORT:-22}" "${SSH_USER:-admin}@${SSH_HOST:?请设置 SSH_HOST}" "$@"; }
echo '[1/6] /etc'
S 'sudo tar -C / -cf - etc' | gzip -1 > "$B/etc.tar.gz"
echo '[2/6] boot chain'
S 'sudo tar -C / -cf - boot/syslinux.cfg boot/ldlinux.sys boot/ldlinux.c32 boot/vmlinuz boot/initrd.img' | gzip -1 > "$B/boot-chain.tar.gz"
echo '[3/6] keys and platform scripts'
# 平台注入的 helper（usr/bin 下的 setup-*、mount-* 等）名称因环境而异，不在这里枚举；需要留档时按目标环境补到 tar 的参数里
S 'cd / && sudo tar -cf - root/.ssh home/admin' | gzip -1 > "$B/keys-platform.tar.gz"
echo '[4/6] vda head 1MiB (MBR+VBR+gap)'
S 'sudo dd if=/dev/vda bs=1M count=1 status=none' | gzip -1 > "$B/vda-head-1MiB.bin.gz"
echo '[5/6] parity checklist'
S 'sudo bash -s' < scripts/parity.sh > "$B/parity.txt"
echo '[6/6] manifest'
( cd "$B" && sha256sum *.gz *.txt > MANIFEST.sha256 && ls -la )

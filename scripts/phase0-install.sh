#!/bin/bash
# 阶段 0:在远端 Ubuntu 上安装构建与彩排所需的包(不加引导、不改配置)
export DEBIAN_FRONTEND=noninteractive
echo '== before'; df -h / | tail -1; free -h | sed -n 2p
apt-get update -qq 2>&1 | tail -2
echo '== candidates'
CORE="kexec-tools squashfs-tools zstd cpio syslinux-common extlinux"
MISSING=""
add_if() { local c; c=$(apt-cache policy "$1" | awk '/Candidate/{print $2}'); if [ -n "$c" ] && [ "$c" != "(none)" ]; then CORE="$CORE $1"; else MISSING="$MISSING $1"; fi; }
add_if mmdebstrap; add_if debian-archive-keyring
for p in $CORE qemu-system-x86 qemu-utils seabios; do printf '%-26s %s\n' "$p" "$(apt-cache policy $p | awk '/Candidate/{print $2}')"; done
echo "MISSING:$MISSING"
echo "== install core: $CORE"
apt-get install -y --no-install-recommends $CORE 2>&1 | grep -E '^(Setting up|E:|The following NEW)' | tail -20
echo '== install qemu'
apt-get install -y --no-install-recommends qemu-system-x86 qemu-utils seabios 2>&1 | grep -E '^(Setting up|E:|The following NEW)' | tail -20
echo '== verify'
for b in kexec mksquashfs unsquashfs extlinux mmdebstrap debootstrap qemu-system-x86_64 qemu-img; do printf '%-22s %s\n' "$b" "$(command -v $b || echo NOT_FOUND)"; done
ls /usr/lib/syslinux/modules/bios/mbr.bin /usr/share/seabios/bios-256k.bin 2>&1
kexec --version 2>&1 | head -1; qemu-system-x86_64 --version | head -1; mmdebstrap --version 2>&1 | head -1
echo '== after'; df -h / | tail -1

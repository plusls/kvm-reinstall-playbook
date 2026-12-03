#!/bin/bash
# 阶段 1 第一步：在远端构建 sid-root（以 root 执行；所有写入都在 $BUILD 内）。
# 用法：MIRROR=https://... bash phase1-build-rootfs.sh
# 结束时无论成败都写 log/phase1-build.done（内容为退出码），供本机轮询。
set -euo pipefail
BUILD=/home/admin/reinstall
trap 'echo $? > "$BUILD/log/phase1-build.done"' EXIT
export LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive
umask 022
MIRROR="${MIRROR:?MIRROR must be set}"
mkdir -p "$BUILD"/{log,tmp/inputs,scripts}
[ -s "$BUILD/tmp/inputs/authorized_keys" ] || { echo 'inputs missing: tmp/inputs/authorized_keys'; exit 1; }

# 常用包 + 对齐新系统所必需的包；Recommends 打开，宁可多装不让开机后缺件。
# squashfs-tools 是 RAM 安装器要用的：安装器 initrd 里的 unsquashfs 从这棵树里带（scripts/phase1-build-installer.sh 的 add_bin）。
INCLUDE='linux-image-amd64,linux-headers-amd64,initramfs-tools,openssh-server,openssh-client,sudo,qemu-guest-agent,ca-certificates,curl,wget,rsync,iproute2,iputils-ping,ethtool,bind9-dnsutils,netcat-openbsd,vim,nano,tmux,less,bash-completion,htop,lsof,strace,file,tree,jq,git,unzip,zip,xz-utils,zstd,bzip2,man-db,python3,python3-venv,btrfs-progs,snapper,squashfs-tools,parted,gdisk,nftables,iptables,kexec-tools'

# 重跑时只挪走自己的产物目录，不删除，便于事后对比。
# 上一次失败时 mmdebstrap 可能把 /proc、/sys、/dev 留在树里挂着，先卸载才能挪动。
if [ -e "$BUILD/sid-root" ]; then
  for m in proc sys dev/pts dev; do
    if mountpoint -q "$BUILD/sid-root/$m"; then umount "$BUILD/sid-root/$m"; fi
  done
  mv "$BUILD/sid-root" "$BUILD/sid-root.prev.$(date +%Y%m%d-%H%M%S)"
fi

echo "mirror=$MIRROR start=$(date -u +%FT%TZ)"
mmdebstrap --variant=standard --arch=amd64 --components=main \
  --aptopt='APT::Install-Recommends "true";' \
  --aptopt='Acquire::Retries "3";' \
  --include="$INCLUDE" \
  --customize-hook="sh $BUILD/scripts/customize-hook.sh \"\$1\"" \
  sid "$BUILD/sid-root" "$MIRROR" > "$BUILD/log/mmdebstrap.log" 2>&1
echo "mmdebstrap exit 0 end=$(date -u +%FT%TZ)"

echo '--- sid-setup verify section'
sed -n '/--- verify: enabled units/,$p' "$BUILD/log/mmdebstrap.log" | tr -d '\r' | head -60
echo '--- sizes'
du -sh "$BUILD/sid-root" "$BUILD/sid-root/boot" 2>/dev/null
dpkg-query --admindir="$BUILD/sid-root/var/lib/dpkg" -W -f '.\n' 2>/dev/null | wc -l

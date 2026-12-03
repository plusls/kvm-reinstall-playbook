#!/bin/bash
# 阶段 1 第三步：把试飞机制装进已构建好的 sid-root（远端以 root 执行；写入仅限 $T、$BUILD/log 与临时目录）。
# 装的内容：切换脚本与 systemd 单元、initramfs 的 earlyflip 与 panic 救援脚本（及其 hook 和内核模块清单）、内核升级钩子；
# 然后在 chroot 里 enable 定时器并重新生成 initrd。整套机制的设计见 docs/tutorial/03-trial-switch.md。
# 彩排要给一棵换成彩排 UUID 的树装同一套东西时：TREE=... CONF=... DONE=... bash sid-trial-setup.sh
# 无论成败结束时写 log/trial-setup.done（内容为退出码），供本机轮询。
set -euo pipefail
BUILD=/home/admin/reinstall
T=${TREE:-$BUILD/sid-root}
SRC=$BUILD/scripts/sid-trial
CONF=${CONF:-$SRC/sid-trial.conf}
DONE=${DONE:-$BUILD/log/trial-setup.done}

unmount_all() {
  # 构建用的虚拟文件系统不能留在树里：之后 mksquashfs 或拷贝整棵树时会带上残留
  for m in "$T/dev" "$T/sys" "$T/proc"; do
    if mountpoint -q "$m"; then umount "$m"; fi
  done
}
trap 'rc=$?; unmount_all; echo "$rc" > "$DONE"' EXIT

[ -d "$T/etc" ] || { echo "没有 $T"; exit 1; }
OLD_UUID=$(sed -n 's/^OLD_UUID=//p' "$CONF")
[ -n "$OLD_UUID" ] || { echo "$CONF 里没有 OLD_UUID"; exit 1; }
echo "tree=$T conf=$CONF old_uuid=$OLD_UUID start=$(date -u +%FT%TZ)"

# ---------- 1. 脚本、库、配置、单元：全平铺在 /usr/local/lib/sid-trial，入口是 /usr/local/sbin 下的符号链接 ----------
LIBDIR=$T/usr/local/lib/sid-trial
install -d -m 755 "$LIBDIR" "$T/usr/local/sbin" "$T/etc/systemd/system" "$T/etc/kernel/postinst.d" \
  "$T/etc/initramfs-tools/hooks" "$T/etc/initramfs-tools/scripts/init-premount" "$T/etc/initramfs-tools/scripts/panic"
install -m 644 "$CONF" "$LIBDIR/sid-trial.conf"
install -m 644 "$SRC/sid-trial-lib.sh" "$LIBDIR/sid-trial-lib.sh"
for f in sid-trial-arm sid-trial-rollback sid-trial-commit sid-trial-sync-boot; do
  install -m 755 "$SRC/$f" "$LIBDIR/$f"
  ln -sfn "../lib/sid-trial/$f" "$T/usr/local/sbin/$f"
done
install -m 644 "$SRC/sid-trial.timer" "$SRC/sid-trial-flip.service" "$T/etc/systemd/system/"
install -m 755 "$SRC/zz-sid-boot-sync" "$T/etc/kernel/postinst.d/zz-sid-boot-sync"
# 入口所在的 /usr/local/sbin 要在 sudo 的 secure_path 里：sid 的 sudo 1.9.17 自带的 secure_path 只有 /usr/sbin:/usr/bin:/sbin:/bin（旧版 Debian 与 Ubuntu 都带 /usr/local 的两项），
# 不设回去的话，sid-trial-arm 的提示和 docs/tutorial/03-trial-switch.md里让人敲的 sudo sid-trial-commit、sudo sid-trial-rollback 会是 command not found（彩排 r3 撞到的）
secure_path_line='Defaults secure_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"'
sed -i -E 's|^Defaults[[:space:]]+secure_path=.*$|'"$secure_path_line"'|' "$T/etc/sudoers"
if ! grep -qxF "$secure_path_line" "$T/etc/sudoers"; then
  echo "$T/etc/sudoers 里没有可替换的 secure_path 行，sudo sid-trial-* 会找不到入口"; exit 1
fi

# ---------- 2. initramfs：hook、earlyflip、panic 救援、内核模块清单 ----------
# mkinitramfs 会把 /etc/initramfs-tools/scripts/<目录>/ 下的可执行文件原样拷进 initrd 的 /scripts/<目录>/
install -m 755 "$SRC/initramfs-hook" "$T/etc/initramfs-tools/hooks/zz-sid-trial"
sed "s/@OLD_UUID@/$OLD_UUID/g" "$SRC/initramfs-earlyflip" > "$T/etc/initramfs-tools/scripts/init-premount/zz-sid-trial-earlyflip"
sed "s/@OLD_UUID@/$OLD_UUID/g" "$SRC/initramfs-rescue" > "$T/etc/initramfs-tools/scripts/panic/zz-sid-trial-rescue"
chmod 755 "$T/etc/initramfs-tools/scripts/init-premount/zz-sid-trial-earlyflip" "$T/etc/initramfs-tools/scripts/panic/zz-sid-trial-rescue"
# 根盘是 virtio-blk 上的 btrfs：显式列出模块，不依赖 mkinitramfs 构建时 chroot 的 /sys 里能不能看到 vda
# ext4 也列上：earlyflip 要挂旧系统的 ext4 分区来改 syslinux.cfg，不能只靠 mount 时的自动加载
if ! grep -q '^# sid-trial modules' "$T/etc/initramfs-tools/modules" 2>/dev/null; then
  cat >> "$T/etc/initramfs-tools/modules" <<'EOF'

# sid-trial modules
virtio_pci
virtio_blk
btrfs
ext4
EOF
fi

# ---------- 3. chroot：enable 定时器，按新的 hooks 重新生成 initrd ----------
mount --bind /proc "$T/proc"
mount --bind /sys "$T/sys"
mount --bind /dev "$T/dev"
chroot "$T" /usr/bin/env -i \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  HOME=/root TERM=dumb DEBIAN_FRONTEND=noninteractive \
  /bin/bash -euc '
    systemctl enable sid-trial.timer
    update-initramfs -u -k all
  '
unmount_all

# ---------- 4. 自检：装进去的东西和 initrd 的内容都要在构建阶段暴露问题，不留到开机 ----------
VER=$(cd "$T/boot" && ls vmlinuz-*-amd64 | sort -V | tail -n 1)
VER=${VER#vmlinuz-}
INITRD=$T/boot/initrd.img-$VER
MISS=0
check() {  # check <说明> <条件命令...>
  local what=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok      $what"; else echo "MISSING $what"; MISS=1; fi
}
echo '--- verify: installed files'
ls -l "$LIBDIR" "$T/usr/local/sbin"/sid-trial-* "$T/etc/systemd/system"/sid-trial* \
  "$T/etc/initramfs-tools/hooks"/zz-* "$T/etc/initramfs-tools/scripts/init-premount"/zz-* "$T/etc/initramfs-tools/scripts/panic"/zz-* \
  "$T/etc/kernel/postinst.d"/zz-* | awk '{print $1, $NF}'
echo '--- verify: checks'
check 'timer 已 enable' test -L "$T/etc/systemd/system/timers.target.wants/sid-trial.timer"
check 'earlyflip 里的 UUID 已替换' bash -c "! grep -q '@OLD_UUID@' '$T/etc/initramfs-tools/scripts/init-premount/zz-sid-trial-earlyflip'"
check 'rescue 里的 UUID 已替换' bash -c "! grep -q '@OLD_UUID@' '$T/etc/initramfs-tools/scripts/panic/zz-sid-trial-rescue'"
echo "--- verify: /etc/initramfs-tools/modules"; grep -vE '^\s*(#|$)' "$T/etc/initramfs-tools/modules" || true
echo "--- verify: $INITRD"
stat -c '%s bytes, mtime %y' "$INITRD"
# 断言一律用 herestring 而不是 echo "$listing" | grep -q：grep -q 一匹配就退出，echo 没写完时会吃 SIGPIPE，
# pipefail 下整条管道变成 141，断言就会随数据量和时序随机误报。
# 模块清单：virtio_blk、btrfs、ext4 在这个内核里是模块，必须有 .ko；virtio_pci 是内建的（CONFIG_VIRTIO_PCI=y），没有 .ko 可查。
listing=$(lsinitramfs "$INITRD" | tr -d '\r')
for pat in 'scripts/init-premount/zz-sid-trial-earlyflip$' 'scripts/panic/zz-sid-trial-rescue$' 'usr/sbin/blkid$' 'kernel/fs/btrfs/btrfs\.ko' 'virtio_blk\.ko' 'kernel/fs/ext4/ext4\.ko'; do
  what="initrd 含 $pat"
  if grep -qE "$pat" <<<"$listing"; then echo "ok      $what"; else echo "MISSING $what"; MISS=1; fi
done
# usr/bin/sed 必须是 hook 拷进去的 GNU sed（普通文件，链接数 1），而不是 zz-busybox 建的 busybox applet 链接（链接数几百、大小为 0）
sedline=$(lsinitramfs -l "$INITRD" | tr -d '\r' | awk '$NF == "usr/bin/sed"')
if awk '{exit !($2 == 1 && $5 > 0)}' <<<"$sedline"; then echo 'ok      initrd 的 usr/bin/sed 是独立拷入的 GNU sed'; else echo "MISSING initrd 的 usr/bin/sed 不是拷进去的 GNU sed：[$sedline]"; MISS=1; fi
[ "$MISS" = 0 ] || { echo '自检未通过'; exit 1; }
echo "trial setup ok end=$(date -u +%FT%TZ)"

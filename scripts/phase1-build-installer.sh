#!/bin/bash
# 阶段 1 第二步：在远端生成安装产物（以 root 执行；所有写入都在 $BUILD 内）。
# 前置：sid-trial-setup.sh 已经在 sid-root 上跑完，这里用到的 sid initrd 就是它最终生成的那份。
# 产物（输出目录默认 $BUILD/installer）：
#   rootfs.sqfs           sid-root 的只读镜像（RAM 安装器解包到 btrfs 的 @）
#   vmlinuz               RAM 安装器内核，就是 sid 的内核
#   initrd-installer.img  RAM 安装器 initrd：sid 正常 initrd + overlay（/init、私有目录 /usr/lib/sid-installer/bin 下的磁盘工具及其依赖库、installer.conf）+ payload（rootfs.sqfs）
#   SHA256SUMS、build-info.txt
# 默认从 $BUILD/sid-root 生成生产产物；彩排时用环境变量换成彩排的树、conf 和输出目录：TREE=... CONF=... OUT=... bash phase1-build-installer.sh
set -euo pipefail
BUILD=/home/admin/reinstall
S=${TREE:-$BUILD/sid-root}
CONF=${CONF:-$BUILD/scripts/installer/installer.conf}
OUT=${OUT:-$BUILD/installer}
INIT=$BUILD/scripts/installer/init
[ -f "$CONF" ] && [ -f "$INIT" ] || { echo "缺少 $CONF 或 $INIT"; exit 1; }

VER=$(cd "$S/boot" && ls vmlinuz-*-amd64 | sort -V | tail -n 1)
VER=${VER#vmlinuz-}
BASE_INITRD=$S/boot/initrd.img-$VER
[ -s "$S/boot/vmlinuz-$VER" ] && [ -s "$BASE_INITRD" ] || { echo "sid-root 里缺 $VER 的内核或 initrd"; exit 1; }
# sid-root 下不能还挂着构建时的 proc、sys、dev，否则它们会被原样打进镜像
if [ -n "$(findmnt -n -R "$S")" ]; then
  echo "sid-root 下还有挂载，先卸载："
  findmnt -R "$S"
  exit 1
fi

if [ -e "$OUT" ]; then mv "$OUT" "$OUT.prev.$(date +%Y%m%d-%H%M%S)"; fi
mkdir -p "$OUT"
OV=$OUT/overlay
PL=$OUT/payload

# --- 把 sid 树里的一个工具 $2（名字 $1）连同 ldd 列出的依赖库拷进 overlay：工具放 $TOOLDIR/<名字>，依赖库放 /usr/lib/x86_64-linux-gnu/<ldd 报出的文件名>。
# 工具按名字拷贝、链接取目标内容（如 /usr/sbin/modprobe 是指向 kmod 的链接）：按链接名拷贝也保住了 kmod 按 argv[0] 选择功能的行为。
# 依赖库必须按 ldd 报出的名字放，因为这个命令报的就是加载器实际去找的名字：普通库是 SONAME（/usr/lib/x86_64-linux-gnu/libfdisk.so.1，
# 它的真实文件名是 libfdisk.so.1.1.0），加载器自己是 /lib64/ld-linux-x86-64.so.2（经 usr/lib64 的链接落到同一个真实路径）。
# 所以这里不解析链接，一律把链接目标的内容按 ldd 报出的文件名放进 /usr/lib/x86_64-linux-gnu：如果只放了真实文件名 libfdisk.so.1.1.0，
# 工具启动时会报 libfdisk.so.1: cannot open shared object file（彩排时 sfdisk、e2fsck、resize2fs、unsquashfs 四个工具都是这样起不来的）。
# overlay 里的路径都是 usr/ 开头的真实目录，解包时不会穿过 initrd 顶层已有的符号链接写入；加载器的默认搜索路径也正好是这个目录。
TOOLDIR=/usr/lib/sid-installer/bin
add_bin() {
  local name=$1 p=$2 lib dst=$OV$TOOLDIR/$1
  mkdir -p "$(dirname "$dst")"
  cp -L --preserve=mode "$S$p" "$dst"
  chroot "$S" ldd "$p" | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i }' | sort -u | while read -r lib; do
    dst=$OV/usr/lib/x86_64-linux-gnu/${lib##*/}
    mkdir -p "$(dirname "$dst")"
    cp -L --preserve=mode "$S$lib" "$dst"
  done
}

# /init 用到的非 busybox 命令，全部经 PATH 从 $TOOLDIR 调用；其余（mount、mkdir、cp、rm、grep、cat、sync、/bin/busybox reboot 等）用基础 initrd 自带的 busybox。
# 工具不按 sid 里的原路径（/usr/sbin/x）放进 overlay：基础 initrd 里 busybox 的 276 个 applet 是同一个 inode 的一组硬链接（分布在 /usr/bin、/usr/sbin 下），
# 而内核 unpack initramfs 遇到已存在的路径时是打开旧 inode 再截断写入。按原路径放一个名叫 blockdev 的工具，截断的就是 busybox 本体，
# 之后 /bin/sh 等所有 applet 都变成了这个工具，/init 根本跑不起来（彩排 R1 第二轮：加上 blockdev 后安装器一启动就退出，内核报 Attempted to kill init! exitcode=0x00000000）。
# 依赖库没有这个问题：它们不是硬链接，覆盖基础 initrd 里的同名库就是正常的内容替换。
TOOLS="blkid blockdev debugfs e2fsck resize2fs sfdisk mkfs.btrfs btrfs unsquashfs modprobe sed"
for t in $TOOLS; do
  p=$(chroot "$S" sh -c "command -v $t") || { echo "sid-root 里找不到 $t"; exit 1; }
  echo "overlay tool: $t -> $p（在 initramfs 里是 $TOOLDIR/$t）"
  add_bin "$t" "$p"
done

install -d -m 755 "$OV/etc" "$OV/payload"
install -m 644 "$CONF" "$OV/etc/installer.conf"
install -m 755 "$INIT" "$OV/init"

install -d -m 755 "$PL/payload"
mksquashfs "$S" "$OUT/rootfs.sqfs" -comp zstd -noappend -no-progress
ln "$OUT/rootfs.sqfs" "$PL/payload/rootfs.sqfs"
cp --preserve=mode "$S/boot/vmlinuz-$VER" "$OUT/vmlinuz"

( cd "$OV" && find . -mindepth 1 | sort | cpio -o -H newc --quiet -R 0:0 | gzip -1 ) > "$OUT/overlay.cpio.gz"
( cd "$PL" && find . -mindepth 1 | sort | cpio -o -H newc --quiet -R 0:0 | gzip -1 ) > "$OUT/payload.cpio.gz"
# 内核按顺序解包拼接起来的各个 cpio，后解包的覆盖先解包的：overlay 里的 /init 顶掉 sid 正常 initrd 的 /init
cat "$BASE_INITRD" "$OUT/overlay.cpio.gz" "$OUT/payload.cpio.gz" > "$OUT/initrd-installer.img"
rm -rf "$OV" "$PL" "$OUT/overlay.cpio.gz" "$OUT/payload.cpio.gz"

{
  echo "built_at=$(date -u +%FT%TZ)"
  echo "kernel=$VER"
  echo "conf=$CONF"
  echo "base_initrd=$BASE_INITRD"
} > "$OUT/build-info.txt"
ls -l --block-size=M "$OUT"/rootfs.sqfs "$OUT"/vmlinuz "$OUT"/initrd-installer.img
( cd "$OUT" && sha256sum rootfs.sqfs vmlinuz initrd-installer.img > SHA256SUMS && cat SHA256SUMS )
echo "installer build ok end=$(date -u +%FT%TZ)"

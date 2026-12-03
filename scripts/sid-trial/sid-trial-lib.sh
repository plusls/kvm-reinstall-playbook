# sid-trial 各脚本共用的函数；由脚本 source，不单独执行。
# 试飞机制的总设计见 docs/tutorial/03-trial-switch.md。状态只有两处，都在旧 Ubuntu 的 ext4 上：
#   /boot/syslinux.cfg 的 DEFAULT 行（linux = 旧 Ubuntu，sid = 新系统）和 LABEL sid 的 APPEND 里有没有 sid.trial=1。
# 没有单独的标记文件。约定：试飞条目（带 sid.trial=1）每次启动都由 initramfs 里的 sid-trial-earlyflip 把 DEFAULT 翻回 linux，
# 所以试飞期间无论怎么重启、崩溃、断电，落点都是旧 Ubuntu；只有 sid-trial-commit 才会写出不带 sid.trial=1 的条目并把默认留在 sid。
# LABEL sid 块永远从首次试飞前的原始副本重新生成，内核升级或多次切换之后文件里不会残留旧版本路径或重复的 LABEL。
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
SID_TRIAL_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
. "$SID_TRIAL_DIR/sid-trial.conf"

die() { echo "sid-trial: $*" >&2; exit 1; }

# LABEL sid 的 APPEND；sid-trial-arm --kexec 装载的内核命令行也是同一个字符串。
# 用法：sid_cmdline <根文件系统 UUID> <trial：1 = 试飞条目，0 = 已提交条目>
# 只有试飞条目带 panic=15 hung_task_panic=1。提交条目故意不带：initramfs-tools 的 panic() 看到 panic= 就只等几秒再重启，
# 不运行 /scripts/panic 下的救援脚本，而提交条目在 initramfs 阶段失败时正是靠救援脚本把 DEFAULT 翻回 linux（docs/tutorial/03-trial-switch.md）。
sid_cmdline() {
  local s="root=UUID=$1 rootflags=subvol=@ ro net.ifnames=0 console=tty0 console=ttyS0,115200n8"
  if [ "$2" = 1 ]; then s="$s panic=15 hung_task_panic=1 sid.trial=1"; fi
  echo "$s"
}

# 在旧 Ubuntu 的 /boot 目录上执行回调：syslinux.cfg、syslinux.cfg.pre-trial、sid/ 都在这个目录里，回调拿到的参数就是它的路径。
# Ubuntu 侧这个目录就是 /boot；sid 侧的 /boot 是 btrfs 上自己的 /boot，所以这时把 vda1 的 ext4 临时挂到 /run 下，再把挂载点里的 boot 目录交过去。
# 回调失败时照样卸载，并把它的状态码带回。
# 参数约定是"含有 syslinux.cfg 的目录"，并非"文件系统根"：早先两种情形分别传了 /boot 和 vda1 的挂载点，回调里统一拼 $d/boot/syslinux.cfg，
# 结果 sid 侧正常，Ubuntu 侧的 arm 和 rollback 却去找 /boot/boot/syslinux.cfg，一启动就退出（彩排 R3 撞到的）。
with_syslinux_boot() {
  local cb=$1 mnt rc
  if [ -e /boot/syslinux.cfg ] && [ "$(findmnt -n -o UUID -T /boot/syslinux.cfg)" = "$OLD_UUID" ]; then
    "$cb" /boot
    return
  fi
  mnt=$(mktemp -d /run/sid-trial-boot.XXXXXX)
  mount -t ext4 -o noatime "UUID=$OLD_UUID" "$mnt" || { rc=$?; rmdir "$mnt"; return "$rc"; }
  if "$cb" "$mnt/boot"; then rc=0; else rc=$?; fi
  sync
  umount "$mnt"
  rmdir "$mnt"
  return "$rc"
}

# 以首次试飞前的原始副本为底重建 syslinux.cfg：DEFAULT 行取 $4（linux 或 sid），文件尾追加 LABEL sid 块，APPEND 取 $5。
# 用法：regenerate_syslinux_cfg <旧系统上 /boot 目录的路径> <sid 内核版本（如 6.12.57-1-amd64）> <btrfs UUID> <default> <trial>
regenerate_syslinux_cfg() {
  local d=$1 ver=$2 uuid=$3 def=$4 trial=$5
  local base=$d/syslinux.cfg.pre-trial new=$d/syslinux.cfg.new
  case "$def" in linux|sid) ;; *) echo "sid-trial: 非法 DEFAULT：$def" >&2; return 1 ;; esac
  case "$trial" in 0|1) ;; *) echo "sid-trial: 非法 trial 取值：$trial" >&2; return 1 ;; esac
  [ -s "$base" ] || { echo "sid-trial: 缺少原始副本 $base" >&2; return 1; }
  if ! sed "s/^DEFAULT .*/DEFAULT $def/" "$base" > "$new" || ! grep -qx "DEFAULT $def" "$new"; then
    echo "sid-trial: $base 里找不到 DEFAULT 行" >&2
    rm -f "$new"
    return 1
  fi
  # 原始文件末尾没有换行符时先补一个，否则 LABEL 会粘在最后一行 APPEND 后面
  if [ -n "$(tail -c1 "$base")" ]; then echo >> "$new"; fi
  {
    echo
    echo 'LABEL sid'
    echo "  KERNEL /boot/sid/vmlinuz-$ver"
    echo "  INITRD /boot/sid/initrd.img-$ver"
    echo "  APPEND $(sid_cmdline "$uuid" "$trial")"
  } >> "$new"
  # 同目录内改名是原子的：引导器要么看到旧文件，要么看到完整的新文件
  sync "$new"
  mv -f "$new" "$d/syslinux.cfg"
  sync
}

# 删掉旧系统 /boot/sid 下不属于 $2 版本的旧内核与 initrd。只在新 syslinux.cfg 已经生效之后调用：
# 那时的 cfg 只引用当前版本，旧文件对引导器已经没有用处。用法：prune_boot_sid <旧系统上 /boot 目录的路径> <版本>
prune_boot_sid() {
  find "$1/sid" -maxdepth 1 -type f \( -name 'vmlinuz-*' -o -name 'initrd.img-*' \) ! -name "*-$2" -delete
  sync
}

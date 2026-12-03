# 踩坑记录

只记影响设计或浪费过时间的坑，每条写清现象、根因和做法。

## 1. 没有 VGA 时 grub 的 gfxterm 卡死

现象：装好 grub-pc、用 qemu 验收通过后重启，SSH 失联；平台端口转发仍能完成 TCP 握手，但 SSH banner 超时，看起来像系统没启动。

根因：平台 VM 域里没有显卡设备。grub 默认终端是 gfxterm，初始化图形终端时在无 VGA 的 SeaBIOS 上卡死，内核根本没有被加载。

做法：`/etc/default/grub.d/` 里固定 `GRUB_TERMINAL="serial"` 和 `GRUB_SERIAL_COMMAND="serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1"`。qemu 验收必须加 `-machine q35 -vga none`，否则 qemu 默认带 VGA，验收结果失真。

## 2. qemu 直接读块设备验收前要 sync

现象：grub-mkconfig 刚写完新 cfg，qemu 只读启动却加载了旧 cfg（默认条目还指向旧分区）。

根因：btrfs 事务有提交延迟，qemu 读的是磁盘上已提交的数据，内存里的新文件还没落盘。彩排里用的 qemu-nbd 重连恰好强制落盘，所以没暴露；真盘直接读 /dev/vda 才撞上。

做法：每次 qemu 验收前执行 `btrfs filesystem sync /`。

## 3. btrfs send 接收的子卷不能翻转只读

现象：`btrfs property set ro false` 报 `cannot flip ro->rw with received_uuid set`。

根因：`btrfs receive` 产生的子卷带 received_uuid，btrfs 禁止直接翻转。

做法：对接收子卷再做一次 `btrfs subvolume snapshot` 得到可写子卷，删掉原接收卷。

## 4. mkfs.btrfs 不清 ext4 签名

现象：新建的 btrfs 分区 mount 报 `cannot mount; probably corrupted filesystem`，dmesg 里是 `EXT4-fs error: no journal found`。

根因：ext4 的 superblock 在偏移 1024，魔数 0xEF53 在 1080，mkfs.btrfs 不会清这个位置；blkid 探测到残留签名后误判成 ext4，mount 不带 `-t` 时就按 ext4 去挂。

做法：mkfs 前 `wipefs -a`，mount 显式 `-t btrfs`。

## 5. 根分区挂着时不能在线改分区大小

现象：`partx -u /dev/vda` 报 `error updating partition 1`；`btrfs filesystem resize max` 显示成功但 `btrfs filesystem show` 里设备大小没变。

根因：根分区正在挂载，内核不允许在线更新它的大小。

做法：`sfdisk --no-reread` 只写盘上的表，重启让内核重新扫描，重启后再 `btrfs filesystem resize max /`。步骤因此拆成重启前后两段。

## 6. grub 在 btrfs 上的环境块是裸块

机制：grub-editenv 在 btrfs 上创建 grubenv 时，环境块写在文件系统内 256KiB 处的保留扇区（不在 COW 范围），grubenv 文件里只存 `env_block=512+1` 指针；grub.cfg 的 00_header 用 `load_env -f` / `save_env -f` 读写它。直接对 grubenv 文件 `save_env` 会因块列表不连续报 `sparse file not allowed`。

另一个约束：`grub-editenv` 只在文件名为默认路径 `/boot/grub/grubenv` 时启用裸块机制，用显式路径操作不会启用。chroot 里操作时要把子卷 bind 到 chroot 根、在 chroot 里用默认路径执行。

## 7. 缩容会搬走 syslinux 的 ldlinux.sys

现象：离线缩小 ext4 后旧系统无法启动，SeaBIOS 报 `Boot error`。

根因：`resize2fs` 缩容会搬动新边界以上的块，syslinux 引导扇区里写死了 `ldlinux.sys` 的起始扇区，文件一搬家引导就失效。

做法：安装器预检用 `debugfs -c -R "stat /boot/ldlinux.sys"` 读出它的最高物理块，确认在保留区（缩容后的边界）之内才开始缩容；预检不过就一个字节都不动。

## 8. 写 resolv.conf 早于根重挂 rw

现象：开机时 static-resolv-conf 服务报 `Read-only file system`，偶发。

根因：内核命令行 root 是 ro，根由 systemd-remount-fs 按 fstab 重挂 rw。oneshot 单元关掉默认依赖后与它没有隐式顺序，会随机赶在重挂之前运行。

做法：单元里写 `After=systemd-remount-fs.service`。

## 9. initrd 里覆盖 busybox 的名字会截断 busybox

现象：往 initrd 里放工具时，某个工具放进去后 busybox 坏了。

根因：基础 initrd 里 busybox 的几百个 applet 是同一个 inode 的硬链接，覆盖其中任何一个名字等于改写 busybox 本体。

做法：自定义工具放私有目录（排进 PATH 最前），不按它在完整系统里的原路径放；依赖库按 ldd 报出的 SONAME 放。

## 10. sudo 的 secure_path 找不到 /usr/local/sbin

现象：`sudo sid-trial-commit` 报 command not found。

根因：新版 sudo 的 secure_path 只有 `/usr/sbin:/usr/bin:/sbin:/bin`，入口脚本放在 `/usr/local/sbin/`。

做法：把 secure_path 设回带 `/usr/local/sbin:/usr/local/bin` 的旧版默认值。

## 11. commit 之后定时器会破坏提交

现象：commit 成功后 15 分钟内不重启，机器被定时器强制重启回旧系统，提交被破坏。

根因：commit 只改磁盘上的 syslinux.cfg，当前会话的内核命令行仍带 `sid.trial=1`；定时器的 `ConditionKernelCommandLine=sid.trial=1` 在触发时按当前 cmdline 评估，仍然满足。

做法：commit 成功后执行 `systemctl stop sid-trial.timer`。提交条目启动时条件本来就不满足，不受影响。

## 12. findmnt 对 btrfs 子卷的输出带后缀

现象：脚本里 `[ "$(findmnt -n -o SOURCE /)" = "/dev/vda1" ]` 判断失败。

根因：btrfs 子卷挂载时 SOURCE 输出是 `/dev/vda1[/@]`。

做法：去掉 `[` 后缀再比较（`${SRC%%\[*}`）。

## 13. 无 console 时 syslinux 的加载失败不可见

现象：syslinux 加载不了内核文件时，停在 `boot:` 提示符等键盘输入，不超时、不回退；SSH 侧没有任何输出。

根因：syslinux 自己的报错只输出到 VGA console，平台没有 console 也没有 VGA，这类失败对外完全静默。

做法：用 kexec 先预演同一份内核和 initrd，把"文件能否启动"的风险前移；这类失败的恢复只能靠平台强制重启。这是本方案最终的残余风险。

## 14. mmdebstrap 删掉 resolv.conf

现象：chroot 里写好的 /etc/resolv.conf，构建结束后不见了。

根因：mmdebstrap 在构建结束时无条件删除它。

做法：不当普通文件留在树里，用 oneshot 单元在每次启动时写入。

## 15. qemu-nbd 断开不干净会污染后续 I/O

现象：彩排脚本里断开重连 nbd 后，所有 I/O 报错（`Failed to set NBD socket`、`Send disconnect failed -32`、`Cannot add socket to a running device`）。

根因：上一个 qemu-nbd 进程没退干净，socket 半死。

做法：断开后轮询 `/sys/block/nbdX/pid` 直到清空；残留就 `rmmod nbd` 再 `modprobe nbd max_part=8`。只影响彩排脚手架，真机 virtio 没有这一层。

## 16. panic= 会改变 initramfs 的失败行为

机制：initramfs-tools 的 `panic()` 在内核命令行有 `panic=` 时只等若干秒然后重启，不运行 `/scripts/panic/` 下的救援脚本；没有 `panic=` 时才运行救援脚本再进交互 shell。

做法：试飞条目带 `panic=15 hung_task_panic=1`，任何失败都自动重启，落点是旧系统；提交条目不带 `panic=`，initramfs 阶段的失败交给救援脚本翻回旧系统并重启。代价是提交后内核级 panic 或硬挂起不自动重启，需要平台强制重启介入。

## 17. 试飞脚本在彩排里修掉的三类错误

机制：三条都只在彩排整跑里暴露，修复后的形态通过了全部场景。

- `with_syslinux_boot` 的回调参数在两种情形下含义不一致：Ubuntu 侧传 `/boot`，sid 侧传 vda1 的挂载点，回调里统一拼 `$d/boot/syslinux.cfg`，于是 Ubuntu 侧的 arm 和 rollback 去找 `/boot/boot/syslinux.cfg`，一启动就退出。约定统一成"传入含有 `syslinux.cfg` 的目录"，见 `scripts/sid-trial/sid-trial-lib.sh`。
- `sid-trial-arm` 的 EXIT trap 在正常路径已经卸载之后又执行一次 `umount`，把成功运行的退出码变成 32。做法是正常路径卸载后 `trap - EXIT` 解除 trap，trap 只负责中途出错时的清理。
- `sid-trial-commit` 原先在 sid 里核对 `/boot/sid/`，但 syslinux 实际加载的副本在旧系统 ext4 的 `/boot/sid/`；sid 自己的 `/boot` 是 btrfs 上的另一个目录，检查永远不过。改成核对回调参数指向的旧系统目录。

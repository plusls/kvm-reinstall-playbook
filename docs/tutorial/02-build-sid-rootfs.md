# 02 构建 sid rootfs 与 RAM 安装器

目标：在旧系统上准备一套完整的 sid 系统产物，包括 rootfs 镜像、内存安装器和试飞脚本。全程在文件里操作，不碰磁盘。

## 构建 sid rootfs

旧系统需要先装好：`mmdebstrap`（构建 rootfs）、`squashfs-tools`（打包 rootfs.sqfs）、`kexec-tools`（试飞）、`syslinux-common` 和 `extlinux`（彩排造盘用），以及 `qemu-system-x86`、`qemu-utils`、`seabios`（每一步的只读验收）、`cpio`、`zstd`（拼接 initrd 与压缩）。`scripts/phase0-install.sh` 是这次实际用的装包脚本。

用 mmdebstrap 构建。`--variant=standard` 加常用包，`--include` 里必须有安装器要带进 initrd 的 `squashfs-tools`；其余工具（blkid、sfdisk、mkfs.btrfs 等）来自基础系统或常用包。

```bash
mmdebstrap --variant=standard \
  --include=...,squashfs-tools \
  sid /home/admin/reinstall/sid-root <镜像源>
```

镜像源按网络情况选：官方源慢就换国内镜像，但先确认镜像可用（有的镜像对特定出口 IP 返回 403）。

构建完成后 chroot 进去做对齐配置（`scripts/sid-setup.sh`）：

1. 用户：uid/gid 沿用旧系统（virtiofs 权限按数字映射），sudo 免密，装入 authorized_keys。
2. SSH：沿用旧系统的 host key（客户端 known_hosts 不变），关闭密码登录；删掉新版 OpenSSH 自动生成的多余 host key。
3. 网络：静态地址，网卡名依赖内核 cmdline 的 `net.ifnames=0`；启用 systemd-networkd。
4. DNS：mmdebstrap 构建结束会删 `/etc/resolv.conf`，所以用 oneshot 单元在每次启动时写；单元必须 `After=systemd-remount-fs.service`，否则会赶在根重挂 rw 之前运行而报只读错误（见踩坑 8）。
5. fstab：btrfs 三个子卷（`@`、`@home`、`@snapshots`），UUID 用 `@@BTRFS_UUID@@` 占位，由安装器落盘时替换；virtiofs 共享按旧系统原样复现，全部 `nofail`，只建挂载点不写内容。virtiofs 挂载是 util-linux 直接走 mount(2)，不需要额外的 mount helper，新系统只需要 virtiofs 内核模块。
6. 其他：sysctl 对齐旧系统（具体值与写法见 `scripts/sid-setup.sh` 的 `/etc/sysctl.d/90-parity.conf` 段）、时区、locale；`ssh.service` 常驻而不是 socket 激活（与旧系统一致）；serial-getty。qemu-guest-agent 在该版本是 static 单元（没有 `[Install]`），`systemctl enable` 不会建链接，要手工链到 `multi-user.target.wants`。新系统不装 cloud-init。

## RAM 安装器

安装器在内存里运行，不需要挂载根文件系统，所以不用 mkinitramfs 的自定义 hook，直接拼接：

1. `rootfs.sqfs`：sid-root 的 mksquashfs 镜像（zstd）。
2. `initrd-installer.img`：sid 正常的 initrd，后面依次拼接 overlay cpio 和 payload cpio。内核解包时后解包的覆盖先解包的，所以 overlay 里的 `/init` 顶掉 initramfs-tools 的 `/init`，安装器失败时走自己的 `die()`（记日志、`reboot -f`），不会落进 initramfs-tools 的 panic 流程。
3. overlay 内容：`/init`、`/etc/installer.conf`、私有工具目录（`blkid`、`blockdev`、`debugfs`、`e2fsck`、`resize2fs`、`sfdisk`、`mkfs.btrfs`、`btrfs`、`unsquashfs`、`modprobe`、`sed` 及依赖库）。`/init` 把私有目录排在 PATH 最前。
4. 工具和依赖库的放法有两条规则：依赖库按 `ldd` 报出的 SONAME 放进 `/usr/lib/x86_64-linux-gnu/`；工具二进制放私有目录，不按它在完整系统里的原路径放，因为基础 initrd 里 busybox 的几百个 applet 是同一 inode 的硬链接，覆盖任何一个名字都会截断 busybox 本体（见踩坑 9）。

安装器的逻辑和数值在 `scripts/installer/init` 与 `installer.conf`：

- 预检：分区表形态、vda1 起点与 boot 标记、`ldlinux.sys` 最高物理块在保留区之内。任何一项不符就退出，盘一个字节都不动。保留区的块数按 4KiB 块大小换算（`KEEP_SECTORS / 8`），旧系统 ext4 必须是 4KiB 块；1KiB 块要改成用 `dumpe2fs` 读块大小后换算。
- 落盘：`e2fsck` 后 `resize2fs` 缩小 ext4，`sfdisk` 写新分区表（`--no-tell-kernel`），`blockdev --rereadpt` 刷新内核视图（initrd 里没有 udev，不显式刷新的话内核视图不会自己更新），`mkfs.btrfs` 建 vda2 和三个子卷，`unsquashfs` 解包，替换 fstab 占位符，把 `@` 里的 `/home` 搬进 `@home`，`sync`、卸载、`reboot -f`。
- 安装器对已完成的形态是幂等的，任何一步失败都可以原样重跑。

每步失败后的磁盘状态（旧系统是否可启动）：

| 失败位置 | ext4 | 分区表 | 旧系统 |
| --- | --- | --- | --- |
| 预检拒绝 | 未变 | 未变 | 可启动，盘未被改动 |
| 缩容中 | 未变或已缩容 | 未变 | 可启动 |
| 缩容后、改表前 | 已缩容 | 未变 | 可启动 |
| 写分区表中 | 已缩容 | 可能已写入部分条目 | 可启动 |
| 写表后、`rereadpt` 失败 | 已缩容 | 盘上是新表，内核视图未刷新 | 可启动；重启后新表生效，重跑走 `landed` 分支 |
| `mkfs.btrfs` 之后 | 已缩容 | 已改 | 可启动；引导链未动，不依赖新分区 |

生产几何（512GiB 盘缩到 32GiB 保留区）与彩排几何（12GiB 缩到 8GiB）只差 `installer.conf` 的数值，脚本是同一份。

## 试飞脚本装进 initrd

`sid-trial-setup.sh` 把试飞机制相关文件装进 sid-root 并重新生成 initrd：

- earlyflip 放 `/etc/initramfs-tools/scripts/init-premount/`（根挂载前运行）。
- 救援脚本放 `/etc/initramfs-tools/scripts/panic/`（initramfs 阶段的 panic 路径）。
- 一个把 initrd 里 `usr/bin/sed` 从 busybox applet 换成 GNU sed 的 hook：`hook-functions` 的 `copy_file` 对已存在的目标直接跳过并返回 1，而 `call_scripts` 会把 hook 的非零返回当构建失败，所以 hook 必须先删再拷。
- `/etc/initramfs-tools/modules` 里显式列出 `virtio_pci`、`virtio_blk`、`btrfs`，保证 earlyflip 运行时设备节点和文件系统模块已就绪。
- 收尾用 `lsinitramfs` 核对 initrd 里确有脚本、GNU sed、blkid 和模块，不对就非零退出。

试飞机制本身的说明见 03。

## 彩排

正式落盘前，在嵌套虚拟机里把落盘和试飞完整跑一遍：`scripts/rehearsal/run-rehearsal.sh`，假旧盘是可丢弃的 qcow2，把预检拒绝、落盘、kexec 试飞、真实引导试飞、各种失败回退都验证一遍。假旧盘按真实来历造：先按保留区大小建文件系统、装 extlinux，再在线扩到整个分区，这样 `ldlinux.sys` 必然落在保留区里，预检和缩容才测到真实路径（见踩坑 7）。彩排的价值在阶段 3 之前暴露问题（`ldlinux.sys` 搬家、initrd 工具冲突、secure_path 都是彩排撞出来的）。

彩排没有覆盖、要到真机第一次见分晓的部分：静态网络（彩排的 guest-root 换成了 DHCP）、10 条 virtiofs 共享的实际挂载、内核升级钩子 `zz-sid-boot-sync`、以及 480GiB 那段的 `resize2fs`、`mkfs.btrfs`、`unsquashfs` 耗时。前两项在 kexec 试飞时验证，后两项到落盘和提交阶段才验证。

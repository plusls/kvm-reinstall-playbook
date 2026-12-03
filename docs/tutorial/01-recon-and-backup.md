# 01 侦察与备份

目标：在动任何东西之前，搞清这台机器怎么启动、数据在哪、哪些配置来自平台注入，并留下可回滚的档案。

## 侦察清单

全部只读。常用命令：

```bash
lsblk; sudo sfdisk -d /dev/vda; sudo blkid
cat /proc/cmdline; uname -a
ls /sys/firmware/efi 2>/dev/null || echo BIOS
sudo dd if=/dev/vda bs=440 count=1 status=none | md5sum  # MBR 前 440 字节
ls -la /boot; cat /boot/syslinux.cfg 2>/dev/null
ip addr; ip route; cat /etc/resolv.conf
findmnt; cat /etc/fstab
systemctl list-units --type=service --state=running
```

要确认的事：

1. 磁盘几何：总扇区数、分区表类型（MBR 还是 GPT）、每个分区的起止、文件系统、已用空间。注意分区起点到磁盘开头之间有什么（MBR 和扇区 2048 之间的间隙正是 grub core.img 将来要嵌入的位置）。
2. 引导链：MBR 里是什么引导器、VBR 里是什么、配置文件在哪、内核和 initrd 是普通文件还是包管理的。把 MBR 前 440 字节、引导配置、引导器文件的 md5 记下来，后面每一步都用它们核对锚点没被动过。
3. 内核与 initramfs：版本、cmdline（root= 的 UUID、rootflags、net.ifnames、console）。
4. 网络：静态还是 DHCP、网卡名、网关 DNS。如果配置来自 seed ISO（cidata），把 seed 原文存档。
5. 用户与密钥：现有用户、uid/gid、家目录、authorized_keys、ssh host keys。uid/gid 要沿用，virtiofs 共享的权限按数字映射。
6. 平台组件：vmagent、node_exporter、telegraf、lxcfs、docker 等。判断新系统里哪些要重建（零使用的直接不装）。
7. 共享挂载：fstab 里的 virtiofs 条目、tag、挂载点、读写属性。新系统要按原样复现，但绝不读写挂载内容。

## 关键判断

- 引导器能不能当回滚锚点：syslinux 的全部配置是一个文本文件，改 `DEFAULT` 一行就能切换默认条目，适合当锚点。如果引导器把状态散落在多个二进制里，要重新评估。
- 有没有 console：没有 console 时，任何改动引导链的动作都必须先用 qemu 只读打开真盘验收（方法见下）。
- 平台是不是 BIOS：`/sys/firmware/efi` 不存在说明是 BIOS。BIOS 下 grub 可以只占 MBR 和间隙、不依赖任何分区，这与"最后删掉旧分区"的目标一致；UEFI 必须有 FAT 的 ESP 分区，与单分区目标冲突。

## qemu 只读验收

在运行中的旧系统上，直接以只读方式把整盘喂给 qemu，看它能不能从盘上的引导链启动到登录提示：

```bash
sudo btrfs filesystem sync /   # 如果根是 btrfs，先确保元数据落盘
sudo timeout 90 qemu-system-x86_64 -enable-kvm -m 2G -cpu host -smp 4 \
  -machine q35 -vga none \
  -drive file=/dev/vda,if=virtio,format=raw,readonly=on \
  -nic none -nographic > /tmp/boot-check.log 2>&1 || true
grep -a "Kernel command line" /tmp/boot-check.log
grep -ac "login:" /tmp/boot-check.log
```

要点：

- `-vga none` 必须加：平台 VM 没有显卡，带 VGA 验收会掩盖 gfxterm 卡死一类的故障（见踩坑 1）。
- `-machine q35`：与平台 DMI 一致。
- `readonly=on`：只读打开，不会碰磁盘。只读启动也不会消费 grub 的一次性条目。
- 串口输出到日志，grep 内核命令行和 `login:` 判断启动到了哪一步。

## 备份

```bash
# 引导链与分区表原始档案
sudo dd if=/dev/vda bs=1M count=1 status=none | gzip -1 > backup/vda-head-1MiB.bin.gz
sudo tar -C / -cf - boot/syslinux.cfg boot/ldlinux.sys boot/vmlinuz boot/initrd.img | gzip -1 > backup/boot-chain.tar.gz
sudo tar -C / -cf - etc | gzip -1 > backup/etc.tar.gz
sudo dd if=/dev/vda bs=440 count=1 status=none | md5sum; sudo md5sum /boot/syslinux.cfg /boot/ldlinux.sys
```

再抓一份对齐清单：用户与组、时区、locale、hosts、fstab、resolv.conf、sshd 配置、sudoers、各平台单元。`scripts/phase0/phase0-backup.sh` 是这次的实现，SSH 目标通过环境变量传入：

```bash
SSH_HOST=<host> SSH_PORT=<port> SSH_USER=<user> bash scripts/phase0/phase0-backup.sh
```

备份文件只放本地，不进 git（含密钥与机器指纹）。

# 04 换 grub-pc，适配无 VGA

目标：把引导器从 syslinux 换成 grub-pc，引导链不再依赖任何分区里的文件。这是后面删除旧分区的前提。

## 为什么换

syslinux 的引导链是 MBR 代码加分区里的 `/boot/ldlinux.sys` 和 `syslinux.cfg`，删掉分区引导就没了。grub 的 i386-pc 平台可以把 core.img 整个嵌在 MBR 与第一个分区起点（扇区 2048）之间的间隙里，配置文件放在新系统的 btrfs 上，不依赖旧分区。

UEFI 不可选：它要求一个 FAT 的 ESP 分区，与最终"单分区 btrfs"的目标冲突。这台机器是 BIOS（SeaBIOS），正好用 grub-pc。

## 步骤

1. 备份 MBR 前 1MiB（含分区表与引导代码），这是换装失败时的回滚手段。
2. 装 grub-pc：debconf 预设 `install_devices=/dev/vda`，postinst 会自动写 MBR。不想让装包时自动写的话只装 `grub-pc-bin` 和 `grub2-common`，再手动 `grub-install --target=i386-pc /dev/vda`。
3. 写串口终端配置。平台 VM 没有显卡，grub 默认的 gfxterm 会卡死（见踩坑 1）。在 `/etc/default/grub.d/99-serial.cfg` 里固定：

       GRUB_TERMINAL="serial"
       GRUB_SERIAL_COMMAND="serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1"
       GRUB_CMDLINE_LINUX_DEFAULT=""
       GRUB_CMDLINE_LINUX="net.ifnames=0 console=ttyS0,115200n8"

   要点：`GRUB_TERMINAL="serial"` 是启动必需；`GRUB_SERIAL_COMMAND` 固定 115200 8N1 与平台一致；内核 cmdline 不再带 `console=tty0`（无显卡时没有意义）；`GRUB_CMDLINE_LINUX_DEFAULT` 置空，不压内核日志。用 drop-in 文件而不是改 `/etc/default/grub` 主文件，包升级更新模板时不会冲突。
4. `grub-mkconfig -o /boot/grub/grub.cfg`，确认生成的 cfg 里有 `terminal_output serial`、`set linux_gfx_mode=`、内核 cmdline 带 `rootflags=subvol=@`。
5. qemu 只读验收：`-machine q35 -vga none`（必须），确认新 MBR 能引导、cmdline 正确、能到 login。
6. 验收通过后重启。此时系统仍从旧分区启动，只是引导器换成了 grub。

## grub 在 btrfs 上的环境块

grub 的一次性条目（`grub-reboot`）依赖 grubenv。grub 2.14 在 btrfs 上把环境块写在文件系统内 256KiB 处的保留扇区，grubenv 文件里只存 `env_block=512+1` 指针，grub.cfg 的 00_header 用 `load_env -f` / `save_env -f` 读写裸块。两个结论：

- 不要直接对 grubenv 文件 `save_env`，会因块列表不连续报 `sparse file not allowed`。
- `grub-editenv` 只在文件名为默认路径 `/boot/grub/grubenv` 时启用裸块机制；chroot 里操作时把子卷 bind 到 chroot 根再 chroot，用默认路径执行。

## 失败回滚

换 MBR 之前先把前 1MiB 备份到安全位置。验收不通过时系统还在运行，用备份把 MBR 写回、重启，旧引导链恢复。改到验收通过再重启。

## 脚本

`scripts/migrate/rehearsal-grub.sh` 在假盘上完整彩排这一步：分区、mkfs.btrfs、复制当前系统、chroot 里 grub-install 与 grub-mkconfig、serial 配置、qemu 验收、grub-reboot 一次性条目。真盘操作就是同样的命令序列，只是目标换成 `/dev/vda`。

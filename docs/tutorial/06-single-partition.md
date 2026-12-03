# 06 单分区提交与扩容

目标：新系统成为唯一引导，删除旧分区，分区表收成从扇区 2048 到盘尾的单分区，文件系统扩到整盘。

## 步骤

前置：新系统运行在过渡分区上（05 完成），旧分区数据还在但已不需要。

1. 重建 MBR，让 prefix 指向过渡分区：

       grub-install --target=i386-pc /dev/vda
       grub-editenv create
       grub-mkconfig -o /boot/grub/grub.cfg

   `grub-editenv create` 在新分区的 btrfs 上初始化环境块裸块；`grub-mkconfig` 生成默认条目指向当前分区。检查 cfg 里有 serial 终端、UUID 正确、环境块可读（`dd if=/dev/vda1 bs=512 skip=512 count=1 | head -c 30` 能看到 `GRUB Environment Block`）。

2. qemu 只读验收（双分区布局）：`btrfs filesystem sync /` 后启动，确认新 MBR 引导新系统、cmdline 指向过渡分区、到 login。

3. 删旧分区、写单分区表：

       sfdisk --no-reread --delete /dev/vda 2
       printf 'label: dos\nstart=2048, type=83, bootable\n' | sfdisk --no-reread /dev/vda
       partx -u /dev/vda || true

   根分区正在挂载，`partx -u` 更新分区大小会失败，这是预期（见踩坑 5）；文件系统仍是 32GiB 原大小，内核视图在重启后才更新。sfdisk 重建分区表时会保留 MBR 前 440 字节的引导代码，但会重新生成磁盘 label-id（PARTUUID 变化，fstab 和 grub 都用文件系统 UUID，不受影响）。

4. qemu 只读验收（单分区布局、文件系统未扩容）：启动到 login，确认引导链完好。

5. 重启。内核重新扫描分区表，vda1 变成全盘大小（用 `/sys/block/vda/vda1/size` 确认），文件系统还是 32GiB。

6. 扩容：

       btrfs filesystem resize max /
       btrfs filesystem show /    # devid 1 size 应为整盘大小
       df -h /

7. 最终验收：qemu 只读启动整盘到 login，确认 cmdline、子卷、环境块。

## 回退设计

- 删旧分区前有双分区验收。
- 单分区验收失败时要回到旧系统，只写回两分区表还不够：MBR 已经被 `grub-install` 重建、prefix 指向过渡分区。完整恢复是写回两分区表后，把换装前备份的 MBR 前 1MiB 写回 `/dev/vda`，让引导链重新指向旧系统。这条路径没有在彩排里验证过，执行前先用 qemu 只读验收。
- 单分区验收通过后的风险只剩"重启后内核不认识新表"，第 5、6 步的前置检查会暴露它。

## 迁移完成后的清理

换 grub 之后，syslinux 时代的试飞机制不再需要，但内核升级钩子还留在系统里：`/etc/kernel/postinst.d/zz-sid-boot-sync` 会在每次内核升级时调用 `sid-trial-sync-boot`，尝试挂载已删除的旧分区并打印警告。警告无害，但可以把这些残留移除：

- `/etc/kernel/postinst.d/zz-sid-boot-sync`
- `/usr/local/lib/sid-trial/` 与 `/usr/local/sbin/sid-trial-*`
- `/boot/sid/` 下的内核副本

## 脚本

- `scripts/migrate/step5-commit.sh`：重启前部分，步骤 1 到 4。
- `scripts/migrate/step5-finish.sh`：重启后部分，步骤 5 到 7。
- 两个脚本的所有 qemu 验收前都先 `btrfs filesystem sync /`，原因见踩坑 2。

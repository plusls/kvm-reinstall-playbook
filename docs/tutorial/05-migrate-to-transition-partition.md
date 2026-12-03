# 05 迁移到过渡分区

目标：把根系统从旧分区迁到原位重建的过渡分区（32GiB），用 grub 一次性条目切换，失败自动 panic 回退。旧分区保持原样，作为回退锚点。

## 为什么不直接迁到盘尾

最终要单分区占满整盘，但"扩到整盘"的前提是旧分区条目已删除；而删旧分区之前必须先有一个能独立启动的新系统。所以分两步：先在旧分区原位建一个 32GiB 过渡分区迁过去，新系统跑起来后再删旧分区、扩到整盘。

## 步骤

前置：grub 已从 MBR 引导（04 完成），当前根在旧 btrfs 分区，目标是删掉旧分区（这里是原 Ubuntu 的 ext4 分区）在原位重建。

1. 从旧 btrfs 顶层建只读快照：

       mount -o subvolid=5 /dev/vda2 /mnt/vda2top
       btrfs subvolume snapshot -r /mnt/vda2top/@ /mnt/vda2top/@migrate
       btrfs subvolume snapshot -r /mnt/vda2top/@home /mnt/vda2top/@home-migrate

   从顶层挂载创建，避免快照嵌套在 `@` 内部。

2. 删旧分区、原位重建 32GiB 分区。当前根所在的分区正在使用，`blockdev --rereadpt` 会因设备忙失败；旧分区本身没有挂载。用 sfdisk 只写盘上的表：

       sfdisk --no-reread --delete /dev/vda 1
       printf 'start=2048, size=67108864, type=83\n' | sfdisk --no-reread --append /dev/vda
       partx -u /dev/vda || true

   `--append` 带显式 `start=2048`，新条目排在旧分区条目前面，设备名仍是 vda1。

3. 建文件系统并接收快照：

       wipefs -a /dev/vda1
       mkfs.btrfs -L debian -f /dev/vda1
       mount -t btrfs /dev/vda1 /mnt/new
       btrfs send /mnt/vda2top/@migrate | btrfs receive /mnt/new
       btrfs send /mnt/vda2top/@home-migrate | btrfs receive /mnt/new
       btrfs subvolume create /mnt/new/@snapshots
       btrfs subvolume snapshot /mnt/new/@migrate /mnt/new/@
       btrfs subvolume delete /mnt/new/@migrate
       btrfs subvolume snapshot /mnt/new/@home-migrate /mnt/new/@home
       btrfs subvolume delete /mnt/new/@home-migrate

   两个要点：`wipefs -a` 清掉旧 ext4 的 superblock 签名（superblock 在偏移 1024，魔数在 1080；不清的话 blkid 会误判、mount 会按 ext4 去挂，见踩坑 4）；`mount -t btrfs` 显式指定类型。接收来的子卷带 received_uuid，不能翻转只读，所以对它们再做快照得到可写的 `@` / `@home`，删掉接收卷（见踩坑 3）。

4. 改新分区里的 fstab，把旧 UUID 全部换成新分区 UUID。

5. 在旧系统的 `/etc/grub.d/40_custom` 写一次性条目，指向新分区：

       menuentry 'migrated' {
           insmod part_msdos
           insmod btrfs
           search --no-floppy --fs-uuid --set=root <新UUID>
           linux /@/boot/vmlinuz-<版本> root=UUID=<新UUID> ro rootflags=subvol=@ net.ifnames=0 console=ttyS0,115200n8 panic=15 hung_task_panic=1
           initrd /@/boot/initrd.img-<版本>
       }

   `grub-mkconfig` 后 `grub-reboot migrated`。`panic=15` 是关键：新系统起不来会 panic 重启，一次性条目已消费，grub 回到默认条目（旧系统），可以排查后重试。注意内核和 initrd 的路径从新系统的 `@` 子卷取。

6. qemu 只读验收两次：默认条目（旧系统）和新条目（新系统）。验收前 `btrfs filesystem sync /`（见踩坑 2）。只读启动不会消费 next_entry。

7. 验收通过后重启，进入新系统。确认根是新分区、next_entry 已消费、旧分区仍可启动（回退手段）。

## 回退设计

- 切换前：旧系统完整可启动，grub 默认条目指向它。
- 切换失败：`panic=15` 自动重启回旧系统。
- 切换成功但验证有问题：旧系统还在盘上，`grub-reboot` 回旧条目或直接改默认条目即可。
- 唯一够不着的情形：新条目在 grub 加载阶段就卡死（serial 配置错误等）。这就是为什么验收必须用 `-vga none` 模拟真实平台。

## 脚本

- `scripts/migrate/step4-migrate.sh`：真盘步骤，含前置检查、快照、分区、迁移、条目、两次验收。
- `scripts/migrate/rehearsal-migrate.sh`：8GiB 假盘上的完整彩排，覆盖双分区、切换、panic 回退、提交、扩容全流程，建议先跑通彩排再碰真盘。

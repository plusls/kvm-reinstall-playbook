# KVM 虚机原地重装：Debian sid + btrfs 单分区

把一台只能 SSH、没有 console 的内网 KVM 虚机，从不可控的旧镜像原地重装成 Debian sid + btrfs，全程保持旧系统可启动，失败自动回退，最后收成单分区。

这套方法来自一次真实重装（d2vm 从容器镜像转出的 Ubuntu 24.04 虚机，SeaBIOS + syslinux 6.04 引导，512GiB 单盘）。脚本是那次工作留下的参考实现，路径、用户名、共享名已脱敏，使用前按自己的环境调整。

## 适用场景

- 对虚机只有 SSH，平台不提供 console，也不能删除重建实例。
- 磁盘是本地盘，上面没有需要保留的数据。
- 固件是 BIOS（SeaBIOS），不是 UEFI。
- 旧系统引导链完整可用，可以作为回滚锚点。

## 方法总览

重装分七个阶段，每个阶段结束系统的可启动性都有保证：

1. 侦察与备份：摸清磁盘、引导链、网络、平台注入的配置，备份引导链和关键文件。
2. 构建 sid rootfs：mmdebstrap 构建、chroot 里对齐用户/网络/fstab/systemd，打包成 RAM 安装器和试飞产物。
3. 落盘：用内存里的 RAM 安装器离线缩小旧分区、建 btrfs、解包新系统。失败时旧系统完好。
4. kexec 试飞：不碰引导器，把新内核装进内存试跑一次，验证新系统能起来。
5. syslinux 试飞：走真实引导路径进入新系统，initramfs 在任何失败路径上把下次启动翻回旧系统。
6. 提交：新系统成为默认。
7. 单分区收尾：换 grub-pc（不再依赖分区里的引导链）、迁移到原位重建的分区、删旧分区、扩到整盘。

核心思路：所有切换都通过重启完成，重启的落点由引导器决定；每个切换动作前都保证下一条退路存在。

## 文档

- `docs/tutorial/01-recon-and-backup.md`：侦察清单与备份
- `docs/tutorial/02-build-sid-rootfs.md`：构建 sid rootfs 与 RAM 安装器
- `docs/tutorial/03-trial-switch.md`：试飞与自动回退
- `docs/tutorial/04-grub-pc-serial.md`：换 grub-pc，适配无 VGA
- `docs/tutorial/05-migrate-to-transition-partition.md`：迁移到过渡分区
- `docs/tutorial/06-single-partition.md`：单分区提交与扩容
- `docs/pitfalls.md`：踩坑记录，只记有意义的

## 脚本

`scripts/` 下按原始部署布局组织，脚本之间的相对引用（`$BUILD/scripts/...`）与仓库结构一致，`BUILD` 默认是 `/home/admin/reinstall`，换成自己的构建目录即可。脚本里引用的用户名（`admin`）、主机名（`debian-vm`）、共享挂载点（`/mnt/shareN`）、旧系统 UUID（`@@OLD_UUID@@`）要换成自己环境的。部分脚本含平台特定逻辑（virtiofs 共享、平台注入的用户和密钥），复用前先读一遍。

    scripts/
      installer/          RAM 安装器的 init 与配置
      sid-trial/          syslinux 试飞机制（arm/commit/rollback/earlyflip/定时器）
      rehearsal/          嵌套虚拟机彩排编排
      migrate/            grub 换装彩排、迁移与单分区提交
      phase0-*.sh         备份与装包
      phase1-build-*.sh   构建 rootfs 与 RAM 安装器
      sid-setup.sh        新系统 chroot 配置
      sid-trial-setup.sh  把试飞脚本装进 rootfs 与 initrd
      customize-hook.sh   mmdebstrap 的 chroot hook
      parity.sh           对齐清单采集
      kernel-recon.sh     只读侦察示例

## 安全边界

- 不访问、不修改 virtiofs 共享里的任何内容；fstab 里只建挂载点，不写数据。
- 每一步破坏性操作前都先有只读验收，验收通过才重启。
- 无 console 的机器上，任何改动引导链的动作先用 qemu 只读打开真盘验证。

## 代价与风险

- 旧系统分区在落盘时被缩到保留大小，ext4 只缩不放，回滚回去的旧系统可用的本地盘变小（本次从 512GiB 缩到 32GiB）；迁移完成后旧分区最终删除。
- RAM 安装器是唯一没有现成工具兜底的部分，靠彩排和每步失败后的磁盘状态表控制。
- 有两类失败机制够不着：syslinux 加载不了内核或 initrd、内核在 init 运行前硬挂起。两者都需要平台强制重启，且重启后多半仍撞同一组合（见踩坑 13）。
- 提交条目不带 `panic=`，提交后内核级 panic 或硬挂起不会自动重启（见踩坑 16）。
- sid 是滚动发行版，没有安全支持，偶发损坏包；`@snapshots` 子卷就是为此准备的，构建脚本默认装了 snapper，不需要的话从 `INCLUDE` 里去掉。
- 平台监控组件（vmagent、node_exporter 等）是否在新系统重建，取决于平台的管理需求，本方案默认不装；绑定旧内核 ABI 的预编译内核外模块（FUSE 模块之类）默认不重建，新内核 ABI 不同且通常没有源码。

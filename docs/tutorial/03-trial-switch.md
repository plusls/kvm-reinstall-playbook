# 03 试飞与自动回退

目标：在没有 console 的机器上，让"切换到新系统"这件事在任何失败路径下都能自动回到旧系统。这是整个方案里风险最高的一步，机制都在这里。

## 为什么要试飞

切换只能靠重启，重启的落点由引导器决定。如果没有 console，一个起不来的新系统意味着机器失联，只能靠平台强制重启，而强制重启多半还会撞上同一组合。所以切换必须满足：失败自动回退，且回退不依赖新系统里的任何东西。

## syslinux 状态机

syslinux 没有 grub 的"下次启动一次性条目"，下一次启动进哪里只由 `syslinux.cfg` 的 `DEFAULT` 一行决定。所以一次性语义由脚本自己维护：

| 状态 | DEFAULT | LABEL sid 的 APPEND | 含义 |
| --- | --- | --- | --- |
| 未试飞 | linux | 没有这一块 | 只有旧系统 |
| 已武装 | linux | 带 `sid.trial=1` | 条目已写好但默认还是旧系统 |
| 试飞中 | sid | 带 `sid.trial=1` | arm 刚写完、还没重启的状态 |
| 已提交 | sid | 不带 | commit 之后，不再被自动翻回 |

## 自动回退的三个机制

1. earlyflip：内核命令行带 `sid.trial=1` 的每次启动，initramfs 的 earlyflip 脚本（装在 init-premount，btrfs 与 ext4 模块已载入、根还没挂的时候）第一件事就是把 `DEFAULT` 翻回 linux。这个保证的前提是旧分区能挂载（脚本要挂上旧系统的 ext4 分区才能改 cfg）：在旧分区可挂载的前提下，试飞期间无论发生什么（根挂不上、内核 panic、hung task、systemd 起不来、有人重启、断电、宿主机强制重启），下一次启动的落点都是旧系统。
2. panic=15：试飞条目带 `panic=15 hung_task_panic=1`，initramfs 和内核级别的失败都会在 15 秒后自动重启，而 earlyflip 早已把 DEFAULT 翻回。
3. 定时器：新系统起来了但 SSH 连不上时，机器不会自己重启；sid 里的 `sid-trial.timer` 在开机 15 分钟后触发 `sid-trial-flip.service`（rollback 加 `systemctl reboot --force`）强制重启回旧系统。

commit 条目故意不带 `panic=`：initramfs 阶段的失败由救援脚本（`/scripts/panic/` 下）翻回旧系统并重启；代价是提交后内核级 panic 或硬挂起不自动重启，这是方案接受的残余风险（见踩坑 13、16）。

## 流程

1. kexec 试飞（不碰引导器）：`sid-trial-arm --kexec` 把 sid 的内核与 initrd 拷到旧系统 `/boot/sid/`，用 `kexec -l` 加载后 `systemctl kexec` 进入新系统。验证新内核、新 initrd、btrfs 根、静态网络、SSH、共享挂载。验证完直接 `reboot` 回旧系统。kexec 是一次性的，不消费任何引导器状态。注意：kexec 期间不要运行 `sid-trial-commit`，它会把 syslinux 的默认条目也切成 sid，跳过后面的真实引导试飞。
2. syslinux 试飞（真实引导路径）：`sid-trial-arm` 备份当前 `syslinux.cfg` 为 `syslinux.cfg.pre-trial`，重建试飞条目并把 `DEFAULT` 切到 sid，重启。earlyflip 生效后，不 commit 的任何重启都会回到旧系统。
3. 提交或回滚：
   - 验证通过后在 sid 里 `sudo sid-trial-commit`：把 `LABEL sid` 改写成提交条目（去掉 `sid.trial=1`），`DEFAULT` 留在 sid，并 `systemctl stop sid-trial.timer`（不停的话当前会话的 cmdline 仍带 `sid.trial=1`，15 分钟后定时器会把刚提交的 DEFAULT 翻回去，见踩坑 11）。
   - 想回旧系统：`sudo sid-trial-rollback` 只把 `DEFAULT` 改回 linux，重启即回。

## 失败路径对照

    kexec 试飞 ──失败/重启──▶ 旧系统
    落盘 ──中途失败/重启──▶ 旧系统（分区可能已缩小，系统完好）
    syslinux 试飞 ──earlyflip 在挂根之前翻回 DEFAULT──▶
        根挂不上 / panic / hung task ──panic=15 自动重启──▶ 旧系统
        起来了但 SSH 不通 ──15 分钟后定时器强制重启──▶ 旧系统
        旧分区找不到或挂不上 ──earlyflip 无法翻回，下一次启动仍进 sid──▶ 需要平台侧介入
        SSH 进去 commit ──▶ sid 成为默认

手工保底：从任一侧挂载旧分区，把 `/boot/syslinux.cfg` 首行改成 `DEFAULT linux`，`sync` 后重启。这条不依赖新系统里的任何脚本和单元。

## 脚本

- `scripts/sid-trial-setup.sh`：把机制装进 sid-root 并重新生成 initrd。
- `scripts/sid-trial/sid-trial-arm`：武装试飞条目或 kexec 试飞。
- `scripts/sid-trial/sid-trial-commit` / `sid-trial-rollback`：提交与回滚。
- `scripts/sid-trial/initramfs-earlyflip` / `initramfs-rescue`：initramfs 阶段的翻回与救援。
- `scripts/sid-trial/sid-trial.timer` / `sid-trial-flip.service`：15 分钟定时器。
- `scripts/sid-trial/sid-trial-sync-boot` / `zz-sid-boot-sync`：内核升级后把新内核同步到 `/boot/sid/`，保持条目形态。

Ubuntu 侧的 arm/rollback 脚本要先装到旧系统的 `/home/admin/reinstall/bin/`（arm、rollback、sid-trial-lib.sh、sid-trial.conf 四个文件），文档里的 `sudo sid-trial-arm` 才敲得到；不装就用绝对路径调用。

彩排时这些机制逐条验证过：预检拒绝、落盘、kexec、真实引导，以及四种失败回退（坏 UUID 的试飞形态、坏 UUID 的提交形态、内核文件缺失、试飞后不提交直接重启）。

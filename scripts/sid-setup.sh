#!/bin/bash
# 在 mmdebstrap 的目标树里以 chroot 执行（root），把 sid 配成与旧系统对齐、首次启动即可接管网络和 SSH 的状态。
# 种子文件由 customize-hook.sh 放在 /tmp/seed：authorized_keys 与 ssh_host_* 私钥/公钥。
# 试飞脚本、initramfs 的 earlyflip 与救援脚本、试飞定时器单元都不在这里，属于切换机制那一步（见 docs/tutorial/02-build-sid-rootfs.md）。
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# ---------- DNS：去掉 systemd-resolved，静态 resolv.conf 由 oneshot 单元在每次启动时写入 ----------
# mmdebstrap 在构建结束时无条件删除 /etc/resolv.conf，所以不能把它当普通文件留在树里。
for p in systemd-resolved libnss-resolve; do
  if dpkg-query -W -f '${db:Status-Status}' "$p" 2>/dev/null | grep -q '^installed$'; then
    apt-get purge -y "$p"
  fi
done
cat > /etc/systemd/system/static-resolv-conf.service <<'EOT'
[Unit]
Description=Write static /etc/resolv.conf (systemd-resolved is not used on this VM)
DefaultDependencies=no
# 根在内核命令行上是 ro，由 systemd-remount-fs 按 fstab 重新挂成 rw。本单元关掉了默认依赖，与它之间没有隐式顺序，
# 不写这一行的话会随机地赶在重挂之前运行，写 /etc/resolv.conf 时报 Read-only file system（彩排的嵌套虚拟机里实际撞到过）
After=systemd-remount-fs.service
Before=network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
# 示例地址（TEST-NET-1），按旧系统 /etc/resolv.conf 的实际取值替换
ExecStart=/bin/sh -c 'printf "nameserver 192.0.2.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf'

[Install]
WantedBy=sysinit.target
EOT
systemctl enable static-resolv-conf.service

# ---------- 身份：用户名 admin、密码 admin；uid/gid 沿用旧用户的 1001（virtiofs 共享的权限按数字映射） ----------
# 主机名与旧系统和 /etc/hosts 保持一致（按目标机器实际主机名填写）
echo debian-vm > /etc/hostname
cat > /etc/hosts <<'EOT'
127.0.0.1 localhost
::1 ip6-localhost ip6-loopback
fe00::0 ip6-localnet
ff00::0 ip6-mcastprefix
ff02::1 ip6-allnodes
ff02::2 ip6-allrouters
127.0.1.1 debian-vm
EOT

groupadd -g 1001 admin
# 注意：/home 之后会被 @home 子卷覆盖，RAM 安装器负责把这里生成的 /home 内容搬进 @home。
useradd -u 1001 -g 1001 -m -s /bin/bash admin
echo 'admin:admin' | chpasswd
install -d -o admin -g admin -m 700 /home/admin/.ssh
install -o admin -g admin -m 600 /tmp/seed/authorized_keys /home/admin/.ssh/authorized_keys
echo 'admin ALL=(ALL:ALL) NOPASSWD:ALL' > /etc/sudoers.d/admin
chmod 440 /etc/sudoers.d/admin

# ---------- SSH：沿用旧 host key（known_hosts 不变）与仅密钥登录 ----------
for f in /tmp/seed/ssh_host_*; do
  case "$f" in
    *.pub) install -m 644 "$f" /etc/ssh/ ;;
    *)     install -m 600 "$f" /etc/ssh/ ;;
  esac
done
# 新版 OpenSSH 的 postinst 自己还会生成一份 mldsa44-ed25519 host key，旧系统里没有这种密钥；只保留种子里的三对，保持与旧系统一致
for f in /etc/ssh/ssh_host_*; do
  case "${f##*/}" in
    ssh_host_rsa_key|ssh_host_rsa_key.pub|ssh_host_ecdsa_key|ssh_host_ecdsa_key.pub|ssh_host_ed25519_key|ssh_host_ed25519_key.pub) ;;
    *) rm -f "$f" ;;
  esac
done
cat > /etc/ssh/sshd_config.d/20-parity.conf <<'EOT'
PasswordAuthentication no
KbdInteractiveAuthentication no
EOT

# ---------- 网络：静态地址，示例取值（TEST-NET-1），按旧系统 cidata bootcmd 的实际值替换；网卡名依赖内核命令行里的 net.ifnames=0 ----------
cat > /etc/systemd/network/10-eth0.network <<'EOT'
[Match]
Name=eth0

[Network]
Address=192.0.2.10/24
Gateway=192.0.2.1
DNS=192.0.2.1
DNS=8.8.8.8
EOT
systemctl enable systemd-networkd.service systemd-networkd-wait-online.service

# ---------- fstab：根为 btrfs 三个子卷，UUID 由 RAM 安装器落盘时替换；virtiofs 共享按平台下发的 tag 与挂载点填写 ----------
# 示例按 10 个共享平铺到 /mnt/shareN，可写共享用 defaults，只读共享用 ro；nofail 保证共享不可用时不影响启动
cat > /etc/fstab <<'EOT'
UUID=@@BTRFS_UUID@@  /            btrfs     noatime,compress=zstd:1,discard=async,subvol=@          0 0
UUID=@@BTRFS_UUID@@  /home        btrfs     noatime,compress=zstd:1,discard=async,subvol=@home      0 0
UUID=@@BTRFS_UUID@@  /.snapshots  btrfs     noatime,compress=zstd:1,discard=async,subvol=@snapshots 0 0
share1	/mnt/share1	virtiofs	defaults,nofail	0	0
share2	/mnt/share2	virtiofs	defaults,nofail	0	0
share3	/mnt/share3	virtiofs	ro,nofail	0	0
share4	/mnt/share4	virtiofs	ro,nofail	0	0
share5	/mnt/share5	virtiofs	defaults,nofail	0	0
share6	/mnt/share6	virtiofs	ro,nofail	0	0
share7	/mnt/share7	virtiofs	defaults,nofail	0	0
share8	/mnt/share8	virtiofs	defaults,nofail	0	0
share9	/mnt/share9	virtiofs	ro,nofail	0	0
share10	/mnt/share10	virtiofs	defaults,nofail	0	0
EOT
# 只建挂载点目录，不写入任何内容；共享内容本身不归本机管
install -d /.snapshots /mnt/share1 /mnt/share2 /mnt/share3 /mnt/share4 /mnt/share5 \
  /mnt/share6 /mnt/share7 /mnt/share8 /mnt/share9 /mnt/share10

# ---------- sysctl：旧系统生效清单里非发行版默认的那几项 ----------
cat > /etc/sysctl.d/90-parity.conf <<'EOT'
vm.max_map_count = 1048576
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.rp_filter = 2
net.ipv6.conf.all.use_tempaddr = 2
net.ipv6.conf.default.use_tempaddr = 2
EOT

# ---------- 时区、locale、键盘 ----------
ln -sf /usr/share/zoneinfo/Etc/UTC /etc/localtime
echo Etc/UTC > /etc/timezone
echo 'LANG=C.UTF-8' > /etc/default/locale
printf 'XKBMODEL="pc105"\nXKBLAYOUT="us"\nXKBOPTIONS=""\nBACKSPACE="guess"\n' > /etc/default/keyboard

# ---------- 服务 ----------
# 新版 openssh 默认改用 ssh.socket 激活；这里沿用旧系统的 ssh.service 常驻方式，二选一避免抢 22 端口
systemctl disable ssh.socket 2>/dev/null || true
systemctl enable ssh.service serial-getty@ttyS0.service static-resolv-conf.service
# qemu-guest-agent.service 在这个版本里是 static 单元（没有 [Install]），systemctl enable 只回一句 static 而不建链接；手工挂到 multi-user.target
ln -sfn /usr/lib/systemd/system/qemu-guest-agent.service /etc/systemd/system/multi-user.target.wants/qemu-guest-agent.service
if [ -e /usr/lib/systemd/systemd-timesyncd ]; then
  systemctl enable systemd-timesyncd.service
else
  echo 'WARN: systemd-timesyncd not present, skip'
fi

# ---------- 收尾与自检（构建失败要在这里暴露，不要留到开机） ----------
apt-get clean
test -s /etc/machine-id || : > /etc/machine-id
echo '--- verify: enabled units（qemu-guest-agent 会是 static，真正生效的是下一行列出的 wants 链接）'
systemctl is-enabled ssh.service systemd-networkd.service systemd-networkd-wait-online.service \
  qemu-guest-agent.service serial-getty@ttyS0.service static-resolv-conf.service 2>&1 || true
ls /etc/systemd/system/multi-user.target.wants/ | grep -E 'qemu-guest-agent|ssh.service' || true
echo '--- verify: nsswitch hosts'
grep -E '^hosts' /etc/nsswitch.conf || true
echo '--- verify: ssh host keys'
ls -l /etc/ssh/ | grep ssh_host | awk '{print $1, $9}'
echo '--- verify: apt sources'
# sources.list.d 可能是空目录，通配符不展开时 grep 会因文件不存在返回 2，pipefail 下要兜住
grep -hvE '^\s*(#|$)' /etc/apt/sources.list /etc/apt/sources.list.d/* 2>/dev/null | head -5 || true
echo '--- verify: user and kernel'
getent passwd admin
dpkg-query -W -f '${Package} ${Version}\n' linux-image-amd64 2>/dev/null | head -1
ls -l /boot/ | grep -E 'vmlinuz|initrd' | awk '{print $5, $9}'

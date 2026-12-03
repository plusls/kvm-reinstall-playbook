#!/bin/bash
# 阶段 0 对齐清单采集(远端只读)
# 旧系统的用户名这里是 admin（占位），按目标机器的实际用户名改。
echo '## boot files md5'; md5sum /boot/syslinux.cfg /boot/ldlinux.sys /boot/ldlinux.c32 /boot/vmlinuz /boot/initrd.img
echo '## user'; id admin; getent passwd admin; echo "groups(gid 1001)=$(getent group | awk -F: '$4==1001{printf "%s ",$1}')"; getent group sudo | cut -d: -f1-3
echo '## time/locale'; timedatectl show -p Timezone --value; cat /etc/timezone 2>/dev/null; cat /etc/default/locale 2>/dev/null; locale 2>/dev/null | head -3; grep -vE '^\s*(#|$)' /etc/default/keyboard 2>/dev/null
echo '## hostname/hosts'; cat /etc/hostname; cat /etc/hosts
echo '## fstab'; cat /etc/fstab
echo '## resolv'; cat /etc/resolv.conf
echo '## mount.virtiofs'; ls -la /sbin/mount.virtiofs /usr/sbin/mount.virtiofs 2>&1; dpkg -S /usr/sbin/mount.virtiofs /sbin/mount.virtiofs 2>&1
echo '## enabled unit files'; systemctl list-unit-files --state=enabled --no-legend | awk '{print $1}' | tr '\n' ' '; echo
echo '## listening sockets'; ss -ltnup | awk 'NR>1{print $1,$5,$7}' | cut -c1-100
echo '## sysctl custom'; grep -hvE '^\s*(#|$)' /etc/sysctl.d/*.conf /etc/sysctl.conf 2>/dev/null | head -40
echo '## root listing'; ls -la /; echo; ls -la /usr/local/bin /root 2>&1 | head -30
echo '## pkg count'; dpkg-query -W -f '.\n' | wc -l
echo '## apt auto-upgrades'; grep -hvE '^\s*(#|$)' /etc/apt/apt.conf.d/20auto-upgrades 2>/dev/null
echo '## docker etc'; ls -la /etc/docker 2>&1; cat /etc/docker/daemon.json 2>/dev/null
echo '## cloud-init'; cloud-init status 2>&1; ls /var/lib/cloud/instance/ 2>&1 | head -8
echo '## sshd drop-ins'; grep -rhvE '^\s*(#|$)' /etc/ssh/sshd_config.d/ 2>/dev/null
echo '## block'; swapon --show; lsblk -f

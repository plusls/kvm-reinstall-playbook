#!/bin/bash
# 只读侦察:内核来源与模块归属
KR=$(uname -r)
echo '## uname'; uname -a; cat /proc/version_signature 2>&1
echo '## kernel pkgs'; dpkg -l | awk '/^ii +(linux-image|linux-modules|linux-headers|linux-generic|linux-signed|linux-firmware|linux-restricted)/{print $2,$3}'
echo '## md5 vmlinuz vs pkg'; md5sum /boot/vmlinuz; grep -E "vmlinuz-$KR\$" /var/lib/dpkg/info/linux-image-$KR*.md5sums 2>&1
echo '## module files on disk not owned by linux-modules pkg'
comm -23 <(find /lib/modules/$KR -name '*.ko*' | sort) <(dpkg -L linux-modules-$KR 2>/dev/null | grep '\.ko' | sort) | head -20
echo '## extra dirs / dkms'
ls -d /lib/modules/$KR/extra /lib/modules/$KR/updates /lib/modules/$KR/weak-updates /lib/modules/$KR/third-party 2>&1
dkms status 2>&1 | head -5
echo '## module config'
grep -rhvE '^\s*(#|$)' /etc/modules-load.d /etc/modules 2>/dev/null
ls /etc/modprobe.d/; grep -rhvE '^\s*(#|$)' /etc/modprobe.d 2>/dev/null | head -20
echo '## lsmod'; lsmod | awk 'NR>1{print $1}' | tr '\n' ' '; echo
echo '## loaded module owner packages'
for m in $(lsmod | awk 'NR>1{print $1}'); do modinfo -n "$m" 2>/dev/null; done | xargs -r dpkg -S 2>/dev/null | awk -F: '{print $1}' | sort | uniq -c
echo '## loaded modules not owned by any package'
for m in $(lsmod | awk 'NR>1{print $1}'); do p=$(modinfo -n "$m" 2>/dev/null); [ -n "$p" ] && ! dpkg -S "$p" >/dev/null 2>&1 && echo "$m -> $p"; done
echo '## taint/livepatch'; ls /sys/kernel/livepatch 2>&1; echo tainted=$(cat /proc/sys/kernel/tainted)
echo '## apt sources'; ls -la /etc/apt/sources.list.d/; grep -hvE '^\s*(#|$)' /etc/apt/sources.list.d/* 2>/dev/null | head -30
echo '## ldlinux.sys blocks'; debugfs -R 'blocks /boot/ldlinux.sys' /dev/vda1 2>/dev/null

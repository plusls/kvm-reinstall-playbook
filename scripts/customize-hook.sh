#!/bin/sh
# mmdebstrap customize 钩子（在宿主机上以 root 运行）：$1 = 目标根目录。
# 把种子文件拷进目标树，chroot 执行 sid-setup.sh，最后清掉种子（私钥不留在成品里）。
set -eu
T="$1"
B=/home/admin/reinstall
install -d -m 700 "$T/tmp/seed"
install -m 600 "$B/tmp/inputs/authorized_keys" "$T/tmp/seed/"
for f in "$B"/tmp/inputs/ssh_host_*; do install -m 600 "$f" "$T/tmp/seed/"; done
install -m 755 "$B/scripts/sid-setup.sh" "$T/tmp/sid-setup.sh"
chroot "$T" /usr/bin/env -i \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  HOME=/root TERM=dumb DEBIAN_FRONTEND=noninteractive \
  /bin/bash /tmp/sid-setup.sh
rm -rf "$T/tmp/seed" "$T/tmp/sid-setup.sh"

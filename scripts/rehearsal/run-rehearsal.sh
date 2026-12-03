#!/bin/bash
# 阶段 2：嵌套虚拟机彩排（在远端 Ubuntu 上以 root 执行）。设计与场景含义见 docs/tutorial/02-build-sid-rootfs.md。
# 所有产物与日志都在 $BUILD/rehearsal 下；只写这个目录和 /tmp，不碰真实的 vda，也不进入任何 virtiofs 挂载点。
#
# 用法：bash run-rehearsal.sh <子命令>...
#   prep                            生成彩排资产（幂等；FORCE=1 时重建）：
#                                   变体 rootfs guest-root（彩排 UUID 的试飞机制、DHCP 网络、彩排登录密钥）、
#                                   彩排安装产物 installer/、负例安装产物 installer-neg/（保留区止于 high 盘上 ldlinux.sys 之前，只给 r0 用）、
#                                   假旧盘 img/old.qcow2（正常盘）与 img/old-high.qcow2（r0 的负例盘）
#   vm-start | vm-stop | vm-reset   启停嵌套虚拟机（qemu monitor 在 127.0.0.1:4444；vm-start 可以带一个盘镜像路径，默认 img/old.qcow2）
#   r0     负例：安装器几何的保留区止于盘上 ldlinux.sys 之前（img/old-high.qcow2 + installer-neg/）→ 安装器在预检阶段拒绝，盘不被改动，重启回到旧系统
#   r1     落盘：安装器跑完自动回到旧系统；ldlinux.sys、引导扇区、syslinux.cfg 未动，分区表保留磁盘标识，btrfs 干净，@home 就位
#   r2     kexec 试飞进 sid；不提交，定时器 15 分钟后强制重启回旧系统
#   r3     syslinux 试飞进 sid（earlyflip 翻回 DEFAULT），不提交直接重启回旧系统；
#          再武装并 commit，重启仍是 sid 且定时器被跳过；rollback 后重启回旧系统
#   r4a    负例：试飞条目 + 根 UUID 不存在 → earlyflip 已翻回，panic=15 自动重启回旧系统
#   r4b    负例：提交条目 + 根 UUID 不存在 → 救援脚本翻回并重启回旧系统
#   r5     负例：KERNEL 指向不存在的文件 → 记录 syslinux 6.04 的实际行为（残余风险的依据），事后离线修复假盘
#   all    prep、vm-start（负例盘）、r0、vm-start（正常盘）、r1 r2 r3 r4a r4b r5、vm-stop 依次执行
# r3 依赖 r1（已落盘），r4a、r4b、r5 依赖 r3 留下的 /boot/sid 内核副本和 syslinux.cfg.pre-trial；整套按 r0 → r5 的顺序跑。
# 结果追加到 log/report.txt（每个场景一行），逐项断点在 log/<场景>.log，串口日志在 log/serial.log，最近一次运行结束时的退出码在 log/run.done。
set -uo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

BUILD=/home/admin/reinstall
SRC=$BUILD/scripts
RH=$BUILD/rehearsal
GR=$RH/guest-root
LOG=$RH/log
RPT=$LOG/report.txt
KEY=$RH/ssh/id_rehearsal
IMG=$RH/img
SSH_PORT=2222
MON_PORT=4444
HTTP_PORT=8080

mkdir -p "$LOG" "$RH/ssh" "$IMG"
trap 'echo $? > "$LOG/run.done"' EXIT
ts() { date -u +%FT%TZ; }
conf_get() { sed -n "s/^$1=//p" "$2"; }
rc_uuid()  { conf_get OLD_UUID "$RH/sid-trial.conf"; }

# ---------- 嵌套虚拟机里的命令（旧系统与 sid 都登录为 admin，管理命令走 sudo） ----------
SSH_OPTS=(-i "$KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8 -o BatchMode=yes)
g() { ssh "${SSH_OPTS[@]}" admin@127.0.0.1 "$@"; }   # 丢掉输出用，退出码即远端命令的结果
q() { g "$@" 2>/dev/null | tr -d '\r'; }              # 取远端输出
# 让嵌套立刻重启或换内核的命令（systemctl reboot、systemctl kexec、sid-trial-arm）用它，不要用 g：动作生效的同时对端的 sshd 连同整个内核一起消失，
# 外层这条 TCP 连接的对端再也不会发来 FIN 或退出状态，ssh 就会一直等下去，既没有输出也不会超时。第二次整跑时 r1 就挂在这里：
# 安装器 27 秒跑完、重启回旧系统又起了 7 分钟，脚本却停在那条对端已经不在了的 ssh 上。超时（或连接被切断）只说明命令没能正常返回，
# 嵌套到底切没切走由随后的 wait_down、wait_reboot 用新的连接判定。
g_cutoff() { timeout 30 ssh "${SSH_OPTS[@]}" admin@127.0.0.1 "$@"; }

# ---------- 嵌套是否活着：一切都以 probe 为准 ----------
# 存活探测不能让 ssh 自己决定等多久：嵌套重启或换内核的那几秒里，qemu 的用户网络照样把 TCP 连接接下来，对端却已经没有 sshd，
# 这条连接停在等服务端的版本串上，ConnectTimeout 管不到这一段，ssh 会一直挂着（第三次整跑时 r0 的 wait_down 发出的第一条 g true 就这样挂了 6 分钟，
# wait_down 自己的时限也成了摆设）。所以外面套一层硬超时：12 秒内连不上或没应答，一律按不通算。
probe()     { timeout 12 ssh "${SSH_OPTS[@]}" admin@127.0.0.1 true; }
wait_up()   { local t=$1 s=$SECONDS; while (( SECONDS - s < t )); do if probe 2>/dev/null; then return 0; fi; sleep 5; done; return 1; }
wait_down() { local t=$1 s=$SECONDS; while (( SECONDS - s < t )); do if ! probe 2>/dev/null; then return 0; fi; sleep 3; done; return 1; }
# 等定时器触发的强制重启（要等十几分钟，超出 wait_down 的上限）：$1 = 重启前的 boot_id，$2 = 最多等多少秒。
# 不按“先看见 SSH 断开”来判定：sid 的 systemctl reboot --force 几乎是瞬间关机，嵌套从关机到旧系统的 sshd 重新接受连接只有十几秒，
# 轮询间隔稍长就会看漏，然后一直等一个已经发生过的断开（第一次整跑时就是这样漏掉的，机器其实早已回到旧系统）；以 boot_id 换了新的为准。
# 每次读 boot_id 之前先 probe：重启窗口里的 q 同样可能挂住。
wait_reboot() {
  local t=$2 s=$SECONDS bid
  while (( SECONDS - s < t )); do
    if probe 2>/dev/null; then
      bid=$(q 'cat /proc/sys/kernel/random/boot_id')
      if [ -n "$bid" ] && [ "$bid" != "$1" ]; then return 0; fi
    fi
    sleep 5
  done
  return 1
}

rootfs_type() { q 'findmnt -n -o FSTYPE /'; }
cmdline()     { q 'cat /proc/cmdline'; }
uptime_s()    { q 'cut -d" " -f1 /proc/uptime' | cut -d. -f1; }
# 旧系统上直接读 syslinux.cfg；sid 上跑 guest-root 里自带的助手 rehearsal-cat-oldcfg.sh（prep 写进去的），由它把 vda1 临时挂起来读
cfg_old()     { q 'cat /boot/syslinux.cfg'; }
cfg_sid()     { q 'sudo /usr/local/lib/sid-trial/rehearsal-cat-oldcfg.sh'; }
first_line()  { head -n 1 <<<"$1"; }
kv()          { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }
# 从 `debugfs -c -R "stat /boot/ldlinux.sys"` 的输出里取 ldlinux.sys 占用的物理块（文件系统内块号）：EXTENTS 段里 "(起-止):物理起-物理止" 取物理起和物理止，"(n):物理块" 取那一块，"ETB*" 是索引块不算。
# 文件通常只有一个连续的段；有多个段时按全部段的块号取最小和最大（预检脚本 scripts/installer/init 只拿各段的末块跟保留区比，多段时同样只会更保守地拒绝）
ldlinux_extent_ends() { sed -n '/^EXTENTS:/,$p' | tr ' ' '\n' | sed -n -e 's/^([0-9]*):\([0-9][0-9]*\)$/\1/p' -e 's/^([0-9]*-[0-9]*):\([0-9][0-9]*\)-\([0-9][0-9]*\)$/\1\n\2/p'; }
ldlinux_last_block()  { ldlinux_extent_ends | sort -n | tail -n 1; }
ldlinux_first_block() { ldlinux_extent_ends | sort -n | head -n 1; }
# 引导链锚点的两项现读（在嵌套里、vda1 挂着的状态下只读访问）：ldlinux.sys 的最高物理块、vda1 首扇区（引导扇区）的 md5
ld_where()    { q 'sudo debugfs -c -R "stat /boot/ldlinux.sys" /dev/vda1 2>/dev/null' | ldlinux_last_block; }
vbr_md5()     { q 'sudo dd if=/dev/vda1 bs=512 count=1 status=none | md5sum' | cut -d' ' -f1; }

mark_serial() { wc -l < "$LOG/serial.log" > "$RH/serial.mark" 2>/dev/null || echo 0 > "$RH/serial.mark"; }
# 上一次 mark_serial 之后串口日志新增的内容（去掉 \r 与串口输出里的 NUL）
serial_new()  { tail -n +$(( $(cat "$RH/serial.mark") + 1 )) "$LOG/serial.log" 2>/dev/null | tr -d '\r\000' | grep -av '^$'; }

# ---------- 断言与报告 ----------
SC=; SLOG=/dev/null; NPASS=0; NFAIL=0
log()   { echo "  $*" | tee -a "$SLOG"; }
ok()    { NPASS=$((NPASS + 1)); log "PASS $*"; }
bad()   { NFAIL=$((NFAIL + 1)); log "FAIL $*"; }
eq()    { local d=$1 want=$2 got=$3; if [ "$got" = "$want" ]; then ok "$d"; else bad "$d（期望 [$want]，实际 [$got]）"; fi; }
# 文本断言都用 herestring：写成 printf ... | grep -q 的话，grep -q 一匹配就退出会让 printf 吃 SIGPIPE，
# pipefail 下管道状态变成 141，断言会随文本长度随机误报
has()   { local d=$1 t=$2 p=$3; if grep -qF -- "$p" <<<"$t"; then ok "$d"; else bad "$d（文本里没有 [$p]）"; fi; }
lacks() { local d=$1 t=$2 p=$3; if grep -qF -- "$p" <<<"$t"; then bad "$d（文本里不应有 [$p]）"; else ok "$d"; fi; }

start_scenario() { SC=$1; SLOG=$LOG/$1.log; NPASS=0; NFAIL=0; : > "$SLOG"; log "===== $SC start $(ts)"; }
end_scenario() {
  if [ "$NFAIL" = 0 ]; then
    echo "$SC PASS（$NPASS 项断言）$(ts)" >> "$RPT"; echo "== $SC PASS（$NPASS 项断言）"
  else
    echo "$SC FAIL（$NPASS 项通过，$NFAIL 项失败）$(ts)" >> "$RPT"; echo "== $SC FAIL（$NPASS 项通过，$NFAIL 项失败，细节在 log/$SC.log）"
  fi
}
dump_serial() { log "--- 串口日志最近 25 行（log/serial.log）"; printf '%s\n' "$(serial_new | tail -n 25)" | sed 's/^/    | /' | tee -a "$SLOG"; }

# ---------- 嵌套虚拟机进程管理 ----------
vm_running() { [ -f "$RH/qemu.pid" ] && kill -0 "$(cat "$RH/qemu.pid")" 2>/dev/null; }
port_busy()  { timeout 1 bash -c ": >/dev/tcp/127.0.0.1/$1" 2>/dev/null; }
vm_start() {
  local img=${1:-$IMG/old.qcow2}
  if vm_running; then echo "qemu 已在运行（pid $(cat "$RH/qemu.pid")）"; return 0; fi
  [ -c /dev/kvm ] || { echo "没有 /dev/kvm，嵌套虚拟化不可用"; return 1; }
  [ -f "$img" ] || { echo "没有 $img，先跑 prep"; return 1; }
  local port
  for port in "$SSH_PORT" "$MON_PORT"; do
    if port_busy "$port"; then echo "端口 $port 已被占用（上次的 qemu 还在跑？）"; return 1; fi
  done
  : > "$LOG/serial.log"
  qemu-system-x86_64 -enable-kvm -cpu host -smp 4 -m 6G \
    -drive "file=$img,if=virtio,format=qcow2" \
    -nic "user,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22,model=virtio-net-pci" \
    -display none -serial "file:$LOG/serial.log" -monitor "tcp:127.0.0.1:$MON_PORT,server,nowait" \
    -daemonize -pidfile "$RH/qemu.pid" || { echo "qemu 启动失败"; return 1; }
  echo "qemu 已启动（pid $(cat "$RH/qemu.pid")，盘 ${img#"$RH"/}，127.0.0.1:$SSH_PORT 转发到嵌套的 22，串口日志 log/serial.log）"
}
# 给 qemu monitor 发一条命令（外层没有 nc，用 bash 的 /dev/tcp 当 fd 3：命令写进 fd 3，再读最多 2 秒回应后断开）
vm_mon() { { printf '%s\n' "$1" >&3; timeout 2 cat <&3 >/dev/null; } 3<>"/dev/tcp/127.0.0.1/$MON_PORT" 2>/dev/null; }
vm_stop() {
  if vm_running; then
    vm_mon quit; local i=0
    while vm_running && (( i < 20 )); do sleep 1; i=$((i + 1)); done
    if vm_running; then kill "$(cat "$RH/qemu.pid")" 2>/dev/null; sleep 1; fi
  fi
  rm -f "$RH/qemu.pid"; httpd_stop
  echo "qemu 已停止"
}
# 让嵌套重启并等 SSH 回来；$1 = SSH 回来的超时秒数
reboot_and_wait() {
  g_cutoff 'sudo systemctl reboot' >/dev/null 2>&1
  wait_down 60
  wait_up "${1:-300}"
}
# 当前必须停在旧系统（ext4 根），否则后面的断言没有意义（多半是上一个场景没收尾）
ensure_old() {
  if ! vm_running; then bad "嵌套虚拟机没有在运行，先 vm-start（或跑 all）"; return 1; fi
  if ! wait_up 180; then bad "嵌套虚拟机的 SSH 连不上，现场见 log/serial.log 的末尾"; return 1; fi
  local fs; fs=$(rootfs_type)
  if [ "$fs" != ext4 ]; then bad "此刻应该停在旧系统（ext4 根），实际根文件系统是 [$fs]，后续断言没有意义"; return 1; fi
  return 0
}
# 把 Ubuntu 侧的试飞脚本（arm、rollback 连同 lib 和彩排 conf）推到嵌套里的 ~/reinstall/bin
push_bin() {
  tar -C "$GR/usr/local/lib/sid-trial" -cf - . | g 'mkdir -p /home/admin/reinstall/bin && tar -C /home/admin/reinstall/bin -xf -' || bad '推送 Ubuntu 侧试飞脚本失败'
}
# 在嵌套的旧系统上运行 sid-trial-arm 并把它的输出逐行记进场景日志。arm 以 systemctl kexec/reboot 收尾，成功时 SSH 被直接切断或一直挂到 g_cutoff 的超时，退出码不可靠；
# 失败时它又什么都不说就退出，所以成败由调用方随后的落点断言判定，这里记下输出是为了失败时能在日志里看到它停在哪一步
run_arm() {
  local out; out=$(g_cutoff "sudo /home/admin/reinstall/bin/sid-trial-arm $*" 2>&1 | tr -d '\r')
  printf '%s\n' "$out" | sed 's/^/    | /' >> "$SLOG"
}
# 在嵌套里运行一条会正常返回的 sid-trial 脚本（commit、rollback），同样把输出逐行记进场景日志并返回它的退出码。
# 这两个脚本失败时会说明原因，不记下来就只剩一句"失败"，只能再起一遍嵌套手工复现（第二次整跑时 r3 的 commit 就是这样）
run_tool() {
  local out rc
  out=$(g "sudo $*" 2>&1 | tr -d '\r'); rc=$?
  printf '%s\n' "$out" | sed 's/^/    | /' >> "$SLOG"
  return "$rc"
}
# 把一份安装产物目录经回环 HTTP 送到嵌套里；$1 = 产物目录（$RH/installer 或 $RH/installer-neg）
httpd_start() {
  if [ -f "$RH/httpd.pid" ] && kill -0 "$(cat "$RH/httpd.pid")" 2>/dev/null; then return 0; fi
  nohup python3 -m http.server "$HTTP_PORT" --bind 127.0.0.1 --directory "$1" > "$LOG/httpd.log" 2>&1 &
  echo $! > "$RH/httpd.pid"; sleep 1
}
httpd_stop() { if [ -f "$RH/httpd.pid" ]; then kill "$(cat "$RH/httpd.pid")" 2>/dev/null; rm -f "$RH/httpd.pid"; fi; }

# r0 与 r1 的公共前半段：把安装产物经 qemu 的用户网络送进嵌套（嵌套里的 10.0.2.2 就是外层的回环地址），核对 sha256，kexec 装载并切过去，
# 等安装器结束、强制重启、SSH 回来。$1 = 等 SSH 回来的秒数，$2 = 安装产物目录。成功返回 0；失败时失败的那条断言已经记过，返回 1，调用方直接收尾。
kexec_into_installer() {
  local dir=$2
  httpd_start "$dir"
  log "把安装器内核与 initrd（${dir#"$RH"/}/，initrd $(ls -l --block-size=M "$dir/initrd-installer.img" | awk '{print $5}')）拉进嵌套，要几分钟"
  if g 'cd /tmp && rm -f initrd-installer.img vmlinuz && curl -fsS -o initrd-installer.img http://10.0.2.2:8080/initrd-installer.img && curl -fsS -o vmlinuz http://10.0.2.2:8080/vmlinuz'; then
    ok "安装产物已下载进嵌套的 /tmp"
  else
    bad "嵌套里下载安装产物失败（httpd 日志在 log/httpd.log）"; httpd_stop; return 1
  fi
  eq "嵌套里两份文件的 sha256 与构建产物一致" "$(grep -E ' (initrd-installer.img|vmlinuz)$' "$dir/SHA256SUMS" | sort)" "$(q 'cd /tmp && sha256sum initrd-installer.img vmlinuz' | sort)"

  mark_serial
  log "kexec 装载安装器并切过去；之后嵌套在内存里的安装器上运行一会儿，过程记在串口日志 log/serial.log；此刻 $(ts)"
  g_cutoff 'sudo kexec -l /tmp/vmlinuz --initrd=/tmp/initrd-installer.img --append="console=tty0 console=ttyS0,115200n8" && sudo systemctl kexec' >/dev/null 2>&1 || true
  if wait_down 120; then ok "kexec 之后嵌套的 SSH 断开，进入安装器"; else bad "kexec 之后 SSH 没有断开"; httpd_stop; return 1; fi
  if wait_up "$1"; then ok "安装器结束后嵌套自动重启并恢复 SSH"; else bad "安装器启动后 $(( $1 / 60 )) 分钟内没有恢复 SSH"; dump_serial; httpd_stop; return 1; fi
  httpd_stop
  return 0
}

# ---------- syslinux.cfg 的公共片段 ----------
# 旧条目的 APPEND 与生产旧系统同一形状（initrd= 参数、root=UUID=、net.ifnames=0、rootfstype=ext4、两个 console）
old_append() { echo "ro initrd=/boot/initrd.img root=UUID=$(rc_uuid) net.ifnames=0 rootfstype=ext4 console=tty0 console=ttyS0,115200n8"; }
# LABEL linux 块：缩进怪癖照生产原样（SAY 前两个空格，LABEL 前一个空格）。prep 写进假盘的 cfg 与 r4、r5 手写的 cfg 都用它
old_boot_block() {
  cat <<EOF
  SAY Now booting the kernel from SYSLINUX...
 LABEL linux
  KERNEL /boot/vmlinuz
  INITRD /boot/initrd.img
  APPEND $(old_append)
EOF
}

# ---------- prep：彩排资产 ----------
prep() {
  if [ -f "$RH/.prep-done" ] && [ "${FORCE:-0}" != 1 ]; then echo "prep 已完成，跳过（要重建加 FORCE=1）"; return 0; fi
  echo "===== prep start $(ts)"
  local c
  for c in qemu-system-x86_64 qemu-img sfdisk mke2fs extlinux losetup udevadm mksquashfs python3; do
    command -v "$c" > /dev/null || { echo "外层缺 $c"; return 1; }
  done
  [ -f /usr/lib/EXTLINUX/mbr.bin ] || { echo "缺 /usr/lib/EXTLINUX/mbr.bin（syslinux-common）"; return 1; }
  [ -d "$BUILD/sid-root/etc" ] || { echo "没有 $BUILD/sid-root，先跑阶段 1"; return 1; }
  [ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -C sid-rehearsal -f "$KEY" || return 1

  # 1) 彩排配置。UUID 只在第一次生成，重跑 prep（不带 FORCE）时沿用，免得已有的假盘和配置对不上号
  if [ ! -f "$RH/sid-trial.conf" ] || [ "${FORCE:-0}" = 1 ]; then
    printf '# 彩排用试飞配置：OLD_UUID 是假盘里 ext4 的 UUID（run-rehearsal.sh 的 prep 生成），其余与生产的 sid-trial.conf 相同\nOLD_UUID=%s\nOLD_DEV=/dev/vda1\nNEW_DEV=/dev/vda2\n' "$(cat /proc/sys/kernel/random/uuid)" > "$RH/sid-trial.conf" || return 1
    cat > "$RH/installer.conf" <<'EOF' || return 1
# 彩排用安装器几何：12GiB 假盘（25165824 扇区），落盘时 ext4 保留前 8GiB（16777216 扇区），其余约 4GiB 给 btrfs
DISK=vda
OLD_DEV=/dev/vda1
NEW_DEV=/dev/vda2
TOTAL_SECTORS=25165824
PART_START=2048
KEEP_SECTORS=16777216
NEW_START=16779264
BTRFS_LABEL=debian-rehearsal
MOUNT_OPTS=noatime,compress=zstd:1,discard=async
EOF
  fi
  local uuid total part keep start
  uuid=$(rc_uuid); total=$(conf_get TOTAL_SECTORS "$RH/installer.conf"); part=$(conf_get PART_START "$RH/installer.conf")
  keep=$(conf_get KEEP_SECTORS "$RH/installer.conf"); start=$(conf_get NEW_START "$RH/installer.conf")
  echo "--- 彩排几何：假盘 ext4 的 UUID=$uuid，盘 $total 扇区；落盘后 vda1=$keep 扇区，vda2 自扇区 $start 起"

  # 2) 变体 rootfs = sid-root 的拷贝 + 彩排专用的四样东西（试飞机制的 conf 换成彩排 UUID、网络改成 DHCP、追加彩排登录密钥、sid 侧读旧 syslinux.cfg 的助手脚本），再按彩排 UUID 装上同一套试飞机制（这一步会重新生成 initrd）
  if [ ! -d "$GR" ] || [ "${FORCE:-0}" = 1 ]; then
    echo "--- 拷 sid-root 成 guest-root"
    rm -rf "$GR"
    cp -a "$BUILD/sid-root" "$GR" || { echo "拷 sid-root 失败"; return 1; }
  fi
  install -m 644 "$RH/sid-trial.conf" "$GR/usr/local/lib/sid-trial/sid-trial.conf" || return 1
  cat > "$GR/etc/systemd/network/10-eth0.network" <<'EOF' || return 1
[Match]
Name=eth0

[Network]
DHCP=yes
EOF
  # sid 侧读旧系统 syslinux.cfg 的助手（cfg_sid 用）：以 root 运行，借 sid-trial-lib.sh 的 with_syslinux_boot 把 vda1 临时挂起来读一遍。
  # 不往嵌套的 /tmp 里推脚本：旧系统的 /tmp 在 ext4 的 vda1 上，sid 的 /tmp 在 btrfs 的 @ 里，是两套文件，在 Ubuntu 上写进 /tmp 的东西进了 sid 就看不到了
  cat > "$GR/usr/local/lib/sid-trial/rehearsal-cat-oldcfg.sh" <<'EOF' || return 1
#!/bin/bash
# 彩排专用（只有彩排的 guest-root 里有这个文件）：在 sid 侧打印旧 Ubuntu 的 syslinux.cfg；回调拿到的参数是旧系统 /boot 目录的路径
. /usr/local/lib/sid-trial/sid-trial-lib.sh
cat_oldcfg() { cat "$1/syslinux.cfg"; }
with_syslinux_boot cat_oldcfg
EOF
  chmod 755 "$GR/usr/local/lib/sid-trial/rehearsal-cat-oldcfg.sh" || return 1
  if ! grep -qF "$(cut -d' ' -f2 "$KEY.pub")" "$GR/home/admin/.ssh/authorized_keys"; then
    cat "$KEY.pub" >> "$GR/home/admin/.ssh/authorized_keys" || return 1
  fi
  echo "--- 给变体树装试飞机制并重新生成 initrd"
  TREE="$GR" CONF="$RH/sid-trial.conf" DONE="$LOG/trial-setup-variant.done" bash "$SRC/sid-trial-setup.sh" > "$LOG/prep-trial-setup.log" 2>&1 \
    || { echo "变体树的 sid-trial-setup 失败，日志末尾："; tail -n 25 "$LOG/prep-trial-setup.log"; return 1; }

  # 3) 彩排安装产物：sqfs 取自 guest-root（所以新系统里是 DHCP、彩排 UUID 的试飞机制），几何取彩排 conf
  echo "--- 生成彩排安装产物"
  rm -rf "$RH/installer" "$RH/installer-neg"
  TREE="$GR" CONF="$RH/installer.conf" OUT="$RH/installer" bash "$SRC/phase1-build-installer.sh" > "$LOG/prep-installer.log" 2>&1 \
    || { echo "彩排安装产物构建失败，日志末尾："; tail -n 25 "$LOG/prep-installer.log"; return 1; }

  # 4) 假旧盘：正常盘一块（r1 起用），负例盘一块（r0 用）；造法与两者的区别见下面的 build_fake_disk
  build_fake_disk "$IMG/old.qcow2" low || return 1
  build_fake_disk "$IMG/old-high.qcow2" high || return 1

  # 5) 负例安装产物（只给 r0 用）：与 installer/ 同一棵树、同一套 init，只把几何里的保留区换成"恰好止于 high 盘上 ldlinux.sys 的最小块之前"。
  # 负例不能靠 extlinux 把 ldlinux.sys 放到保留区外来造：落点由内核的块分配决定，同一套 prep 前后两次跑，它在全尺寸假盘上先后落到过第 2665770 块和第 99854 块（保留区 0..2097151 块），
  # 树里多一个几百字节的文件就能翻到另一边去。所以改成把边界挪到落点旁边：ldlinux.sys 在第 ld_start..ld_end 块，保留区就是 0..ld_start-1 块，
  # 安装器预检走的仍是同一条比较（末块 ≥ 保留区块数就拒绝），考的也正是"差几块就放行"的那条边。
  local ld_start ld_end keep_neg new_start_neg
  ld_start=$(cat "$IMG/old-high.ldlinux-start" 2>/dev/null); ld_end=$(cat "$IMG/old-high.ldlinux-end" 2>/dev/null)
  case "$ld_start$ld_end" in ''|*[!0-9]*) echo "读不到 high 盘上 ldlinux.sys 的块位置（build_fake_disk 没写出 img/old-high.ldlinux-start、-end）"; return 1 ;; esac
  keep_neg=$(( ld_start * 8 )); new_start_neg=$(( part + keep_neg ))
  # 除了保留区之外的字段照抄 installer.conf，免得两份几何各改各的
  printf '# 彩排用安装器几何（r0 的负例，prep 生成）：与 installer.conf 只差保留区，KEEP_SECTORS 取到 high 盘上 ldlinux.sys 的最小块（第 %s 块，文件占第 %s-%s 块）之前\nDISK=vda\nOLD_DEV=/dev/vda1\nNEW_DEV=/dev/vda2\nTOTAL_SECTORS=%s\nPART_START=%s\nKEEP_SECTORS=%s\nNEW_START=%s\nBTRFS_LABEL=%s\nMOUNT_OPTS=%s\n' \
    "$ld_start" "$ld_start" "$ld_end" "$total" "$part" "$keep_neg" "$new_start_neg" "$(conf_get BTRFS_LABEL "$RH/installer.conf")" "$(conf_get MOUNT_OPTS "$RH/installer.conf")" > "$RH/installer-neg.conf" || return 1
  echo "--- 生成负例安装产物（保留区 $keep_neg 扇区，即第 0..$(( ld_start - 1 )) 块；ldlinux.sys 在它的外面，第 $ld_start-$ld_end 块）"
  rm -rf "$RH/installer-neg"
  TREE="$GR" CONF="$RH/installer-neg.conf" OUT="$RH/installer-neg" bash "$SRC/phase1-build-installer.sh" > "$LOG/prep-installer-neg.log" 2>&1 \
    || { echo "负例安装产物构建失败，日志末尾："; tail -n 25 "$LOG/prep-installer-neg.log"; return 1; }

  ls -l --block-size=M "$IMG/old.qcow2" "$IMG/old-high.qcow2" "$RH/installer/rootfs.sqfs" "$RH/installer/initrd-installer.img" "$RH/installer-neg/rootfs.sqfs" "$RH/installer-neg/initrd-installer.img" | awk '{print $5, $NF}'
  ts > "$RH/.prep-done"
  echo "===== prep done $(ts)"
}

# 造一块假旧盘并转成 qcow2 存到 $1；$2 = low 造正常盘（r1 起用），high 造 r0 的负例盘。
# 共同的形状：12GiB 裸盘，MBR 单 ext4 分区，内容取自 guest-root，syslinux 按 d2vm 的方式装引导（mke2fs、写 mbr.bin、extlinux --install）。
# 分区从 $part 扇区起、到离盘尾 33 个扇区处结束：真机的盘被平台扩容后，cloud-init 的 growpart 把 vda1 撑成了这个形状（见 installer.conf），那 33 个扇区不属于任何分区；
# 假盘照此留出同样的尾巴，安装器"原始形态"的判定才算被真形状考过。
#
# 两种盘只差装 extlinux 时文件系统有多大：
# - low：按真机的来历造。真机的 ldlinux.sys 落在远低于保留区边界的块上（d2vm 造小镜像时装好引导，之后盘被平台扩容，再由 growpart 在线扩大了文件系统）。
#   所以 low 先按保留区大小（这里 8GiB，与真机上安装器的保留区同构）建文件系统、灌内容、装 extlinux，再在线扩到整个分区（扩容只新增块组，不搬动已有的块）。
#   文件系统建出来只有保留区那么大，ldlinux.sys 必然落在里面；r1 的安装器把文件系统缩回这个大小，也就不会搬它。这一步省不掉：
#   resize2fs 缩容会搬动新边界以上的块，ldlinux.sys 一旦跟着搬家，引导扇区里写死的起始扇区就对不上了，旧系统再也起不来（见 scripts/installer/init 预检处的说明）。
# - high：一块普通的全尺寸假盘。ldlinux.sys 落在哪由 extlinux 运行时的块分配决定，这里不做要求，只把它占用的最小块和最大块记到 img/old-high.ldlinux-start、-end；
#   r0 的负例是把安装器的保留区挪到这串块之前来造的，见 prep 第 5 步。
build_fake_disk() {
  local out=$1 mode=$2 raw=$IMG/build.raw mnt=$RH/mnt loop ver rc i uuid total part keep p1size blocks blk blk0
  uuid=$(rc_uuid); total=$(conf_get TOTAL_SECTORS "$RH/installer.conf"); part=$(conf_get PART_START "$RH/installer.conf"); keep=$(conf_get KEEP_SECTORS "$RH/installer.conf")
  # 分区的扇区数折成 4k 块：p1size / 8（除不尽时向下取整，文件系统比分区小几个扇区，和真机上"文件系统略小于分区"的关系一样）
  p1size=$(( total - part - 33 )); blocks=$(( p1size / 8 ))
  if [ "$mode" = low ]; then blocks=$(( keep / 8 )); fi
  echo "--- 造假旧盘（$mode，文件系统先按 $blocks 块建）"
  rm -f "$raw"; truncate -s $(( total * 512 )) "$raw" || { echo "truncate 假盘失败"; return 1; }
  printf 'label: dos\nunit: sectors\n\nstart=%s, size=%s, type=83, bootable\n' "$part" "$p1size" | sfdisk -q --no-reread "$raw" > /dev/null || { echo "sfdisk 写假盘分区表失败"; return 1; }
  dd if=/usr/lib/EXTLINUX/mbr.bin of="$raw" bs=440 count=1 conv=notrunc status=none || { echo "写 mbr.bin 失败"; return 1; }
  mke2fs -q -F -t ext4 -b 4096 -L oldroot -U "$uuid" -E "offset=$(( part * 512 )),nodiscard" "$raw" "$blocks" || { echo "mke2fs 失败"; return 1; }
  loop=$(losetup -f --show -P "$raw") || { echo "losetup 失败"; return 1; }
  for i in 1 2 3 4 5 6 7 8 9 10; do [ -b "${loop}p1" ] && break; sleep 0.5; done
  mkdir -p "$mnt"
  if ! mount "${loop}p1" "$mnt"; then echo "挂载假盘失败"; losetup -d "$loop"; return 1; fi
  cp -a "$GR/." "$mnt/"; rc=$?
  # 旧系统这个角色的 fstab 只留它自己的根，形状照抄真机旧 Ubuntu 的根条目（backup/etc.tar.gz 里的 /etc/fstab；那里的 virtiofs 行省去，嵌套里没有对应设备）。
  # 这条根条目不能省：内核命令行带 ro，根由 systemd-remount-fs 按 fstab 重新挂成 rw，fstab 为空时根一直是只读，
  # logind、timesyncd、wtmpdb 等早期单元会全部启动失败（第一次运行时就是这样，误当成了 sid 树的问题）。
  # 落盘后的 sid 用的是 sqfs 里那份 fstab（占位符已由安装器替换），不受这里影响
  printf 'UUID=%s / ext4 errors=remount-ro 0 1\n' "$uuid" > "$mnt/etc/fstab" || rc=1
  # 与生产旧系统同构的 /boot：扁平命名的内核与 initrd 普通文件、同构的 syslinux.cfg
  ver=$(cd "$mnt/boot" && ls vmlinuz-*-amd64 | sort -V | tail -n 1); ver=${ver#vmlinuz-}
  install -m 644 "$mnt/boot/vmlinuz-$ver" "$mnt/boot/vmlinuz" && install -m 644 "$mnt/boot/initrd.img-$ver" "$mnt/boot/initrd.img" || rc=1
  { echo 'DEFAULT linux'; old_boot_block; } > "$mnt/boot/syslinux.cfg" || rc=1
  sync
  echo "===== 假盘（$mode）" >> "$LOG/prep-extlinux.log"
  extlinux --install "$mnt/boot" >> "$LOG/prep-extlinux.log" 2>&1 || { echo "extlinux --install 失败，见 log/prep-extlinux.log"; rc=1; }
  sync
  if [ "$mode" = low ]; then
    resize2fs "${loop}p1" >> "$LOG/prep-extlinux.log" 2>&1 || { echo "在线扩容假盘文件系统失败，见 log/prep-extlinux.log"; rc=1; }
    sync
  fi
  blk0=$(debugfs -c -R "stat /boot/ldlinux.sys" "${loop}p1" 2>/dev/null | ldlinux_first_block)
  blk=$(debugfs -c -R "stat /boot/ldlinux.sys" "${loop}p1" 2>/dev/null | ldlinux_last_block)
  { echo "ldlinux.sys 占用第 $blk0-$blk 块；保留区 0..$(( keep / 8 - 1 )) 块"; ls -l "$mnt/boot" | grep -E 'ldlinux|syslinux|vmlinuz|initrd'; } >> "$LOG/prep-extlinux.log"
  echo "ldlinux.sys 占用第 $blk0-$blk 块；安装器的保留区 0..$(( keep / 8 - 1 )) 块"
  case $mode in
    # low 的前提当场核对，不成立就不往下走：否则 r1 的落盘前提是空的。high 的落点不设前提，读不出来由 prep 第 5 步报错
    low)  [ -n "$blk" ] && [ "$blk" -lt $(( keep / 8 )) ] || { echo "正常假盘的 ldlinux.sys 不在保留区内（最高块 [$blk]）"; rc=1; } ;;
    # 落点文件先删掉：这一次读不出来时，prep 第 5 步不能拿到上一次留下的旧值
    high) rm -f "$IMG/old-high.ldlinux-start" "$IMG/old-high.ldlinux-end"
          if [ -n "$blk0" ] && [ -n "$blk" ]; then printf '%s\n' "$blk0" > "$IMG/old-high.ldlinux-start"; printf '%s\n' "$blk" > "$IMG/old-high.ldlinux-end"; fi ;;
  esac
  umount "$mnt"; losetup -d "$loop"
  if [ "$rc" != 0 ]; then echo "填充假盘（$mode）时有步骤失败"; rm -f "$raw"; return 1; fi
  qemu-img convert -f raw -O qcow2 "$raw" "$out" || { echo "qcow2 转换失败"; rm -f "$raw"; return 1; }
  rm -f "$raw"
}

# ---------- R0：负例，ldlinux.sys 落在保留区之外 ----------
# 预检里的守卫考的盘：这种盘一缩容，ldlinux.sys 就会被 resize2fs 搬走，旧 Ubuntu 再也起不来，所以安装器必须在动手之前拒绝。
# 盘是 prep 造的 img/old-high.qcow2，配的是负例安装产物 installer-neg/：它的保留区止于这块盘上 ldlinux.sys 的最小块之前（几何怎么来的见 prep 第 5 步）。
r0() {
  start_scenario r0
  ensure_old || { end_scenario; return; }

  # 先确认这块盘确实在负例几何的保留区之外、而且此刻能正常引导，再记下各项指纹
  local kb=$(( $(conf_get KEEP_SECTORS "$RH/installer-neg.conf") / 8 )) sf0 ld_md5 vbr0 blk0 blkcnt0
  sf0=$(q 'sudo sfdisk -d /dev/vda')
  ld_md5=$(q 'sudo md5sum /boot/ldlinux.sys' | cut -d' ' -f1)
  vbr0=$(vbr_md5); blk0=$(ld_where); blkcnt0=$(q 'sudo dumpe2fs -h /dev/vda1 2>/dev/null' | sed -n 's/^Block count: *//p')
  if [ -n "$ld_md5" ] && [ -n "$vbr0" ] && [ -n "$blk0" ] && [ -n "$blkcnt0" ] && [ "$blk0" -ge "$kb" ]; then
    ok "负例盘就位：ldlinux.sys 占据到第 $blk0 块，在负例几何的保留区（0..$(( kb - 1 )) 块）之外"
  else
    bad "当前这块盘配负例几何不是 r0 要的负例（ldlinux.sys 最高块 [$blk0]，保留区上限 $(( kb - 1 )) 块）：要用 img/old-high.qcow2 启动嵌套，且 img/old-high.ldlinux-* 与 installer-neg.conf 是同一轮 prep 写的"; end_scenario; return
  fi

  kexec_into_installer 300 "$RH/installer-neg" || { end_scenario; return; }

  # 落点必须还是旧系统，而且安装器是在预检阶段、还没动盘的时候退出的
  eq "被拒绝之后自动重启，落点是旧系统（ext4 根）" ext4 "$(rootfs_type)"
  local ilog; ilog=$(q 'cat /var/log/reinstall-install.log'); printf '%s\n' "$ilog" > "$LOG/r0-install.log"
  has "安装日志里有预检被拒的记录" "$ilog" "!!! 失败（阶段：preflight）"
  has "拒绝的理由是 ldlinux.sys 超出保留区" "$ilog" "ldlinux.sys 占据到第 $blk0 块，超出保留区"
  lacks "安装日志里没有走到缩小 ext4" "$ilog" "ext4 已缩到"
  lacks "安装日志里没有完成标记" "$ilog" "全部完成"

  # 盘必须和 kexec 之前一模一样
  eq "分区表与之前逐字相同" "$sf0" "$(q 'sudo sfdisk -d /dev/vda')"
  eq "没有出现 vda2" no "$(q 'if [ -b /dev/vda2 ]; then echo yes; else echo no; fi')"
  eq "ext4 的块数没变" "$blkcnt0" "$(q 'sudo dumpe2fs -h /dev/vda1 2>/dev/null' | sed -n 's/^Block count: *//p')"
  eq "ldlinux.sys 的 md5 和块位置都没变" "$ld_md5 $blk0" "$(q 'sudo md5sum /boot/ldlinux.sys' | cut -d' ' -f1) $(ld_where)"
  eq "引导扇区（vda1 首扇区）逐字节没变" "$vbr0" "$(vbr_md5)"
  end_scenario
}

# ---------- R1：落盘 ----------
r1() {
  start_scenario r1
  ensure_old || { end_scenario; return; }

  # 落盘前记下回滚锚点的指纹
  local part keep total start ld_md5 cfg_md5 sf0 labelid blk0 vbr0
  part=$(conf_get PART_START "$RH/installer.conf"); keep=$(conf_get KEEP_SECTORS "$RH/installer.conf")
  total=$(conf_get TOTAL_SECTORS "$RH/installer.conf"); start=$(conf_get NEW_START "$RH/installer.conf")
  ld_md5=$(q 'sudo md5sum /boot/ldlinux.sys' | cut -d' ' -f1)
  cfg_md5=$(q 'md5sum /boot/syslinux.cfg' | cut -d' ' -f1)
  sf0=$(q 'sudo sfdisk -d /dev/vda')
  labelid=$(printf '%s\n' "$sf0" | sed -n 's/^label-id: *//p')
  blk0=$(ld_where); vbr0=$(vbr_md5)
  if [ -n "$ld_md5" ] && [ -n "$cfg_md5" ] && [ -n "$labelid" ] && [ -n "$blk0" ] && [ -n "$vbr0" ]; then
    ok "落盘前读到锚点：ldlinux.sys md5=$ld_md5（最高块 $blk0），引导扇区 md5=$vbr0，syslinux.cfg md5=$cfg_md5，磁盘标识 $labelid"
  else
    bad "落盘前读不到 ldlinux.sys、引导扇区、syslinux.cfg 或分区表，假盘没造好？"; end_scenario; return
  fi

  kexec_into_installer 900 "$RH/installer" || { end_scenario; return; }

  # 落点必须还是旧系统：ext4 根
  eq "回到的系统根文件系统是 ext4（旧 Ubuntu 角色）" ext4 "$(rootfs_type)"
  local ilog; ilog=$(q 'cat /var/log/reinstall-install.log'); printf '%s\n' "$ilog" > "$LOG/r1-install.log"
  has "旧系统上的 /var/log/reinstall-install.log 有完成标记" "$ilog" "全部完成"
  lacks "安装日志里没有失败标记" "$ilog" "!!!"

  # 分区表：vda1 缩到 KEEP、仍是 bootable；vda2 从 NEW_START 到盘尾；磁盘标识不变；没有第三个分区
  local sf1; sf1=$(q 'sudo sfdisk -d /dev/vda'); printf '%s\n' "$sf1" >> "$SLOG"
  eq "分区表：vda1 起点仍是 $part" "$part" "$(sf_attr "$sf1" /dev/vda1 start)"
  eq "分区表：vda1 缩到 $keep 扇区" "$keep" "$(sf_attr "$sf1" /dev/vda1 size)"
  eq "分区表：vda1 仍是 bootable" 1 "$(printf '%s\n' "$sf1" | grep '^/dev/vda1 :' | grep -c bootable)"
  eq "分区表：vda2 从 $start 扇区起" "$start" "$(sf_attr "$sf1" /dev/vda2 start)"
  eq "分区表：vda2 占到盘尾" "$(( total - start ))" "$(sf_attr "$sf1" /dev/vda2 size)"
  eq "分区表：一共只有 vda1、vda2 两个分区" 2 "$(printf '%s\n' "$sf1" | grep -c '^/dev/vda[0-9]* :')"
  eq "分区表：磁盘标识还是 $labelid" "$labelid" "$(printf '%s\n' "$sf1" | sed -n 's/^label-id: *//p')"

  # 回滚锚点没被动过：文件内容之外，ldlinux.sys 的位置和引导扇区也要原样（缩容搬动 ldlinux.sys 时引导扇区里的指针不会跟着变，旧系统就起不来了）
  eq "ldlinux.sys 的 md5 没变" "$ld_md5" "$(q 'sudo md5sum /boot/ldlinux.sys' | cut -d' ' -f1)"
  eq "ldlinux.sys 还在原来的块上（resize2fs 没有搬动它）" "$blk0" "$(ld_where)"
  eq "引导扇区（vda1 首扇区）逐字节没变" "$vbr0" "$(vbr_md5)"
  eq "syslinux.cfg 的 md5 没变" "$cfg_md5" "$(q 'md5sum /boot/syslinux.cfg' | cut -d' ' -f1)"
  eq "ext4 文件系统缩到了 $(( keep / 8 )) 个 4k 块" "$(( keep / 8 ))" "$(q 'sudo dumpe2fs -h /dev/vda1 2>/dev/null' | sed -n 's/^Block count: *//p')"

  # vda2：干净的 btrfs，卷标正确（旧系统这个角色取自 sid-root，带 btrfs-progs）
  if g 'sudo btrfs check /dev/vda2 >/dev/null 2>&1'; then ok "btrfs check /dev/vda2 通过（返回 0）"; else bad "btrfs check /dev/vda2 没通过"; fi
  eq "vda2 是 btrfs、卷标 $(conf_get BTRFS_LABEL "$RH/installer.conf")" "btrfs $(conf_get BTRFS_LABEL "$RH/installer.conf")" "$(q "sudo blkid -o value -s TYPE /dev/vda2 | tr '\n' ' '; sudo blkid -o value -s LABEL /dev/vda2")"

  # 新根的内容：fstab 占位符已替换；@home 里有 admin 的家目录和公钥；@ 里的 /home 已清空
  local buuid out
  buuid=$(q 'sudo blkid -o value -s UUID /dev/vda2')
  g 'cat > /tmp/chk-newroot.sh' <<'EOS' || bad '写 /tmp/chk-newroot.sh 失败'
# 只读挂载 vda2 的 @ 与 @home，打印 r1 要断言的事实。$1 = vda2 的 UUID
mkdir -p /mnt/chk
if ! mount -o ro,subvol=@ /dev/vda2 /mnt/chk; then echo "mount-at-failed"; exit 0; fi
echo "fstab-btrfs=$(grep -c btrfs /mnt/chk/etc/fstab)"
echo "fstab-newuuid=$(grep -c "^UUID=$1 " /mnt/chk/etc/fstab)"
echo "fstab-placeholder=$(grep -c '@@' /mnt/chk/etc/fstab)"
echo "at-home-entries=$(ls -A /mnt/chk/home | wc -l)"
echo "at-trial-timer=$(readlink /mnt/chk/etc/systemd/system/timers.target.wants/sid-trial.timer)"
echo "at-earlyflip-mode=$(stat -c %a /mnt/chk/etc/initramfs-tools/scripts/init-premount/zz-sid-trial-earlyflip)"
umount /mnt/chk
if ! mount -o ro,subvol=@home /dev/vda2 /mnt/chk; then echo "mount-home-failed"; exit 0; fi
echo "home-owner=$(stat -c '%U %G %a' /mnt/chk/admin)"
if [ -s /mnt/chk/admin/.ssh/authorized_keys ]; then echo "home-key=ok"; else echo "home-key=missing"; fi
echo "subvols=$(btrfs subvolume list /mnt/chk | awk '{print $NF}' | sort | paste -sd' ')"
umount /mnt/chk
EOS
  out=$(q "sudo sh /tmp/chk-newroot.sh $buuid"); printf '%s\n' "$out" >> "$SLOG"
  eq "@ 里的 fstab：三条 btrfs 行都换成了新 UUID $buuid" 3 "$(kv "$out" fstab-newuuid)"
  eq "@ 里的 fstab：没有残留的 @@ 占位符" 0 "$(kv "$out" fstab-placeholder)"
  eq "@ 里的 /home 已清空（家目录搬进了 @home）" 0 "$(kv "$out" at-home-entries)"
  eq "新根的试飞定时器 wants 链接指向 /etc/systemd/system/sid-trial.timer" /etc/systemd/system/sid-trial.timer "$(kv "$out" at-trial-timer)"
  eq "新根里 earlyflip 脚本的权限是 755" 755 "$(kv "$out" at-earlyflip-mode)"
  has "@home 里的 admin 家目录属主是 admin、权限 700" "$out" "home-owner=admin admin 700"
  eq "@home 里 admin 的 authorized_keys 非空" ok "$(kv "$out" home-key)"
  eq "btrfs 里有 @、@home、@snapshots 三个子卷" "@ @home @snapshots" "$(kv "$out" subvols)"
  end_scenario
}
# sfdisk -d 输出里某个分区某一项的取值；各列按最大值右对齐，所以不能直接匹配整行文本
sf_attr() { printf '%s\n' "$1" | grep "^$2 :" | sed -n "s/.*[ ,]$3= *\([^,]*\).*/\1/p"; }

# ---------- R2：kexec 试飞 + 定时器 ----------
r2() {
  start_scenario r2
  ensure_old || { end_scenario; return; }
  push_bin

  mark_serial
  local t0 bid; t0=$(date -u +%s)
  run_arm --kexec
  if wait_down 120; then ok "arm --kexec 之后 SSH 断开"; else bad "arm --kexec 之后 SSH 没有断开"; end_scenario; return; fi
  if wait_up 300; then ok "kexec 之后恢复了 SSH"; else bad "kexec 之后 5 分钟内没有恢复 SSH"; dump_serial; end_scenario; return; fi
  eq "kexec 之后跑在 btrfs 根上（sid）" btrfs "$(rootfs_type)"
  has "内核命令行是试飞形态（带 sid.trial=1）" "$(cmdline)" "sid.trial=1"
  eq "试飞定时器在计时" active "$(q 'systemctl is-active sid-trial.timer')"
  local cfg; cfg=$(cfg_sid); printf '%s\n' "$cfg" >> "$SLOG"
  eq "kexec 试飞不改 syslinux.cfg：DEFAULT 仍是 linux" "DEFAULT linux" "$(first_line "$cfg")"
  lacks "kexec 试飞之前 syslinux.cfg 里还没有 LABEL sid 块" "$cfg" "LABEL sid"
  bid=$(q 'cat /proc/sys/kernel/random/boot_id')
  if [ -z "$bid" ]; then bad "在 sid 上读不到 boot_id，无法判定定时器有没有触发重启，后续断言没有意义"; end_scenario; return; fi
  log "sid 试飞中且未提交，等定时器（开机 15 分钟）把它强制重启回旧系统；此刻 $(ts)"

  if wait_reboot "$bid" 1300; then ok "未提交的试飞：定时器到期后机器自己重启并回到可登录状态（arm 之后 $(( $(date -u +%s) - t0 )) 秒）"; else bad "等了 22 分钟也没等到定时器触发重启"; end_scenario; return; fi
  eq "定时器重启后落点是旧系统（ext4 根）" ext4 "$(rootfs_type)"
  eq "重启后 syslinux.cfg 的 DEFAULT 仍是 linux" "DEFAULT linux" "$(first_line "$(cfg_old)")"
  local up; up=$(uptime_s)
  if [ -n "$up" ] && (( up < 900 )); then ok "uptime 只有 ${up} 秒，确实是刚重启的"; else bad "uptime 是 [$up] 秒，不像刚重启"; fi
  log "从 arm 到落回旧系统共 $(( $(date -u +%s) - t0 )) 秒"
  end_scenario
}

# ---------- R3：syslinux 试飞、提交、回滚、再武装 ----------
r3() {
  start_scenario r3
  ensure_old || { end_scenario; return; }
  push_bin
  local cfg cl

  # (a) arm 加重启：进 sid 试飞，earlyflip 已经把 DEFAULT 翻回 linux
  mark_serial
  run_arm
  wait_down 60
  if wait_up 300; then ok "(a) arm 加重启后恢复了 SSH"; else bad "(a) 第一次 syslinux 试飞：5 分钟内没有恢复 SSH"; dump_serial; end_scenario; return; fi
  eq "(a) 跑在 btrfs 根上（sid 试飞）" btrfs "$(rootfs_type)"
  has "(a) 内核命令行是试飞形态（带 sid.trial=1）" "$(cmdline)" "sid.trial=1"
  has "(a) 串口日志里有 earlyflip 在 initramfs 阶段翻转 DEFAULT 的记录" "$(serial_new)" "sid-trial-earlyflip"
  cfg=$(cfg_sid); printf '%s\n' "$cfg" >> "$SLOG"
  eq "(a) 试飞启动之后 syslinux.cfg 的 DEFAULT 已经是 linux（earlyflip 生效）" "DEFAULT linux" "$(first_line "$cfg")"
  has "(a) syslinux.cfg 的 LABEL sid 是试飞形态（带 sid.trial=1）" "$cfg" "sid.trial=1"
  eq "(a) 试飞定时器在计时" active "$(q 'systemctl is-active sid-trial.timer')"

  # (b) commit 后重启：仍是 sid，条目不再带试飞标记和 panic=，定时器被条件跳过
  if run_tool sid-trial-commit; then ok "(b) sid-trial-commit 执行成功"; else bad "(b) sid-trial-commit 失败（它的输出见上面带 | 的行）"; end_scenario; return; fi
  cfg=$(cfg_sid); printf '%s\n' "$cfg" >> "$SLOG"
  eq "(b) commit 后 DEFAULT 是 sid" "DEFAULT sid" "$(first_line "$cfg")"
  lacks "(b) commit 后的 LABEL sid 不带 sid.trial=1" "$cfg" "sid.trial=1"
  lacks "(b) commit 后的 LABEL sid 不带 panic=（留给救援脚本用）" "$cfg" "panic="
  has "(b) commit 后的 LABEL sid 仍按 subvol=@ 挂根" "$cfg" "rootflags=subvol=@"
  mark_serial
  if reboot_and_wait 300; then ok "(b) commit 后重启恢复了 SSH"; else bad "(b) commit 后重启：5 分钟内没有恢复 SSH"; dump_serial; end_scenario; return; fi
  eq "(b) commit 后重启仍进 sid（btrfs 根）" btrfs "$(rootfs_type)"
  cl=$(cmdline)
  has "(b) 提交条目的命令行按 subvol=@ 挂根" "$cl" "rootflags=subvol=@"
  lacks "(b) 提交条目的命令行不带 sid.trial=1" "$cl" "sid.trial=1"
  lacks "(b) 提交条目的命令行不带 panic=" "$cl" "panic="
  lacks "(b) 这次启动里没有 earlyflip 的动作" "$(serial_new)" "sid-trial-earlyflip"
  eq "(b) 提交条目的启动里试飞定时器被条件跳过（inactive）" inactive "$(q 'systemctl is-active sid-trial.timer')"

  # (c) rollback 后重启：回到旧系统，已提交的 LABEL sid 块留在文件里
  if run_tool sid-trial-rollback; then ok "(c) sid-trial-rollback（sid 侧）执行成功"; else bad "(c) sid-trial-rollback 失败（它的输出见上面带 | 的行）"; end_scenario; return; fi
  eq "(c) rollback 后 DEFAULT 是 linux" "DEFAULT linux" "$(first_line "$(cfg_sid)")"
  if reboot_and_wait 300; then ok "(c) rollback 后重启恢复了 SSH"; else bad "(c) rollback 后重启：5 分钟内没有恢复 SSH"; dump_serial; end_scenario; return; fi
  eq "(c) rollback 加重启后回到旧系统（ext4 根）" ext4 "$(rootfs_type)"
  has "(c) 旧系统上的 syslinux.cfg 仍留着已提交形态的 LABEL sid" "$(cfg_old)" "LABEL sid"

  # (d) 再 arm 一次（把已提交条目重新武装成试飞条目），试飞期间不提交直接重启：必须回旧系统
  mark_serial
  run_arm
  wait_down 60
  if wait_up 300; then ok "(d) 再武装后重启恢复了 SSH"; else bad "(d) 再武装的试飞：5 分钟内没有恢复 SSH"; dump_serial; end_scenario; return; fi
  eq "(d) 再武装后进入 sid 试飞（btrfs 根）" btrfs "$(rootfs_type)"
  has "(d) 条目重新带上 sid.trial=1 与 panic=" "$(cfg_sid)" "panic=15 hung_task_panic=1 sid.trial=1"
  if reboot_and_wait 300; then ok "(d) 不提交直接重启恢复了 SSH"; else bad "(d) 不提交直接重启：5 分钟内没有恢复 SSH"; dump_serial; end_scenario; return; fi
  eq "(d) 试飞期间不提交、直接重启：落点是旧系统（ext4 根）" ext4 "$(rootfs_type)"
  cfg=$(cfg_old); printf '%s\n' "$cfg" >> "$SLOG"
  eq "(d) syslinux.cfg 回到已武装形态：DEFAULT linux" "DEFAULT linux" "$(first_line "$cfg")"
  has "(d) syslinux.cfg 里留着试飞形态的 LABEL sid" "$cfg" "panic=15 hung_task_panic=1 sid.trial=1"
  end_scenario
}

# ---------- R4：根挂不上的两个负例 ----------
# 手写一份"根挂不上"的 syslinux.cfg：DEFAULT sid；LABEL linux 块与 prep 写进假盘的那份逐字相同；LABEL sid 的 APPEND 指向不存在的根 UUID。
# 用法：write_broken_cfg <trial|committed> [额外的全局指令]
# 两段 APPEND 与 scripts/sid-trial/sid-trial-lib.sh 的 sid_cmdline 输出同形，只是 root= 换成了不存在的 UUID
write_broken_cfg() {
  local append=
  case "$1" in
  trial)     append="root=UUID=00000000-0000-0000-0000-000000000001 rootflags=subvol=@ ro net.ifnames=0 console=tty0 console=ttyS0,115200n8 panic=15 hung_task_panic=1 sid.trial=1" ;;
  committed) append="root=UUID=00000000-0000-0000-0000-000000000001 rootflags=subvol=@ ro net.ifnames=0 console=tty0 console=ttyS0,115200n8" ;;
  esac
  {
    echo 'DEFAULT sid'
    if [ -n "${2:-}" ]; then echo "$2"; fi
    echo
    old_boot_block
    echo
    echo 'LABEL sid'
    echo "  KERNEL /boot/sid/vmlinuz-$SIDVER"
    echo "  INITRD /boot/sid/initrd.img-$SIDVER"
    echo "  APPEND $append"
  } | g 'sudo tee /boot/syslinux.cfg >/dev/null && sudo sync'
}
# 负例收尾：把 DEFAULT 改回 linux（与 rollback、earlyflip、救援脚本做的编辑相同；对已经翻过的文件是空操作）
restore_default_linux() { g "sudo sed -i 's/^DEFAULT .*/DEFAULT linux/' /boot/syslinux.cfg && sudo sync"; }
# 取 r3 留在嵌套 /boot/sid 下的内核版本存进 SIDVER；取不到时说明 r3 没跑完
sid_ver() {
  SIDVER=$(q 'ls /boot/sid' | sed -n 's/^vmlinuz-//p')
  local iv; iv=$(q 'ls /boot/sid' | sed -n 's/^initrd[.]img-//p')
  if [ -z "$SIDVER" ] || [ "$iv" != "$SIDVER" ]; then bad "嵌套的 /boot/sid 下没有配套的内核与 initrd，先跑完 r3"; return 1; fi
  return 0
}

r4a() {
  start_scenario r4a
  ensure_old || { end_scenario; return; }
  sid_ver || { end_scenario; return; }
  # 试飞形态的条目 + 不存在的根：earlyflip 在 mountroot 之前就翻了 DEFAULT，panic() 走 panic= 分支自动重启
  if write_broken_cfg trial; then ok "已写入试飞形态、根 UUID 不存在的 syslinux.cfg（LABEL sid → $SIDVER）"; else bad "写 syslinux.cfg 失败"; end_scenario; return; fi
  mark_serial
  g_cutoff 'sudo systemctl reboot' >/dev/null 2>&1; wait_down 60
  if wait_up 300; then ok "根挂不上之后自动重启，回到了旧系统"; else bad "5 分钟内没有回来：earlyflip 没生效或 panic=15 没生效"; dump_serial; end_scenario; return; fi
  eq "落点是旧系统（ext4 根）" ext4 "$(rootfs_type)"
  local ser; ser=$(serial_new); printf '%s\n' "$ser" | tail -n 25 | sed 's/^/    | /' >> "$SLOG"
  has "串口日志：earlyflip 在 init-premount 阶段先翻了 DEFAULT" "$ser" "sid-trial-earlyflip"
  lacks "串口日志：panic() 没有运行救援脚本（试飞条目带 panic=）" "$ser" "sid-trial-rescue"
  has "串口日志：initramfs 在等根设备" "$ser" "Waiting for root file system"
  has "串口日志：panic() 走了 panic= 分支自动重启" "$ser" "Rebooting automatically due to panic= boot argument"
  eq "syslinux.cfg 的 DEFAULT 已经是 linux" "DEFAULT linux" "$(first_line "$(cfg_old)")"
  restore_default_linux
  end_scenario
}

r4b() {
  start_scenario r4b
  ensure_old || { end_scenario; return; }
  sid_ver || { end_scenario; return; }
  # 提交形态的条目 + 不存在的根：earlyflip 不动作；panic() 没有 panic= 可走，运行 /scripts/panic 下的救援脚本翻回并重启
  if write_broken_cfg committed; then ok "已写入提交形态、根 UUID 不存在的 syslinux.cfg（LABEL sid → $SIDVER）"; else bad "写 syslinux.cfg 失败"; end_scenario; return; fi
  mark_serial
  g_cutoff 'sudo systemctl reboot' >/dev/null 2>&1; wait_down 60
  if wait_up 300; then ok "救援脚本翻回并重启，回到了旧系统"; else bad "5 分钟内没有回来：救援脚本没有运行？"; dump_serial; end_scenario; return; fi
  eq "落点是旧系统（ext4 根）" ext4 "$(rootfs_type)"
  local ser; ser=$(serial_new); printf '%s\n' "$ser" | tail -n 25 | sed 's/^/    | /' >> "$SLOG"
  lacks "串口日志：提交条目没有 sid.trial=1，earlyflip 没有动作" "$ser" "sid-trial-earlyflip"
  has "串口日志：根等不到之后进入了 /scripts/panic 的救援脚本" "$ser" "sid-trial-rescue"
  lacks "串口日志：没有走 panic= 分支（提交条目不带 panic=）" "$ser" "Rebooting automatically due to panic= boot argument"
  eq "syslinux.cfg 的 DEFAULT 已被救援脚本翻成 linux" "DEFAULT linux" "$(first_line "$(cfg_old)")"
  restore_default_linux
  end_scenario
}

# ---------- R5：KERNEL 指向不存在的文件 ----------
r5() {
  start_scenario r5
  ensure_old || { end_scenario; return; }
  sid_ver || { end_scenario; return; }
  # 条目与试飞形态相同，只是 KERNEL 指向不存在的文件。多出来的 SERIAL 指令只为把 syslinux 自己的输出送进串口日志
  # （qemu 的 -serial file 只录串口），与"内核文件加载不了"这个失败机制无关
  local cfg ser
  cfg=$(
    echo 'DEFAULT sid'; echo 'SERIAL 0 115200'; echo
    old_boot_block; echo
    echo 'LABEL sid'
    echo '  KERNEL /boot/sid/vmlinuz-doesnotexist'
    echo "  INITRD /boot/sid/initrd.img-$SIDVER"
    echo '  APPEND root=UUID=00000000-0000-0000-0000-000000000002 rootflags=subvol=@ ro net.ifnames=0 console=tty0 console=ttyS0,115200n8 panic=15 hung_task_panic=1 sid.trial=1'
  )
  if printf '%s\n' "$cfg" | g 'sudo tee /boot/syslinux.cfg >/dev/null && sudo sync'; then ok "已写入 KERNEL 指向 /boot/sid/vmlinuz-doesnotexist 的 syslinux.cfg"; else bad "写 syslinux.cfg 失败"; end_scenario; return; fi
  mark_serial
  g_cutoff 'sudo systemctl reboot' >/dev/null 2>&1; wait_down 60
  log "已重启，等 60 秒，观察 syslinux 6.04 在 KERNEL 文件不存在时的行为"
  sleep 60
  if probe 2>/dev/null; then bad "嵌套居然起来了：KERNEL 指向不存在的文件不应该能启动"; end_scenario; return; fi
  ok "60 秒后系统没有起来：这一类失败不会自行恢复，只能从外部介入"
  ser=$(serial_new); printf '%s\n' "$ser" | tail -n 20 | sed 's/^/    | /' | tee -a "$SLOG"
  log "以上是这次启动在串口日志里留下的全部输出（syslinux 的实际行为，抄进 docs/pitfalls.md）"
  if grep -qiE 'doesnotexist|not found|No such|could not|failed|boot:' <<<"$ser"; then ok "串口日志里有 syslinux 报错或掉到 boot: 提示符的痕迹"; else bad "串口日志里看不到 syslinux 的输出（SERIAL 指令没起作用？），实际行为无法从日志判定"; fi
  log "用 qemu monitor 的 system_reset 模拟宿主机强制重启，看会不会卡在同一处"
  mark_serial; vm_mon system_reset; sleep 45
  if probe 2>/dev/null; then bad "强制重启之后居然起来了"; else ok "强制重启后仍然卡住：确定性的加载失败会一直重复"; fi
  printf '%s\n' "$(serial_new)" | tail -n 12 | sed 's/^/    | /' >> "$SLOG"

  # 现场只能从外部修：停机，把假盘当文件挂起来，把 DEFAULT 改回 linux
  log "停机，离线把假盘里的 syslinux.cfg 改回 DEFAULT linux"
  vm_stop
  local raw=$IMG/old.raw mnt=$RH/mnt
  if ! qemu-img convert -f qcow2 -O raw "$IMG/old.qcow2" "$raw"; then bad "qcow2 转 raw 失败"; end_scenario; return; fi
  mkdir -p "$mnt"
  if mount -o "loop,offset=$(( $(conf_get PART_START "$RH/installer.conf") * 512 ))" "$raw" "$mnt"; then
    if sed -i 's/^DEFAULT .*/DEFAULT linux/' "$mnt/boot/syslinux.cfg" && sync && umount "$mnt"; then ok "已离线把假盘里的 DEFAULT 改回 linux"; else umount "$mnt" 2>/dev/null; bad "离线修假盘失败"; fi
  else
    bad "挂载 raw 假盘失败，假盘停在卡死状态，需要手工修"
  fi
  qemu-img convert -f raw -O qcow2 "$raw" "$IMG/old.qcow2" && rm -f "$raw"
  vm_start
  if wait_up 300; then ok "假盘修复后嵌套重新恢复 SSH"; else bad "假盘修复后 5 分钟内没有恢复 SSH"; dump_serial; end_scenario; return; fi
  eq "修复后回到旧系统（ext4 根）" ext4 "$(rootfs_type)"
  end_scenario
}

# ---------- 入口 ----------
if [ "$(id -u)" != 0 ]; then echo "需要 root（loop 设备、qemu、装彩排资产都要）"; exit 1; fi
if [ $# -eq 0 ]; then echo "用法：$0 <prep|vm-start|vm-stop|vm-reset|r1|r2|r3|r4a|r4b|r5|all>..."; exit 2; fi
echo "===== $(ts) run-rehearsal: $*"
for cmd in "$@"; do
  case "$cmd" in
    prep) prep ;;
    vm-start) vm_start ;;
    vm-stop) vm_stop ;;
    vm-reset) vm_mon system_reset ;;
    r0|r1|r2|r3|r4a|r4b|r5) "$cmd" ;;
    # 场景函数无论断言成败都返回 0（成败记在 report.txt），所以场景之间用 ; 而不是 &&；只有 prep 或 vm-start 失败才一个场景都不跑。
    # r0 先跑：它要的是负例盘，跑完回到旧系统之后再换正常盘起 r1；两块盘各由 prep 从同一份模板造出来，互不影响
    all) vm_stop >/dev/null; prep && vm_start "$IMG/old-high.qcow2" && { r0; vm_stop >/dev/null; vm_start && { r1; r2; r3; r4a; r4b; r5; }; }; vm_stop ;;
    *) echo "未知子命令：$cmd"; exit 2 ;;
  esac
done
echo "===== $(ts) run-rehearsal done"

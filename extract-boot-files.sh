#!/bin/bash
# 在真机宿主系统上，用 qemu-nbd 从 Fedora qcow2 的 /boot 分区取出
# vmlinuz 与 initramfs，并打印 GRUB 需要的两个 UUID。
#
# 用法：
#   sudo ./extract-boot-files.sh <qcow2> <boot分区> <root分区> <目标目录>
# 例（分区号按 lsblk -f /dev/nbd0 的实际结果替换）：
#   sudo ./extract-boot-files.sh /fedora_img/fedora.qcow2 \
#        /dev/nbd0p2 /dev/nbd0p3 /fedora_img
#
# 第 5 个参数传 --vmlinuz-only 时只复制 vmlinuz、不碰 initramfs：
# 在 Live 环境里用 install.sh --out 生成 initramfs 到目标目录后，
# 必须用这个选项，否则 qcow2 里那份（不含 vduse 模块）会把新镜像覆盖掉。
#
# Fedora 默认 /boot 是独立分区、/ 在 btrfs subvol 上，所以 boot 分区和
# root 分区是两个不同的分区；本脚本只挂 boot 分区取文件，root 分区只用来查 UUID。
#
# 若安装时勾选了磁盘加密，root 分区是 crypto_LUKS 容器：此时 blkid 取到的是
# **LUKS 容器 UUID**（用于 rd.luks.uuid），而 root= 要的是解密后 btrfs 的
# UUID，只能从 /boot/loader/entries/*.conf 的 options 行里抄，两者不能混。

set -e

QCOW2=${1:?用法: $0 <qcow2> <boot分区> <root分区> <目标目录>}
BOOTPART=${2:?缺少 boot 分区，例如 /dev/nbd0p2}
ROOTPART=${3:?缺少 root 分区，例如 /dev/nbd0p3}
DST=${4:?缺少目标目录，例如 /fedora_img}
VMLINUZ_ONLY=0
[ "${5:-}" = "--vmlinuz-only" ] && VMLINUZ_ONLY=1

die() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请用 sudo 以 root 运行本脚本"
[ -f "$QCOW2" ]      || die "找不到 qcow2：$QCOW2"
[ -d "$DST" ]        || die "目标目录不存在：$DST"
for p in qemu-nbd blkid lsblk findmnt modprobe mount umount; do
    command -v "$p" >/dev/null 2>&1 || die "缺少命令：$p"
done

NBD=/dev/nbd0
CONNECTED=0
MNT=""
cleanup() {
    [ -n "$MNT" ] && umount "$MNT" 2>/dev/null || true
    [ -n "$MNT" ] && rmdir "$MNT" 2>/dev/null || true
    [ "$CONNECTED" -eq 1 ] && qemu-nbd --disconnect "$NBD" >/dev/null 2>&1 || true
}
trap cleanup EXIT

modprobe nbd max_part=8 2>/dev/null || die "无法加载 nbd 模块"
qemu-nbd --connect="$NBD" "$QCOW2" || die "qemu-nbd 连接失败"
CONNECTED=1

echo "=== 分区信息（确认 boot / root 分区号）==="
for i in $(seq 1 20); do
    [ -b "$BOOTPART" ] && break
    sleep 0.5
done
lsblk -f "$NBD" || true
[ -b "$BOOTPART" ] || die "boot 分区 $BOOTPART 未出现，检查分区号"
[ -b "$ROOTPART" ] || die "root 分区 $ROOTPART 未出现，检查分区号"

ROOTUUID=$(blkid -o value -s UUID "$ROOTPART") || die "取不到 root 分区 UUID"
ROOTFSTYPE=$(blkid -o value -s TYPE "$ROOTPART" 2>/dev/null || true)
LUKSUUID=""
if [ "$ROOTFSTYPE" = "crypto_LUKS" ]; then
    # 加密时 ROOTUUID 是 LUKS 容器的 UUID，只能用于 rd.luks.uuid；
    # root= 必须用解密后文件系统的 UUID，见下方从 BLS options 提取的值。
    LUKSUUID=$ROOTUUID
fi
HOSTDEV=$(findmnt -no SOURCE -T "$QCOW2") || die "定位承载分区失败"
# btrfs subvol 的 SOURCE 可能带 [/@/...] 后缀，blkid 不认这种写法
HOSTDEV=${HOSTDEV%%\[*}
HOSTUUID=$(blkid -o value -s UUID "$HOSTDEV") || die "取不到承载分区 UUID"

# rd.vduse.img 是「相对承载分区根目录」的路径，不是宿主上的绝对路径。
# 用挂载点把 QCOW2 的前缀去掉：分区挂在 / 时得到 /fedora_img/fedora.qcow2，
# 挂在 /mnt/data 时得到 /fedora_img/fedora.qcow2（去掉 /mnt/data 前缀）。
HOSTMOUNT=$(findmnt -no TARGET -T "$QCOW2") || die "定位承载分区挂载点失败"
IMGREL=${QCOW2#"$HOSTMOUNT"}
case "$IMGREL" in
    /*) ;;
    *) IMGREL="/$IMGREL" ;;
esac

MNT=$(mktemp -d /tmp/fedora-boot.XXXXXX)
mount -o ro "$BOOTPART" "$MNT" || die "挂载 $BOOTPART 失败"

VMLINUZ=$(ls -1v "$MNT"/vmlinuz-* 2>/dev/null | tail -n 1) || true
[ -n "$VMLINUZ" ] || die "$BOOTPART 里找不到 vmlinuz-*（分区号选错？）"
KVER=${VMLINUZ##*/vmlinuz-}
INITRD="$MNT/initramfs-$KVER.img"
if [ "$VMLINUZ_ONLY" -eq 0 ]; then
    [ -f "$INITRD" ] || die "找不到 $INITRD（install.sh 生成的 initramfs 版本不匹配？）"
fi

cp -f "$VMLINUZ" "$DST/"
if [ "$VMLINUZ_ONLY" -eq 0 ]; then
    cp -f "$INITRD" "$DST/"
fi

# 加密安装时 root= 是 LUKS **解密后** btrfs 的 UUID，blkid 在 LUKS 容器上
# 取不到；必须从 BLS options 里抄。BLS 行同时也是 rootflags / rd.luks.uuid
# 的权威来源。
BLS_OPTS=""
if [ -d "$MNT/loader/entries" ]; then
    BLS_OPTS=$(grep -h '^options' "$MNT"/loader/entries/*.conf 2>/dev/null | head -1) || true
fi
BLS_ROOT=""
if [ -n "$BLS_OPTS" ]; then
    BLS_ROOT=$(printf '%s\n' "$BLS_OPTS" | tr ' ' '\n' | sed -n 's/^root=//p' | head -1)
fi

echo
echo "=== 已取出到 $DST ==="
echo "  vmlinuz-$KVER"
if [ "$VMLINUZ_ONLY" -eq 0 ]; then
    echo "  initramfs-$KVER.img"
else
    echo "  initramfs 未复制（--vmlinuz-only）：请用 install.sh --out 生成的那份"
fi
echo
echo "=== 填进 GRUB 的值 ==="
if [ -n "$LUKSUUID" ]; then
    if [ -n "$BLS_ROOT" ]; then
        echo "  root=$BLS_ROOT        # BLS options：LUKS 解密后的 btrfs"
    else
        echo "  root=UUID=<解密后 btrfs 的 UUID，从下面 BLS options 的 root= 抄>"
    fi
    echo "  rd.luks.uuid=luks-$LUKSUUID   # LUKS 容器（$ROOTPART）"
else
    echo "  root=UUID=$ROOTUUID"
fi
echo "  rd.vduse.host=UUID=$HOSTUUID"
echo "  rd.vduse.img=$IMGREL"
if [ -n "$BLS_OPTS" ]; then
    echo
    echo "=== qcow2 的 BLS options（照抄 root= / rootflags= / rd.luks.uuid=）==="
    echo "  $BLS_OPTS"
else
    echo "  rootfstype / rootflags：从 qcow2 的 /boot/loader/entries/*.conf 抄"
    echo "                          （Fedora 默认 btrfs + rootflags=subvol=root）"
fi
echo
echo "取完文件后本脚本会自动断开 nbd；若还要手动操作，用："
echo "  sudo qemu-nbd --disconnect $NBD"

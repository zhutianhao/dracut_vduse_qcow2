#!/bin/bash
# 安装 dracut 模块并重建 initramfs。支持两种场景：
#
#   ① 在 qcow2 里的 Fedora 系统内部运行：
#        sudo bash install.sh
#
#   ② 在 Fedora Live 光盘 / 其它宿主系统里为已安装好的 Fedora 生成：
#        sudo bash install.sh --crypttab /mnt/sysroot/etc/crypttab \\
#            --kver 7.2.11-300.fc45.x86_64 \\
#            --out /mnt/data/fedora/initramfs-7.2.11-300.fc45.x86_64.img
#
# 关键：启用 LUKS 时 initramfs 里必须有 /etc/crypttab。在 Live 环境里
# 直接跑 dracut 读到的是 Live 自己的 /etc/crypttab（通常为空），
# systemd-cryptsetup-generator 没有条目就不生成解密 unit，结果
# initqueue/finished/90-crypt.sh 永远等不到解密后的 dm 设备。
# --crypttab 把目标系统的 crypttab 交给模块打进镜像，绕开这个坑。
#
# 生成后的 initramfs 供真机宿主 GRUB 直接加载；vmlinuz 从 qcow2 的
# /boot 分区取出（见 extract-boot-files.sh 与 README 第 5 节）。

set -e

SRC="$(cd "$(dirname "$0")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }

usage() {
    cat <<'EOF'
用法：
  sudo bash install.sh
  sudo bash install.sh --crypttab FILE [--kver VER] [--out FILE]

参数：
  --crypttab FILE  目标系统的 /etc/crypttab（Live/宿主环境生成时必给，
                   见 README「在 Live 环境里生成 initramfs」）
  --kver VER       内核版本，默认 uname -r；为另一个系统生成时必须指定
  --out FILE       initramfs 输出路径，默认 /boot/initramfs-$KVER.img
  -h, --help       显示本帮助
EOF
}

CRYPTTAB_SRC=""
KVER=""
OUT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --crypttab) CRYPTTAB_SRC=$2; shift 2 ;;
        --kver)     KVER=$2; shift 2 ;;
        --out)      OUT=$2; shift 2 ;;
        -h|--help)  usage; exit 0 ;;
        *) die "未知参数：$1（用 --help 看用法）" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "请用 sudo 以 root 运行本脚本"
[ -n "$KVER" ] || KVER="$(uname -r)"
if [ -n "$CRYPTTAB_SRC" ]; then
    [ -s "$CRYPTTAB_SRC" ] || die "--crypttab 指定的文件不存在或为空：$CRYPTTAB_SRC"
fi

echo "源目录：$SRC"
echo "内核版本：$KVER"
[ -n "$CRYPTTAB_SRC" ] && echo "crypttab：$CRYPTTAB_SRC"
[ -n "$OUT" ] && echo "输出文件：$OUT"

# 依赖检查。Fedora 里若包名对不上，用
#   sudo dnf provides '*/qemu-storage-daemon'
# 之类命令查出提供该文件的包再装。
for p in dracut lsinitrd qemu-storage-daemon vdpa bash mount blkid findfs udevadm modprobe cp; do
    command -v "$p" >/dev/null 2>&1 \
        || die "缺少命令 $p（可用 dnf provides '*/$p' 查所属包）"
done
for f in modules.d/95vduse-qcow2/module-setup.sh \
         modules.d/95vduse-qcow2/vduse-cmdline.sh \
         modules.d/95vduse-qcow2/vduse-start.sh \
         modules.d/95vduse-qcow2/vduse-finished.sh \
         modules.d/95vduse-qcow2/vduse-qcow2.service \
         modules.d/95vduse-qcow2/vduse-stop.sh \
         dracut.conf.d/50-vduse-qcow2.conf; do
    [ -r "$SRC/$f" ] || die "缺少源文件：$SRC/$f"
done
# 内核模块必须存在；否则生成的 initramfs 里没有 vduse，重启必然失败。
for m in vduse virtio_vdpa vdpa; do
    modinfo "$m" >/dev/null 2>&1 \
        || die "内核模块 $m 不可用（Fedora 内核需启用 CONFIG_VDUSE / CONFIG_VIRTIO_VDPA）"
done

MODDIR=/usr/lib/dracut/modules.d/95vduse-qcow2
install -d -m 755 "$MODDIR"
install -m 755 "$SRC/modules.d/95vduse-qcow2/module-setup.sh"   "$MODDIR/module-setup.sh"
install -m 644 "$SRC/modules.d/95vduse-qcow2/vduse-cmdline.sh"   "$MODDIR/vduse-cmdline.sh"
install -m 755 "$SRC/modules.d/95vduse-qcow2/vduse-start.sh"     "$MODDIR/vduse-start.sh"
install -m 644 "$SRC/modules.d/95vduse-qcow2/vduse-finished.sh"  "$MODDIR/vduse-finished.sh"
install -m 644 "$SRC/modules.d/95vduse-qcow2/vduse-qcow2.service" "$MODDIR/vduse-qcow2.service"
install -m 644 "$SRC/modules.d/95vduse-qcow2/vduse-stop.sh"      "$MODDIR/vduse-stop.sh"

# --crypttab 把目标系统的 crypttab 作为模块资源带进构建机，
# module-setup.sh 的 install() 会把它写到 initramfs 的 /etc/crypttab。
# 不覆盖构建环境自身的 /etc/crypttab，也不改动目标系统。
rm -f "$MODDIR/crypttab"
if [ -n "$CRYPTTAB_SRC" ]; then
    install -m 600 "$CRYPTTAB_SRC" "$MODDIR/crypttab"
fi

install -d -m 755 /etc/dracut.conf.d
install -m 644 "$SRC/dracut.conf.d/50-vduse-qcow2.conf" \
    /etc/dracut.conf.d/50-vduse-qcow2.conf

# dracut-shutdown.service 负责在关机前把 initramfs 恢复到 /run/initramfs，
# 我们的 pre-shutdown hook 才有机会执行。Fedora 默认已启用，这里只做确认。
if systemctl list-unit-files dracut-shutdown.service >/dev/null 2>&1; then
    systemctl enable -q dracut-shutdown.service 2>/dev/null || true
fi

# 在 Live/宿主环境为另一个系统生成时（给了 --crypttab），dracut 的
# hostonly 只能看到 Live 自己的块设备，检测不到目标系统的 crypto_LUKS
# 容器，70crypt 与 71systemd-cryptsetup 的 check() 都会返回 255
# （"仅在显式指定时包含"）而被跳过。后果是 initramfs 里缺：
#   - cmdline/30-parse-crypt.sh（启动时生成 70-luks.rules / 90-crypt.sh）
#   - systemd-cryptsetup-generator（从 /etc/crypttab 生成解密 unit）
#   - systemd-cryptsetup helper、libcryptsetup.so.*
# 而 parse-crypt.sh 本来就会因 crypttab_contains() 为真跳过 70-luks.rules
# 里的 RUN 规则，两条解密触发路径一起断：容器链接都在、密码提示不来。
# 在目标系统内部生成时这两个模块本来就在；这里用 --add 统一兜底。
# 参数必须是**一个**带空格的列表字符串，用数组避免被拆成输出文件名。
DRACUT_ADD=()
if [ -n "$CRYPTTAB_SRC" ]; then
    DRACUT_ADD=(--add "crypt systemd-cryptsetup")
    echo "Live/宿主模式：强制加入 dracut 模块 crypt、systemd-cryptsetup"
fi

echo "重建 initramfs（dracut -f --kver $KVER）..."
if [ -n "$OUT" ]; then
    mkdir -p "$(dirname "$OUT")"
    dracut -f --kver "$KVER" "${DRACUT_ADD[@]}" "$OUT"
    INITRD="$OUT"
else
    dracut -f --kver "$KVER" "${DRACUT_ADD[@]}"
    INITRD="/boot/initramfs-$KVER.img"
fi

[ -r "$INITRD" ] || die "未生成 $INITRD"
LIST=$(lsinitrd "$INITRD") || die "无法列出 $INITRD 内容"

require_entry() {
    printf '%s\n' "$LIST" | grep -qE "$1" || die "initramfs 缺少组件：$2"
}
require_entry 'qemu-storage-daemon'                  'qemu-storage-daemon'
require_entry '(^|/)vdpa$'                           'vdpa 工具'
require_entry 'vduse\.ko'                            'vduse 内核模块'
require_entry 'virtio_vdpa\.ko'                      'virtio_vdpa 内核模块'
require_entry 'cmdline/95-vduse-cmdline\.sh'           'cmdline hook（动态注册 udev 规则）'
require_entry 'vduse-qcow2\.service'                   'systemd unit（SYSTEMD_WANTS 的触发目标）'
require_entry 'usr/libexec/vduse-qcow2-start'          'systemd unit 的 ExecStart 脚本'
require_entry 'usr/libexec/vduse-qcow2-finished'       '动态 initqueue finished 条件'
require_entry 'pre-shutdown/50-vduse-stop\.sh'        'pre-shutdown hook'
echo "initramfs 组件校验通过"

# 加密场景的硬性校验：crypttab 必须真的在镜像里。仅靠 70crypt 自己那套
# hostonly 过滤，在 Live 环境生成时会把它丢掉，这里必须失败而不是警告。
if [ -n "$CRYPTTAB_SRC" ]; then
    require_entry 'etc/crypttab'                     '/etc/crypttab（LUKS 解密 unit 的来源）'
    echo "LUKS 组件校验通过（/etc/crypttab 已打进 initramfs）"
    # 只塞 crypttab 不够：Live 环境 hostonly 会跳过 70crypt 与
    # 71systemd-cryptsetup，导致 generator / unit 模板 / udev 规则全缺。
    # 这几项缺任一项都表现为「容器链接都在，就是不弹密码」，硬性校验。
    require_entry 'systemd-cryptsetup-generator'      'systemd-cryptsetup-generator（71systemd-cryptsetup 模块）'
    require_entry 'systemd-cryptsetup$'                'systemd-cryptsetup helper（解密 unit 的 ExecStart）'
    require_entry 'cmdline/30-parse-crypt\.sh'         '70crypt/parse-crypt.sh（生成 70-luks.rules / 90-crypt.sh）'
    echo "LUKS 组件校验通过（generator、helper、parse-crypt.sh 齐全）"
elif [ -s /etc/crypttab ]; then
    # 在目标系统内部运行时，也确认 70crypt / 本模块确实把 crypttab 带进去了。
    if printf '%s\n' "$LIST" | grep -q 'etc/crypttab'; then
        echo "LUKS 组件校验通过（检测到 /etc/crypttab）"
    else
        echo "警告：/etc/crypttab 有内容，但 initramfs 里没有！" >&2
        echo "       解密 unit 不会生成，请用 --crypttab /etc/crypttab 重跑本脚本。" >&2
    fi
fi

echo
echo "完成。initramfs：$INITRD"
echo
echo "下一步（真机宿主）："
echo "  1) 把 vmlinuz-$KVER 与 $INITRD 放到宿主 GRUB 能读到的目录"
echo "     （用 --out 直接输出到该目录时可省略复制）；"
echo "     取 vmlinuz：sudo ./extract-boot-files.sh <qcow2> <boot分区> <root分区> <目标目录> --vmlinuz-only"
echo "     （--vmlinuz-only 避免 qcow2 里的旧 initramfs 覆盖新生成的这份）"
echo "  2) 抄 BLS options 的 root= / rootflags= / rd.luks.uuid=（加密时"
echo "     root= 是解密后 btrfs 的 UUID，不要拿 blkid 读 LUKS 容器），"
echo "     再取承载分区 UUID（rd.vduse.host=）；"
echo "  3) 在宿主 GRUB 里添加启动项（见 README 第 5 节），重启选择该项。"
echo
echo "休眠提示：dracut 只在 cmdline 带 resume= 时才尝试恢复镜像，默认不恢复。"
echo "swap 必须放在物理磁盘上，绝不能放进 qcow2（原因见 README 第 8 节）。"

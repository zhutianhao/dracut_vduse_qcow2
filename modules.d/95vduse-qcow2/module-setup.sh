#!/bin/bash
# dracut module: 95vduse-qcow2
#
# 在 initramfs 阶段用 qemu-storage-daemon 的 vduse-blk export 把 qcow2
# 导出成 virtio 块设备，让 dracut 按 root= 挂载它并 switch root 进去。
#
# 本模块默认**不**打进 initramfs（check() 返回 255），只有
# /etc/dracut.conf.d/50-vduse-qcow2.conf 里 add_dracutmodules 显式列出时
# 才包含。运行时还需要 cmdline 带 rd.vduse.enable=1 才会真正启动后端，
# 所以同一份 qcow2 在普通 QEMU 虚拟机里启动完全不受影响。

# called by dracut
check() {
    # 255 = 仅在被依赖或配置/命令行显式指定时包含。
    # 二进制与内核模块的可用性由 install.sh 预先检查，inst_multiple /
    # instmods 在缺失时也会让 dracut 直接失败，不会静默生成残缺 initramfs。
    return 255
}

# called by dracut
depends() {
    # base     : 提供 cmdline hook 点与基础工具
    # initqueue: 提供 initqueue/finished 目录与 dracut-initqueue.service
    #            （dracut 自己的 devexists-*.sh / 90-crypt.sh 也需要它）
    # shutdown : 提供 pre-shutdown hook 点，并把 86shutdown/shutdown.sh 装进来
    # systemd 侧由 99-systemd.rules 的 TAG+="systemd" 与 systemd-udevd
    # 处理 SYSTEMD_WANTS，Fedora 的 systemd 模块必然在，不必显式 depends。
    echo "base initqueue shutdown"
}

# called by dracut
installkernel() {
    # Fedora 默认 hostonly=yes：生成 initramfs 时这些模块在虚拟机里通常
    # 没有加载，instmods 会把它们跳过。hostonly='' 强制无条件安装。
    # 依赖（vdpa / vhost_iotlb / virtio 等）由 modules.dep 自动解析，
    # 不需要像 initramfs-tools 那样手工拷贝 modules.* 索引或补目录条目。
    hostonly='' instmods vduse virtio_vdpa vdpa

    # 承载 qcow2 的物理分区与 qcow2 内根分区可能用到的文件系统：
    # ext4 / btrfs（Fedora 默认根）/ ntfs3（镜像放在 NTFS 上与 Windows 共存）。
    hostonly='' instmods nvme ext4 btrfs ntfs3 nls_utf8
}

# called by dracut
install() {
    inst_multiple qemu-storage-daemon vdpa bash mount umount blkid findfs \
        udevadm modprobe sleep grep cat tr cp
    # 可选工具：blockdev 重扫分区表、lsblk 打印诊断、systemctl 便于
    # emergency shell 里查 unit 状态（systemd 模块本身也会装）。
    inst_multiple -o blockdev lsblk systemctl

    # cmdline：在 systemd-udevd 启动前按 rd.vduse.host 动态写 udev 规则，
    # 并注册 initqueue/finished 条件。规则的 TAG+="systemd" 与
    # ENV{SYSTEMD_WANTS}+= 让承载分区的 .device unit 拉起下面的
    # vduse-qcow2.service，与 systemd-cryptsetup-generator 给 device unit
    # 加 Wants 触发解密 unit 的机制一致；不经过 initqueue --settled。
    inst_hook cmdline 95 "$moddir/vduse-cmdline.sh"
    inst_simple "$moddir/vduse-qcow2.service" "$systemdsystemunitdir/vduse-qcow2.service"
    inst_simple "$moddir/vduse-start.sh" /usr/libexec/vduse-qcow2-start
    inst_simple "$moddir/vduse-finished.sh" /usr/libexec/vduse-qcow2-finished
    # inst_simple 不保证可执行位（dracut-install 的实现有差异），显式赋权。
    # 注意 install() 是本模块入口函数，函数体内用 command chmod 绕过查找。
    command chmod 755 "$initdir/usr/libexec/vduse-qcow2-start"
    command chmod 644 "$initdir/usr/libexec/vduse-qcow2-finished"

    # pre-shutdown：86shutdown/shutdown.sh 会在 killall_proc_mountpoint
    # 与 umount_a 之前 source 这个 hook，是优雅停止后端、让 QEMU flush
    # qcow2 的最后安全窗口。
    inst_hook pre-shutdown 50 "$moddir/vduse-stop.sh"

    # 强制把 /etc/crypttab 打进 initramfs。
    #
    # systemd 版 dracut 的解密 unit 由 systemd-cryptsetup-generator 从
    # /etc/crypttab 生成（映射名、keyfile、options 都在里面）。70crypt 的
    # install() 只在 hostonly 且 host_fs_types 检测到 crypto_LUKS 时才写
    # 它；在 Fedora Live 环境/宿主里为另一个系统生成 initramfs 时，读到的
    # 是 Live 自己的 /etc/crypttab（通常是空的），过滤后也不会写入，结果
    # generator 没有条目、解密服务永不启动，90-crypt.sh 一直等 dm 设备。
    # 本模块编号 95，在 70crypt 之后安装，直接覆盖写入完整 crypttab。
    #
    # install.sh --crypttab 会把目标系统的 crypttab 放到 $moddir/crypttab；
    # 没给这个参数时回退到构建环境（或 -r sysroot）的 /etc/crypttab。
    # 这里用文件复制直接写 initdir，不走 inst_simple 的路径解析，
    # 避免 -r 模式下 dracut_install 把模块目录误当成 sysroot 内路径。
    # 注意：dracut 模块的入口函数本身就叫 install()，函数体内必须用
    # `command cp` 绕过函数查找，否则会递归调用自己（段错误）。
    local _ct=""
    if [ -s "$moddir/crypttab" ]; then
        _ct="$moddir/crypttab"
    elif [ -s "${dracutsysrootdir-}/etc/crypttab" ]; then
        _ct="${dracutsysrootdir-}/etc/crypttab"
    fi
    if [ -n "$_ct" ]; then
        mkdir -p "$initdir/etc"
        command cp -f "$_ct" "$initdir/etc/crypttab"
        command chmod 600 "$initdir/etc/crypttab"
    fi

    inst_dir /run/vduse
}

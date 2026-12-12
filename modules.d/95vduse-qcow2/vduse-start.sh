#!/bin/sh
# udev 事件触发的启动脚本：由 90-vduse-qcow2.rules 经
#   initqueue --settled --unique --onetime
# 排进 dracut-initqueue.service 后作为独立进程执行，与 70-luks.rules 的
# RUN 机制一致；不再由 initqueue 每轮 source 轮询。
#
# $1 = udev 事件的 $env{DEVNAME}（承载分区设备节点）。
# 本文件是执行（不是 source），因此可以用 exit；逻辑仍包在函数里避免
# 污染全局变量，只使用 /bin/sh 兼容语法（exec -a 时显式调用 /usr/bin/bash）。

command -v getarg >/dev/null 2>&1 || . /lib/dracut-lib.sh

# warn / info / ismounted 由 dracut 的 base 与 fs-lib 模块提供。精简过的
# initramfs 里万一没带，给出等价兜底，避免脚本因函数未定义而中断启动。
if ! command -v warn >/dev/null 2>&1; then
    warn() { echo "vduse: WARN: $*" >&2; }
fi
if ! command -v info >/dev/null 2>&1; then
    info() { echo "vduse: $*"; }
fi
if ! command -v ismounted >/dev/null 2>&1; then
    ismounted() { [ -n "$1" ] && grep -qs " $1 " /proc/mounts; }
fi

vduse_qcow2_start() {
    local eventdev host img hostfstype num_queues hostdev hostreal eventreal \
        imgpath rootdev root retries blk

    # cmdline hook 只在 rd.vduse.enable=1 且给了 rd.vduse.host= 时写这个标记。
    [ -e /run/vduse/enabled ] || return 0
    [ -e /run/vduse/started ] && return 0
    [ -e /run/vduse/attempted ] && return 0

    mkdir -p /run/vduse
    eventdev=$1

    host=$(getarg rd.vduse.host=) || host=""
    img=$(getarg rd.vduse.img=) || img=""
    hostfstype=$(getarg rd.vduse.hostfstype=) || hostfstype=""
    num_queues=$(getarg rd.vduse.num_queues=) || num_queues=""

    if [ -z "$host" ]; then
        warn "vduse: rd.vduse.enable=1 但缺少 rd.vduse.host="
        return 1
    fi

    # 统一补前导斜杠，避免 img=fedora.qcow2 被拼成 .../datarootfedora.qcow2
    img=${img:-/fedora.qcow2}
    case "$img" in
        /*) ;;
        *) img="/$img" ;;
    esac
    hostfstype=${hostfstype:-auto}
    num_queues=${num_queues:-1}

    # 承载分区支持 UUID= / LABEL= / PARTUUID= / PARTLABEL= / /dev/...
    case "$host" in
        UUID=* | LABEL=* | PARTUUID=* | PARTLABEL=*) hostdev=$(label_uuid_to_dev "$host") ;;
        /dev/*) hostdev=$host ;;
        *)
            warn "vduse: 无法识别 rd.vduse.host=$host"
            : > /run/vduse/attempted
            return 1
            ;;
    esac
    if [ ! -b "$hostdev" ]; then
        udevadm settle >/dev/null 2>&1 || true
        [ -b "$hostdev" ] || hostdev=$(findfs "$host" 2>/dev/null) || hostdev=""
    fi
    if [ ! -b "$hostdev" ]; then
        return 0
    fi

    # udev 规则在 UUID= 时已按 ID_FS_UUID 过滤；其它 host 写法（以及
    # 同一分区的 change 事件）在这里再比对一次，确保只响应承载分区。
    if [ ! -b "$eventdev" ]; then
        return 0
    fi
    hostreal=$(readlink -f "$hostdev") || hostreal=""
    eventreal=$(readlink -f "$eventdev") || eventreal=""
    if [ -z "$hostreal" ] || [ "$hostreal" != "$eventreal" ]; then
        return 0
    fi

    : > /run/vduse/attempted

    # 1) 挂承载分区。特意用 /run/vduse/dataroot 而不是 /run/initramfs/...：
    #    /run/initramfs 是 dracut-shutdown 恢复 initramfs 镜像的专用目录，
    #    在那里挂东西会与关机流程打架。/run 在 switch root 后会被保留，
    #    所以系统里同样能在 /run/vduse/dataroot/ 访问到物理分区。
    mkdir -p /run/vduse/dataroot
    if ! ismounted /run/vduse/dataroot; then
        if ! mount -t "$hostfstype" -o rw "$hostdev" /run/vduse/dataroot; then
            warn "vduse: 挂载承载分区 $hostdev 失败（fstype=$hostfstype）"
            return 1
        fi
    fi

    imgpath="/run/vduse/dataroot$img"
    if [ ! -f "$imgpath" ]; then
        warn "vduse: 找不到镜像文件 $imgpath"
        return 1
    fi

    # 2) 加载 vduse 模块并等控制设备。installkernel 已把模块装进
    #    initramfs，这里 modprobe 只是兜底（dracut 通常已按 hostonly 加载）。
    modprobe vduse 2>/dev/null || true
    modprobe virtio_vdpa 2>/dev/null || true
    retries=20
    while [ "$retries" -gt 0 ] && [ ! -c /dev/vduse/control ]; do
        udevadm settle >/dev/null 2>&1 || true
        sleep 0.5
        retries=$((retries - 1))
    done
    if [ ! -c /dev/vduse/control ]; then
        warn "vduse: /dev/vduse/control 未就绪（内核 CONFIG_VDUSE？）"
        return 1
    fi

    # 3) 拉起用户态后端。
    #    argv[0] 以 @ 开头是 systemd 的约定：switch-root 与 shutdown 的
    #    killall 会跳过这类进程，后端才能活到真实系统里继续服务 I/O。
    #    bash -c 'cmd' name arg1... 中 name 进 $0、arg1.. 进 $@，
    #    所以 @qemu-storage-daemon 这一行既是占位也是 exec -a 的目标。
    if [ ! -x /usr/bin/bash ]; then
        warn "vduse: initramfs 缺少 /usr/bin/bash（exec -a 需要）"
        return 1
    fi
    info "vduse: connecting $img"
    /usr/bin/bash -c 'exec -a "$0" /usr/bin/qemu-storage-daemon "$@"' \
        @qemu-storage-daemon \
        --blockdev "driver=file,node-name=file0,filename=$imgpath,discard=unmap" \
        --blockdev "driver=qcow2,node-name=qcow0,file=file0,discard=unmap" \
        --export "type=vduse-blk,id=vduse0,node-name=qcow0,name=vduse-disk0,writable=on,num-queues=$num_queues" \
        --pidfile /run/vduse/qemu-storage-daemon.pid &

    retries=20
    while [ "$retries" -gt 0 ] && [ ! -c /dev/vduse/vduse-disk0 ]; do
        sleep 0.5
        retries=$((retries - 1))
    done
    if [ ! -c /dev/vduse/vduse-disk0 ]; then
        warn "vduse: export /dev/vduse/vduse-disk0 未就绪"
        return 1
    fi

    if ! vdpa dev add name vduse-disk0 mgmtdev vduse; then
        warn "vduse: vdpa dev add name vduse-disk0 失败"
        return 1
    fi

    # 4) 补一次分区重扫与 udev 重探测。
    #    vdpa dev add 之后内核才发 add uevent，此时 QSD 后端可能刚完成
    #    virtqueue 协商，blkid 读分区表/超级块会失败 → 没有 ID_FS_UUID、
    #    不建 by-uuid 链接 → 70-luks.rules 与 generator 的 .device 依赖
    #    都不命中。udevadm settle 只等队列变空，不会重跑 blkid，必须显式
    #    重扫分区表并 trigger --action=change 重新探测。
    #    这一步只负责「让 udev 拿到正确的设备属性」；解密由 udev 按
    #    70-luks.rules / systemd-cryptsetup-generator 生成的 unit 自行触发，
    #    root= 与解密后 dm 设备由 dracut 自己的 finished hooks 等待。
    sleep 1
    for blk in /sys/block/vd*; do
        [ -e "$blk" ] || continue
        blockdev --rereadpt "/dev/${blk##*/}" >/dev/null 2>&1 || true
    done
    udevadm trigger --action=change --subsystem-match=block >/dev/null 2>&1 || true
    udevadm settle >/dev/null 2>&1 || true

    root=$(getarg root=) || root=""
    # getcmdline 会把 /etc/cmdline.d/*.conf 与 /proc/cmdline 拼在一起，
    # getarg 可能返回多个匹配值；只取第一个词，避免整串被当成 UUID。
    set -- $root
    root=${1:-}
    rootdev=""
    case "${root#block:}" in
        UUID=* | LABEL=* | PARTUUID=* | PARTLABEL=*) rootdev=$(label_uuid_to_dev "$root") ;;
        /dev/*) rootdev=${root#block:} ;;
    esac

    # finished gate 只认这个标记；其它等待由 dracut 负责。
    : > /run/vduse/started
    info "vduse: qcow2 已导出，root=$rootdev（等待 udev 触发解密）"
    return 0
}

vduse_qcow2_start "$@"

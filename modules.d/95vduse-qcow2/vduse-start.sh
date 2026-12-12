#!/bin/sh
# initqueue hook：在 dracut 等待 root= 设备时，把 qcow2 经 vduse-blk
# 导出成 virtio 块设备，让 dracut 后续的 sysroot.mount 能挂载它。
#
# 本文件被 source（不是执行），因此：
#   - 用 return 而不是 exit；
#   - 逻辑包在函数里，避免污染调用者的全局变量；
#   - 只使用 /bin/sh 兼容语法（需要 bash 的 exec -a 时显式调用 /usr/bin/bash）。

command -v getarg >/dev/null 2>&1 || . /lib/dracut-lib.sh

# warn / info / ismounted 由 dracut 的 base 与 fs-lib 模块提供。精简过的
# initramfs 里万一没带，给出等价兜底，避免 hook 因函数未定义而中断启动。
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
    local enable host img hostfstype num_queues hostdev imgpath rootdev root retries \
        luksdevs luksarg luksuuid wait_luks ready blk d

    # 只有显式 rd.vduse.enable=1 才启用：镜像在普通虚拟机里启动时
    # 不带这个参数，整套逻辑直接跳过。
    enable=$(getarg rd.vduse.enable=) || enable=""
    [ "$enable" = "1" ] || return 0

    # initqueue 主循环会反复 source 本脚本。用一次性标记防止重复拉起后端
    # （同名 vduse export 重复创建会失败，并留下僵死的 QSD）。
    # 后续轮次什么都不做：设备出现后 udev 会按 70-luks.rules /
    # systemd-cryptsetup-generator 生成的 unit 自行触发解密，dracut 的
    # initqueue/finished/90-crypt.sh 负责等解密后的 dm 设备。
    if [ -e /run/vduse/attempted ]; then
        return 0
    fi
    mkdir -p /run/vduse
    : > /run/vduse/attempted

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
            return 1
            ;;
    esac
    if [ ! -b "$hostdev" ]; then
        udevadm settle >/dev/null 2>&1 || true
        [ -b "$hostdev" ] || hostdev=$(findfs "$host" 2>/dev/null) || hostdev=""
    fi
    if [ ! -b "$hostdev" ]; then
        warn "vduse: 找不到承载分区 $host"
        return 1
    fi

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

    # 4) 让 udev 把 qcow2 里的分区正式登记进 /dev/disk/by-*。
    #
    #    这是 vduse 方案的关键一步：块设备在 vdpa dev add 之后才动态出现，
    #    晚于 udev 的 coldplug。内核发 add uevent 时 QSD 后端可能尚未完成
    #    virtqueue 协商，blkid 读分区表/超级块失败 → 分区没扫出来、
    #    ID_FS_UUID 没设上 → by-uuid 链接不建，依赖 udev 属性的规则
    #    （60-persistent-storage.rules / 70-luks.rules）也不会命中。
    #    udevadm settle 只等事件队列变空，不会重跑 blkid；必须主动
    #    trigger --action=change 重新探测。链接建好后 udev 会按
    #    70-luks.rules（或 systemd-cryptsetup-generator 生成的 unit）自行
    #    触发解密，本脚本不介入解密流程。
    #
    #    **启用 LUKS 时 root= 的语义完全不同**：root=UUID=... 是解密后
    #    文件系统的 UUID，在 initqueue 阶段根本不存在；initqueue 该等的是
    #    LUKS 容器设备（rd.luks.uuid 对应的那块分区）。dracut 的
    #    70crypt/parse-crypt.sh 往 initqueue/finished/90-crypt.sh 写的也是
    #    等解密后的 dm 设备，解密由 systemd-cryptsetup 在 udev 事件后触发。
    #    所以有 LUKS 参数时绝不能去等 root= 那个链接，否则必然死等。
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

    # 收集 LUKS 容器设备。rd.luks.uuid=luks-<uuid> 里的 uuid 是 crypto_LUKS
    # 容器的 ID_FS_UUID（blkid 看到的 UUID），对应 /dev/disk/by-uuid/；
    # rd.luks.partuuid 对应 /dev/disk/by-partuuid/。映射名前缀 luks- 与
    # keysource: 都要剥掉，与 70crypt/parse-crypt.sh 的处理一致。
    luksdevs=""
    for luksarg in $(getargs rd.luks.uuid); do
        luksarg=${luksarg#keysource:}
        luksuuid=${luksarg##luks-}
        [ -n "$luksuuid" ] || continue
        luksdevs="$luksdevs /dev/disk/by-uuid/$luksuuid"
    done
    for luksarg in $(getargs rd.luks.partuuid); do
        luksarg=${luksarg#keysource:}
        luksuuid=${luksarg##luks-}
        [ -n "$luksuuid" ] || continue
        luksdevs="$luksdevs /dev/disk/by-partuuid/$luksuuid"
    done
    luksdevs=${luksdevs# }   # 去掉拼接留下的前导空格，告警输出更干净
    wait_luks=0
    [ -n "$luksdevs" ] && wait_luks=1

    # 给内核一点时间完成设备注册与分区扫描；若 add 时后端未就绪导致分区
    # 扫描失败，内核不会自动重试，这里用 BLKRRPART 显式重扫一次。
    sleep 1
    for blk in /sys/block/vd*; do
        [ -e "$blk" ] || continue
        blockdev --rereadpt "/dev/${blk##*/}" >/dev/null 2>&1 || true
    done

    # 重跑 udev 规则：让 blkid 重新探测、建 /dev/disk/by-* 链接。
    # 加密时 udev 会据此命中 70-luks.rules / 激活解密 unit 的 .device 依赖，
    # 弹出密码提示；本脚本不主动 start 任何 systemd-cryptsetup 服务。
    udevadm trigger --action=change --subsystem-match=block >/dev/null 2>&1 || true
    udevadm settle >/dev/null 2>&1 || true

    retries=60
    ready=0
    while [ "$retries" -gt 0 ]; do
        ready=0
        if [ "$wait_luks" -eq 1 ]; then
            for d in $luksdevs; do
                if [ -e "$d" ]; then ready=1; break; fi
            done
            # 解密已经开始（dm 设备出现）同样算达成
            if [ "$ready" -eq 0 ]; then
                for d in /dev/mapper/luks-*; do
                    if [ -e "$d" ]; then ready=1; break; fi
                done
            fi
        else
            if [ -z "$rootdev" ] || [ -e "$rootdev" ]; then ready=1; fi
        fi
        [ "$ready" -eq 1 ] && break

        udevadm settle >/dev/null 2>&1 || true
        # 每 6 轮再触发一次。每轮都 trigger 会让事件队列始终非空，
        # dracut-initqueue.sh 的 "settle --timeout=0 || continue" 会空转。
        [ $((retries % 6)) -eq 0 ] \
            && udevadm trigger --action=change --subsystem-match=block >/dev/null 2>&1 \
            || true
        sleep 0.5
        retries=$((retries - 1))
    done

    if [ "$ready" -eq 0 ]; then
        if [ "$wait_luks" -eq 1 ]; then
            warn "vduse: LUKS 容器链接 $luksdevs 仍未出现，initqueue 会继续等"
        else
            warn "vduse: $rootdev 仍未出现，initqueue 会继续等待"
        fi
        warn "vduse: 应急手动执行：udevadm trigger --action=change --subsystem-match=block; udevadm settle"
        warn "vduse: 并检查 lsblk -f / cat /etc/crypttab"
        lsblk -f 2>/dev/null >&2 || true
    fi

    : > /run/vduse/started
    if [ "$wait_luks" -eq 1 ]; then
        info "vduse: qcow2 已导出，等待 udev 触发解密（root=$rootdev 解锁后出现）"
    else
        info "vduse: qcow2 已导出，root=$rootdev"
    fi
    return 0
}

vduse_qcow2_start
unset -f vduse_qcow2_start

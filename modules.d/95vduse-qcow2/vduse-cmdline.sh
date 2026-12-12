#!/bin/sh
# cmdline hook：在 systemd-udevd 启动前，根据 rd.vduse.host 动态注册一条
# udev 规则，等承载分区出现时由 systemd 拉起 vduse-qcow2.service。
#
# 与 systemd 解密链同构：systemd-cryptsetup-generator 依据 /etc/crypttab
# 给 dev-disk-by\x2duuid-<LUKS UUID>.device 加 Wants，设备一出现就由
# systemd 启动 systemd-cryptsetup@<映射名>.service；这里则在 cmdline 阶段
# 写 /etc/udev/rules.d/*.rules，用 TAG+="systemd" +
# ENV{SYSTEMD_WANTS}+="vduse-qcow2.service" 让承载分区的 .device unit
# 拉起我们自己的 unit。udev 规则的 RUN 不执行任何命令，也不经过
# initqueue --settled 的 job 队列。
#
# 本文件被 source（不是执行），因此：
#   - 用 return 而不是 exit；
#   - 逻辑包在函数里，避免污染调用者的全局变量；
#   - 只使用 /bin/sh 兼容语法。

command -v getarg >/dev/null 2>&1 || . /lib/dracut-lib.sh

if ! command -v warn >/dev/null 2>&1; then
    warn() { echo "vduse: WARN: $*" >&2; }
fi
if ! command -v info >/dev/null 2>&1; then
    info() { echo "vduse: $*"; }
fi

vduse_qcow2_cmdline() {
    local enable host uuid uuid_filter

    # 显式开关 + 承载分区参数，两者齐备才注册规则。普通虚拟机启动不带
    # rd.vduse.enable=1，也不写 rd.vduse.host，整套逻辑完全不生效。
    enable=$(getarg rd.vduse.enable=) || enable=""
    [ "$enable" = "1" ] || return 0
    host=$(getarg rd.vduse.host=) || host=""
    if [ -z "$host" ]; then
        warn "vduse: rd.vduse.enable=1 但缺少 rd.vduse.host="
        return 0
    fi

    # unit 由 module-setup.sh 装到 $systemdsystemunitdir；缺了就没有
    # SYSTEMD_WANTS 可拉起，提前报清楚，免得只在 journal 里看到
    # "Unit vduse-qcow2.service not found"。
    if [ ! -r /usr/lib/systemd/system/vduse-qcow2.service ] \
        && [ ! -r /etc/systemd/system/vduse-qcow2.service ]; then
        warn "vduse: initramfs 缺少 vduse-qcow2.service"
        return 0
    fi

    mkdir -p /run/vduse /etc/udev/rules.d "$hookdir/initqueue/finished"
    # 只在本启动项注册 finished 条件：后端没起来之前 initqueue 不许结束。
    # systemd 侧的等价顺序保证是 unit 的 Before=initrd-root-device.target；
    # 这里再留一道 dracut 侧的兜底，initqueue 不会在后端就绪前放行。
    if ! cp -f /usr/libexec/vduse-qcow2-finished \
        "$hookdir/initqueue/finished/50-vduse-finished.sh"; then
        warn "vduse: 无法注册 initqueue finished 条件"
        return 0
    fi
    # unit 的 ConditionPathExists 也认这个标记：普通启动里即使误命中
    # 规则，unit 也不会执行。
    : > /run/vduse/enabled

    uuid_filter=""
    case "$host" in
        UUID=*)
            uuid=${host#UUID=}
            case "$uuid" in
                "" | *[!0123456789abcdefABCDEF-]*)
                    warn "vduse: rd.vduse.host 的 UUID 格式无效，udev 将检查所有块设备事件"
                    ;;
                *)
                    uuid_filter=", ENV{ID_FS_UUID}==\"$uuid\""
                    ;;
            esac
            ;;
    esac

    # ACTION=="add|change" 与 70-luks.rules 一致；host 用 UUID= 时按
    # ID_FS_UUID 精确筛选，其余形式（LABEL= / PARTUUID= / /dev/...）不加
    # 过滤，由 vduse-qcow2-start 自己解析 rd.vduse.host 并等该设备就绪。
    #
    # TAG+="systemd" 让 systemd-udevd 为这个块设备建 .device unit；
    # ENV{SYSTEMD_WANTS}+= 给该 device unit 加 Wants，设备一 active，
    # systemd 就启动 vduse-qcow2.service。systemctl start 对已 active
    # 的 unit 是 no-op，不需要 --unique/--onetime 之类的去重。
    printf 'ACTION=="add|change", SUBSYSTEM=="block"%s, TAG+="systemd", ENV{SYSTEMD_WANTS}+="vduse-qcow2.service"\n' \
        "$uuid_filter" > /etc/udev/rules.d/90-vduse-qcow2.rules

    info "vduse: 等待宿主设备事件 $host（systemd unit 触发）"
}

vduse_qcow2_cmdline
unset -f vduse_qcow2_cmdline

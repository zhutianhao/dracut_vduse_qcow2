#!/bin/sh
# cmdline hook：在 systemd-udevd 启动前，根据 rd.vduse.host 动态注册一条
# udev 规则，等承载分区出现时再拉起 vduse 后端。
#
# 与 70crypt/parse-crypt.sh 生成 70-luks.rules 的做法一致：cmdline 阶段写
# /etc/udev/rules.d/*.rules，udev 规则的 RUN 只用 initqueue --settled 把工作
# 排进 dracut-initqueue.service（systemd 侧），慢操作不在 udev worker 里跑。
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
    local enable host initqueue uuid uuid_filter

    # 显式开关 + 承载分区参数，两者齐备才注册规则。普通虚拟机启动不带
    # rd.vduse.enable=1，也不写 rd.vduse.host，整套逻辑完全不生效。
    enable=$(getarg rd.vduse.enable=) || enable=""
    [ "$enable" = "1" ] || return 0
    host=$(getarg rd.vduse.host=) || host=""
    if [ -z "$host" ]; then
        warn "vduse: rd.vduse.enable=1 但缺少 rd.vduse.host="
        return 0
    fi

    # depends() 里的 initqueue 模块提供 /sbin/initqueue；它负责把 udev
    # RUN 的工作排到「事件队列 settle 之后」，与解密模块的机制相同。
    initqueue=$(command -v initqueue) || {
        warn "vduse: initramfs 缺少 initqueue（depends 里的 initqueue 模块）"
        return 0
    }

    mkdir -p /run/vduse /etc/udev/rules.d "$hookdir/initqueue/finished"
    # 只在本启动项注册 finished 条件：后端没起来之前 initqueue 不许结束。
    if ! cp -f /usr/libexec/vduse-qcow2-finished \
        "$hookdir/initqueue/finished/50-vduse-finished.sh"; then
        warn "vduse: 无法注册 initqueue finished 条件"
        return 0
    fi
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
    # ID_FS_UUID 精确筛选，其余形式（LABEL= / PARTUUID= / /dev/...）由
    # vduse-start.sh 用 readlink -f 比对事件设备兜底。
    # $env{DEVNAME} 必须在单引号里交给 printf，由 udev 运行时展开；
    # --unique --onetime 防止同一设备多次事件重复拉起后端。
    printf 'ACTION=="add|change", SUBSYSTEM=="block"%s, RUN+="%s --settled --unique --onetime --name vduse-host-%%k /usr/libexec/vduse-qcow2-start $env{DEVNAME}"\n' \
        "$uuid_filter" "$initqueue" > /etc/udev/rules.d/90-vduse-qcow2.rules

    info "vduse: 等待宿主设备事件 $host"
}

vduse_qcow2_cmdline
unset -f vduse_qcow2_cmdline

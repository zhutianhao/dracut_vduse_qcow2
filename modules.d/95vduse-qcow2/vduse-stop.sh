#!/bin/sh
# pre-shutdown hook：dracut 的 86shutdown/shutdown.sh 会在
# killall_proc_mountpoint /oldroot 与 umount_a 之前 source 这个 hook，
# 这是优雅停止 vduse 后端、让 QEMU 把 qcow2 flush 干净的最后安全窗口。
#
# 注意 /run/initramfs 是 dracut-shutdown.service 从 initramfs 镜像
# **重新解包**出来的，不含启动阶段写的 pid 文件；所以这里以扫描
# /proc 的 argv[0] 为主，pid 文件只作为加速路径。
#
# 同样是被 source 的脚本：用 return / 函数，不用 exit。

command -v getarg >/dev/null 2>&1 || . /lib/dracut-lib.sh

# 同上：日志函数兜底，避免精简 initramfs 里 hook 因函数未定义而失败。
if ! command -v warn >/dev/null 2>&1; then
    warn() { echo "vduse: WARN: $*" >&2; }
fi
if ! command -v info >/dev/null 2>&1; then
    info() { echo "vduse: $*"; }
fi

vduse_qcow2_stop() {
    local f p pid c retries

    # 1) 先摘 vDPA 设备，再让后端退出，顺序与启动时相反。
    if command -v vdpa >/dev/null 2>&1; then
        vdpa dev del vduse-disk0 2>/dev/null \
            || warn "vduse: vdpa dev del 失败（可忽略，继续停后端）"
    fi

    # 2) 找后端 PID。/oldsys/run 是 shutdown.sh 把 /oldroot/run
    #    move 之后的路径，启动时写的 pidfile 可能在那里。
    pid=""
    for f in /run/vduse/qemu-storage-daemon.pid \
             /oldsys/run/vduse/qemu-storage-daemon.pid; do
        [ -r "$f" ] || continue
        read -r pid < "$f" || pid=""
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            break
        fi
        pid=""
    done

    # 兜底：按 argv[0] 扫 /proc（启动时用 exec -a @qemu-storage-daemon）。
    # 不能用 [ -d /proc/$pid ] 判活：PID 为空时它会变成 /proc/ 恒为真。
    if [ -z "$pid" ]; then
        for p in /proc/[0-9]*; do
            [ -r "$p/cmdline" ] || continue
            c=$(tr '\0' '\n' < "$p/cmdline" 2>/dev/null | head -n 1) || continue
            case "$c" in
                @qemu-storage-daemon*) pid=${p##*/}; break ;;
            esac
        done
    fi

    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        retries=15
        while [ "$retries" -gt 0 ] && kill -0 "$pid" 2>/dev/null; do
            sleep 1
            retries=$((retries - 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            warn "vduse: 后端未退出，发送 SIGKILL（qcow2 可能未完全 flush）"
            kill -KILL "$pid" 2>/dev/null || true
            sleep 1
        else
            info "vduse: 后端已正常退出，qcow2 已 flush"
        fi
    else
        warn "vduse: 未找到运行中的后端（pidfile 与 /proc 均无匹配）"
    fi

    # 3) 后端已停，物理分区可以卸载。best-effort：启动/关机时
    #    /run 可能被 move 而出现 stacked mount，所以尝试两次。
    #    失败也不阻断关机，交给 shutdown.sh 的 umount_a 与内核处理。
    umount /run/vduse/dataroot 2>/dev/null || true
    umount /run/vduse/dataroot 2>/dev/null || true
    sync
    return 0
}

vduse_qcow2_stop
unset -f vduse_qcow2_stop

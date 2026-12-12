#!/bin/sh
# 由 vduse-cmdline.sh 复制到 $hookdir/initqueue/finished/50-vduse-finished.sh。
# dracut-initqueue 每轮 source 本文件，返回 0 表示该 finished 条件已满足；
# 后端起来之前一直返回 1，避免 initqueue 在 vduse 设备出现前就结束。
#
# 只在本启动项（/run/vduse/enabled）注册，普通虚拟机启动不受影响。
# 解密后的 dm 设备、root= 设备等仍由 dracut 自己的 90-crypt.sh 与
# devexists-*.sh 负责等待，本文件只管后端是否已导出。

[ -e /run/vduse/enabled ] || return 0
[ -e /run/vduse/started ] && return 0
return 1

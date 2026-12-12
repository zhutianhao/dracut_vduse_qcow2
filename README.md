# 在真机上直接运行 QEMU 安装的 Fedora 镜像（dracut 版）

> 本文是 `deepin_vduse_qcow2` 方案的 **Fedora / dracut 移植版**。
> 启动原理相同（initrd 里拉起用户态 vduse 后端，把 qcow2 导出成 `/dev/vda`），
> 但 initrd 的构建与执行机制从 initramfs-tools 换成了 dracut，
> **内核参数的含义有一处关键反转**，照抄 deepin 版会起不来。

## 0. 为什么要这么做

常规做法有两条路，但都有明显代价：

- **直接在真机安装**：会改动现有磁盘分区，可能影响现有系统，通常需要一整块空闲硬盘或单独的空闲分区。
- **一直跑在虚拟机里**：不碰现有系统，但性能受虚拟化层限制，交互有明显的延迟感。

这里采用第三条路：

- **QEMU 只负责"安装"**：在虚拟环境里把 Fedora 装进一个 qcow2 文件，装完后 QEMU 不再参与日常运行。
- **真机直接启动这个 qcow2**：真机内核启动时，在 initramfs 阶段拉起用户态的 **vduse-blk 后端**（`qemu-storage-daemon`），把 qcow2 暴露成内核可见的 virtio 块设备 `/dev/vda`，再由 dracut 挂载它并 `switch_root`。

得到的是一个跑在真机硬件上的 qcow2 系统：性能接近裸机，同时不影响现有系统、不需要独立分区，镜像可以快照、可以拷贝到别的机器、可以回滚。镜像文件甚至可以放在 NTFS 分区上与 Windows 共存。

QEMU 里只做初始安装、不做用户设置，这份"未初始化"的 qcow2 就是一张干净的分发镜像；各自拷到机器上首次启动时再设各的账户。qcow2 是稀疏文件，200G 只是上限，按实际写入增长，整条链路支持 discard。

一个必须先记住的结论（原因见第 8 节）：**swap 绝对不能放在这个 qcow2 里面**，否则休眠必死。

## 1. 与 deepin / initramfs-tools 版的差异

| 项目 | deepin 版（initramfs-tools） | 本方案（Fedora / dracut） |
| --- | --- | --- |
| initrd 构建 | `/etc/initramfs-tools/` 的 hooks / scripts / modules / conf.d | `/usr/lib/dracut/modules.d/95vduse-qcow2/` 的 `module-setup.sh` + `inst_hook` / `instmods` |
| 重建命令 | `update-initramfs -u` | `dracut -f --kver $(uname -r)` |
| 产物 | `/boot/initrd.img-<kver>` | `/boot/initramfs-<kver>.img` |
| 首次引导 | 下载与内核版本绑定的 **initrd 增量包**，GRUB 写两个 `initrd` | **不需要增量包**，直接生成一份完整 initramfs，GRUB 只写一个 `initrd` |
| `root=` | 指**承载 qcow2 的物理分区**（initrd 第一阶段挂到 `/root`） | 指 **qcow2 内部的根分区**（dracut 最终要 `switch_root` 进去的设备） |
| 物理分区 / 真实根 | `root=` / `realroot=` 两个参数 | `rd.vduse.host=` / `root=` 两个参数 |
| 启动脚本触发 | `boot=qemu-vda`，由 `/init` source | `rd.vduse.enable=1` + `rd.vduse.host=`，cmdline hook 动态注册 udev 规则，承载分区的 `.device` unit 经 `SYSTEMD_WANTS` 拉起 `vduse-qcow2.service` |
| 模块与依赖 | 手工拷贝 `.ko`、`modules.*` 索引、动态库，还要补 cpio 目录条目 | `instmods` 按 `modules.dep` 自动解析，`inst_multiple` 自动带动态库 |
| 关机保护 | 自建 `exitrd.service` + `exitrd_shutdown.sh` 手工解包 initrd | dracut 原生 `pre-shutdown` hook + `dracut-shutdown.service` |
| resume 配置 | `/etc/initramfs-tools/conf.d/resume` | cmdline 的 `resume=`（dracut 只在带该参数时尝试恢复） |
| 根文件系统 | ext4 / ostree | **btrfs + subvol**（Fedora 默认），需要 `rootflags=subvol=root` |

最容易踩的坑是 `root=`：dracut 的 systemd 启动流程由 `dracut-rootfs-generator` 根据 `root=` 生成 `sysroot.mount`，并在 `initrd-root-device.target` 等待这个设备出现。所以 **必须让 `root=` 指向 qcow2 内的根分区**，后端把它导出后 dracut 才能继续；承载 qcow2 的物理分区改用 `rd.vduse.host=` 单独指定。

**启用 LUKS 磁盘加密时还要再分一层**：`root=UUID=...` 是**解密之后** btrfs 文件系统的 UUID，在 initqueue 阶段根本不存在；qcow2 里那块分区本身是 `crypto_LUKS` 容器，它的 UUID 属于 `rd.luks.uuid=`。两个 UUID 完全不同，拿 `blkid` 读 `/dev/vda3` 得到的是后者。initqueue 必须先等 LUKS 容器出现、由 `systemd-cryptsetup` 解锁，`root=` 对应的设备才会出现。详见 5.1 节。

## 2. 整体启动链路

```mermaid
flowchart LR
    A[真机固件 / GRUB2] --> B[dracut initramfs]
    B --> C[cmdline hook 读 rd.vduse.host=<br/>写 90-vduse-qcow2.rules + finished gate]
    C --> D[systemd-udevd 启动<br/>udev 事件触发]
    D --> E[承载分区 add 事件<br/>ID_FS_UUID 匹配<br/>TAG+=systemd]
    E --> F[SYSTEMD_WANTS 给 .device unit 加 Wants<br/>systemd 启动 vduse-qcow2.service]
    F --> G[挂承载分区 → 起 QSD<br/>vduse-blk 导出 qcow2]
    G --> H[vdpa dev add → /dev/vda 及分区<br/>change 重跑 blkid 建 by-* 链接]
    H --> I{启用了 LUKS？}
    I -->|是| J[udev 按 70-luks.rules /<br/>crypttab 生成的 unit 触发解密]
    I -->|否| K[root= 链接直接可用]
    J --> J2[弹出密码提示，解锁出 /dev/mapper/luks-*]
    J2 --> K
    K --> L[sysroot.mount 挂载，switch-root 进入 Fedora]
```

关键点：**"把 qcow2 导出成块设备"这一步运行在用户态**。这是整个方案最特殊的地方，也是休眠死锁的根源。换成 raw + `losetup` 可以全程内核态、没有这个限制，但会失去 qcow2 的快照和真机/虚拟机随时切换的能力。

## 3. 用 QEMU 安装出可启动的 qcow2

```bash
# 200G 是上限，不是预分配大小；qcow2 按实际写入增长。
qemu-img create -f qcow2 fedora.qcow2 200G

qemu-system-x86_64 -enable-kvm -m 8192 -smp 4 \
  -drive file=fedora.qcow2,if=virtio,cache=writeback \
  -cdrom Fedora-Workstation-Live-x86_64.iso -boot d \
  -net nic -net user
```

按 Fedora 安装提示一路装完即可，分区用默认的自动分区：会得到一个 EFI 分区、一个独立的 `/boot`（ext4）、一个 btrfs 根分区（根在 `root` subvol 里）。**虚拟机里装了什么 bootloader 不重要**——真机用的是自己宿主系统的 GRUB，内核和 initramfs 是从 `/boot` 分区里取出来的两个普通文件。

若安装时勾选了"加密我的数据"，第三块分区会是 `crypto_LUKS` 容器，里面才是 btrfs。此时 `root=` 与 `rd.luks.uuid=` 需要**两个不同的 UUID**（见 5.1 节）；`install.sh` 会额外校验 initramfs 里有没有 crypt 组件。

装完重启一次、确认能进系统，然后：

1. 把本目录 `dracut_vduse_qcow2` 拷进虚拟机（共享目录 / `scp` / 网络均可）；
2. 在 **Fedora 系统里**跑一次 `install.sh`（下一节）；
3. 关机，之后不再启动虚拟机。

用户账户等初始设置可以留到真机首次启动时做，镜像保持可分发状态；`install.sh` 装的是系统级配置，不会触发首次设置向导。

## 4. 在 Fedora 里安装 dracut 模块、生成 initramfs

先确认依赖齐备（缺失时 `dnf provides '*/<文件名>'` 可查包名）：

```bash
sudo dnf install qemu-storage-daemon iproute ntfs-3g
modinfo vduse virtio_vdpa vdpa          # 三个模块必须都存在
```

然后：

```bash
cd ~/dracut_vduse_qcow2
sudo bash install.sh
```

`install.sh` 做五件事：

| 动作 | 位置 |
| --- | --- |
| 安装 dracut 模块 | `/usr/lib/dracut/modules.d/95vduse-qcow2/`（module-setup.sh、vduse-cmdline.sh、vduse-start.sh、vduse-finished.sh、vduse-qcow2.service、vduse-stop.sh） |
| 写 dracut 配置 | `/etc/dracut.conf.d/50-vduse-qcow2.conf`（`add_dracutmodules+=" vduse-qcow2 "`） |
| 确认关机服务 | `systemctl enable dracut-shutdown.service`（Fedora 默认已启用） |
| 重建 initramfs | `dracut -f --kver $(uname -r)` → `/boot/initramfs-<kver>.img` |
| 校验产物 | `lsinitrd` 确认 QSD、vdpa、三个 `.ko`、cmdline hook、`vduse-qcow2.service`、`/usr/libexec/vduse-qcow2-start` 与 finished 条件都在里面 |

模块默认**不会**打进普通 initramfs（`check()` 返回 255），只有配置文件显式列出才包含；运行时还要 cmdline 同时带 `rd.vduse.enable=1` 与 `rd.vduse.host=` 才会注册 udev 规则、触发后端。所以**同一份 qcow2 在普通 QEMU 虚拟机里启动完全不受影响**，不会去找 vduse 设备。

`installkernel()` 里用 `hostonly='' instmods ...` 是关键：Fedora 默认 `hostonly=yes`，生成 initramfs 时 vduse 模块在虚拟机里没加载，不强制会被 `instmods` 跳过。

### 在 Fedora Live 环境 / 宿主系统里生成 initramfs

如果不想进 qcow2 里的 Fedora（例如它还没配好、或手头只有安装光盘），
也可以直接在 Live/宿主里生成 initramfs。这时**必须额外给 `--crypttab`**，
否则 initramfs 里没有 `/etc/crypttab`，解密永远不会触发（原理见 5.1 节）。

```bash
# ① 连接 qcow2，解密并挂上 btrfs 根，取出目标系统的 /etc/crypttab
sudo modprobe nbd
sudo qemu-nbd --connect=/dev/nbd0 /mnt/data/fedora/fedora.qcow2
sudo cryptsetup luksOpen /dev/nbd0p3 luks-tmp         # 输入密码；容器 UUID 见 5.1
sudo mkdir -p /mnt/sysroot
sudo mount -o subvol=root /dev/mapper/luks-tmp /mnt/sysroot
sudo mount /dev/nbd0p2 /mnt/sysroot/boot               # Fedora 的 /boot 是独立分区
sudo cp /mnt/sysroot/etc/crypttab /tmp/fedora-crypttab
sudo cp /mnt/sysroot/boot/vmlinuz-7.2.11-300.fc45.x86_64 /mnt/data/fedora/

# ② 生成 initramfs，直接输出到真机 GRUB 要读的目录
cd ~/dracut_vduse_qcow2
sudo bash install.sh --crypttab /tmp/fedora-crypttab \
    --kver 7.2.11-300.fc45.x86_64 \
    --out /mnt/data/fedora/initramfs-7.2.11-300.fc45.x86_64.img
```

要点：

- `--crypttab` 把目标系统的 crypttab 作为模块资源带进构建机，
  `module-setup.sh` 会强制写到 initramfs 的 `/etc/crypttab`（覆盖
  `70crypt` 的 hostonly 过滤结果）；生成后 `lsinitrd` 会校验它存在，
  缺了直接报错。不会覆盖构建环境自身的 `/etc/crypttab`。
- **Live 环境还必须强制加 `crypt` 与 `systemd-cryptsetup` 两个 dracut 模块**，
  `install.sh --crypttab` 已自动加 `--add "crypt systemd-cryptsetup"`。原因见
  5.1 节「Live 环境生成的镜像缺解密组件」：少了它们，`/etc/crypttab` 塞进去了
  也不会有 generator 生成解密 unit。生成后脚本会用 `lsinitrd` 校验
  `systemd-cryptsetup-generator`、`systemd-cryptsetup` 与 `cmdline/30-parse-crypt.sh`，
  缺任一项直接报错。
- `--kver` 必须与 `vmlinuz` 版本一致。Live 内核版本若与目标不同，
  `modinfo` 检查会失败：要么把目标系统的 `/lib/modules/<kver>` 挂进来，
  要么干脆进 qcow2 里的 Fedora 跑 `install.sh`（更省事）。
- `--out` 可以直接写到宿主承载分区（上例是 `/mnt/data/fedora/`），
  省得再从 `/boot` 复制；省略时默认生成到 `/boot/initramfs-<kver>.img`。
- 不带 `--crypttab` 时脚本按老方式运行（在目标系统内部），也会检查
  `/etc/crypttab` 是否进了镜像并在缺失时告警。
- `vmlinuz` 已在步骤 ① 从挂好的 `/boot` 分区拷出。若改用
  `extract-boot-files.sh` 取，**务必加第 5 个参数 `--vmlinuz-only`**，
  否则它会把 qcow2 里那份不含 vduse 模块的旧 initramfs 覆盖掉新生成的。
- 上面的分区号按实际调整；未加密安装时不需要 `cryptsetup luksOpen`，
  也不必给 `--crypttab`。生成完卸载分区并 `qemu-nbd --disconnect /dev/nbd0`。

## 5. 真机侧：取出启动文件、取 UUID、加 GRUB 启动项

以下都在**真机宿主系统**上做（宿主可以是 Fedora，也可以是 deepin/Ubuntu；GRUB 命令按宿主系统选）。三个文件都放到 `/fedora_img/`：

| 文件 | 来源 |
| --- | --- |
| `vmlinuz-<kver>` | qcow2 内 `/boot` 分区 |
| `initramfs-<kver>.img` | qcow2 内 `/boot` 分区，`install.sh` 生成的那份 |
| `fedora.qcow2` | 镜像本体 |

先放一个空标记文件，让 GRUB 不必写死 `(hd0,gptN)`：

```bash
sudo mkdir -p /fedora_img
sudo touch /fedora_img/.fedora_img_root
```

### 用 qemu-nbd 取文件与 UUID

```bash
sudo modprobe nbd max_part=8
sudo qemu-nbd --connect=/dev/nbd0 /fedora_img/fedora.qcow2
lsblk -f /dev/nbd0        # 看清 EFI / boot / btrfs root 各是哪个分区
```

本目录的辅助脚本可以一步完成取文件 + 打印 UUID（分区号按 `lsblk` 结果替换）：

```bash
sudo ./extract-boot-files.sh /fedora_img/fedora.qcow2 \
     /dev/nbd0p2 /dev/nbd0p3 /fedora_img
```

若 initramfs 是第 4 节那样在 Live 环境里用 `install.sh --out` 单独生成的，
给脚本加第 5 个参数 `--vmlinuz-only`，只取 vmlinuz，避免把新 initramfs
覆盖成 qcow2 里的旧版。

等价的手工流程：

```bash
sudo mkdir -p /mnt/fedboot
sudo mount -o ro /dev/nbd0p2 /mnt/fedboot       # /boot 分区
KVER=$(ls -1v /mnt/fedboot/vmlinuz-* | tail -1 | sed 's|.*/vmlinuz-||')
sudo cp /mnt/fedboot/vmlinuz-$KVER /mnt/fedboot/initramfs-$KVER.img /fedora_img/
# 顺便抄下 BLS 的 options 行，rootfstype / rootflags 以它为准
cat /mnt/fedboot/loader/entries/*.conf
sudo umount /mnt/fedboot

# ① 非加密：qcow2 内根分区 UUID -> root=
#    加密：这是 LUKS 容器 UUID -> rd.luks.uuid=luks-<这个值>；
#          root= 要解密后 btrfs 的 UUID，从上面的 BLS options 抄
sudo blkid -o value -s UUID /dev/nbd0p3
sudo blkid -o value -s TYPE /dev/nbd0p3      # 输出 crypto_LUKS 说明加密了
# ② 承载 /fedora_img 的物理分区 UUID -> rd.vduse.host=
sudo blkid -o value -s UUID $(findmnt -no SOURCE -T /fedora_img)

sudo qemu-nbd --disconnect /dev/nbd0
```

注意：

- `-L <label>` 只把卷标换成设备名，**不是 UUID**；取 UUID 一律用 `blkid -o value -s UUID`。
- Fedora 的 `/boot` 是独立分区，不要把 btrfs 根分区当 `/boot` 挂。
- **加密安装时 `blkid` 读 `/dev/nbd0p3` 得到的是 LUKS 容器 UUID（`rd.luks.uuid`），不是 `root=`**。`root=` 是解密后 btrfs 的 UUID，只能从 BLS `options` 行的 `root=` 抄。两者关系见 5.1 节。
- `ro`、`rootflags=subvol=root`、`rd.luks.uuid=` 等参数直接从 `/boot/loader/entries/*.conf` 的 `options` 行抄，别自己猜 subvol 名。安装时若选了 ext4，改成 `rootfstype=ext4` 并去掉 `rootflags`。
- **`extract-boot-files.sh` 默认会同时覆盖 initramfs**；在 Live 环境里用 `--out` 生成过 initramfs 时必须用 `--vmlinuz-only`。

### 添加 GRUB 启动项

编辑宿主系统的 `/etc/grub.d/40_custom`，追加（模板见 `grub.d/40_vduse_qcow2.example`）：

```bash
menuentry 'Fedora (qcow2 / vduse)' {
    search --file --set=root /fedora_img/.fedora_img_root
    linux /fedora_img/vmlinuz-<KVER> \
        root=UUID=<解密后 btrfs 的 UUID，从 BLS options 的 root= 抄> \
        ro rootflags=subvol=root \
        rd.luks.uuid=luks-<LUKS 容器 UUID> \
        rd.vduse.enable=1 \
        rd.vduse.host=UUID=<承载 qcow2 的物理分区 UUID> \
        rd.vduse.img=/fedora_img/fedora.qcow2
    initrd /fedora_img/initramfs-<KVER>.img
}
```

**没有启用磁盘加密的话，删掉 `rd.luks.uuid` 那一行**，`root=` 直接用 `blkid -o value -s UUID /dev/nbd0p3` 的结果即可。模板见 `grub.d/40_vduse_qcow2.example`。排查启动问题时再临时加 `rd.debug loglevel=7`；加密场景别长期开着，警告刷屏会盖住输入密码的提示（见 5.1 节与附录 B）。

### 5.1 启用 LUKS 时的两个 UUID 与启动顺序

Fedora 加密安装后，qcow2 内的布局是 `EFI + /boot(ext4) + crypto_LUKS 容器`，容器里才是 btrfs 根。于是有两个 UUID，千万别混：

| 参数 | UUID 来自 | 真机启动时的设备 |
| --- | --- | --- |
| `rd.luks.uuid=luks-…` | `blkid -o value -s UUID /dev/nbd0p3`（`TYPE=crypto_LUKS`） | `/dev/vda3`，LUKS 容器 |
| `root=UUID=…` | BLS `options` 行的 `root=`（解密后 btrfs 的 UUID） | `/dev/mapper/luks-…` |

启动顺序：

1. `cmdline/95-vduse-cmdline.sh` 按 `rd.vduse.host=UUID=…` 写 `/etc/udev/rules.d/90-vduse-qcow2.rules`；承载分区的 `add` 事件命中 `ENV{ID_FS_UUID}` 后，规则的 `TAG+="systemd"` + `ENV{SYSTEMD_WANTS}+="vduse-qcow2.service"` 给该 `.device` unit 加 Wants，systemd 启动 `vduse-qcow2.service` 执行 `/usr/libexec/vduse-qcow2-start`（与 `systemd-cryptsetup-generator` 触发解密 unit 的机制相同）；
2. 启动脚本挂承载分区、起 QSD、`vdpa dev add`，内核出现 `/dev/vda3`；随后 `blockdev --rereadpt` 加 `udevadm trigger --action=change --subsystem-match=block` 让 blkid 重新探测并建 `/dev/disk/by-uuid/<LUKS UUID>` 链接；
3. udev 在设备就绪后自行触发解密：`70-luks.rules` 的 `RUN` 规则或 `systemd-cryptsetup-generator` 依据 `/etc/crypttab` 生成的 unit 被 `dev-disk-by\x2duuid-<LUKS UUID>.device` 激活，真机弹出密码提示。启动脚本 **不需要** 主动点火；
4. 解锁后 `/dev/mapper/luks-…` 出现，udev 为其中的 btrfs 建 `/dev/disk/by-uuid/<root UUID>`，`parse-root.sh` 的 `devexists-*.sh` 与 `parse-crypt.sh` 的 `90-crypt.sh` 同时通过；
5. `sysroot.mount` 按 `root=` 挂载，switch root。

**启用 LUKS 时 initqueue 等的是解密后的 dm 设备，不是 `root=` 的那个 UUID。** 现在没有脚本去轮询 `rd.luks.uuid`：`initqueue/finished/50-vduse-finished.sh` 只等后端导出完成（`/run/vduse/started`），`90-crypt.sh` 等 `/dev/mapper/luks-*`，`devexists-*.sh` 等 `root=` 链接，由 dracut 依次放行。密码是在真机控制台（Plymouth / systemd-ask-password）输入的，与虚拟机无关。

#### 解密由 udev 触发，不需要额外点火

设备就绪后 udev 会自行走完解密流程，启动脚本只负责把 `/dev/disk/by-uuid/<LUKS UUID>` 链接建出来，不重放 `--action=add`、不 `systemctl daemon-reload`、也不 `systemctl start` 解密服务。

两条触发路径都由 udev 驱动：`70crypt/parse-crypt.sh` 在 `DRACUT_SYSTEMD=1` 时生成的 `70-luks.rules` 里 `RUN+="<initqueue> --settled … systemctl start systemd-cryptsetup@…"`（`crypttab_contains "$luksid"` 为真时整条规则会被跳过），或 systemd 自带的 `systemd-cryptsetup-generator` 依据 `/etc/crypttab` 生成的 `systemd-cryptsetup@<映射名>.service`（`Requires=dev-disk-by\x2duuid-<LUKS UUID>.device`，由 device unit 的 Wants 直接拉起）。注意前者**仍用 `initqueue --settled`**，但队列里排的只是 `systemctl start`，真正干活的始终是 systemd unit；后者则完全不经 initqueue。本方案的 `SYSTEMD_WANTS` 走的是后者这条路径，详见第 7 节。

> 实测坑：开了 `rd.debug loglevel=7` 后控制台会不停刷警告，密码提示被刷掉看不见，看起来像「卡在 `90-crypt.sh` 不解密」，实际输入密码就能正常解锁。调试加密启动项时先去掉 `rd.debug`（或降低 `loglevel`），别急着加点火逻辑。

#### initramfs 里必须有 /etc/crypttab

另一个坑，且**在 Fedora Live 环境里生成 initramfs 时必然踩到**（见第 4 节）：`systemd-cryptsetup-generator` 要从 `/etc/crypttab` 读映射名、keyfile 和 options 才能生成解密 unit。在 Live/宿主环境里跑 `dracut`，读到的是 **Live 自己**的 `/etc/crypttab`（通常是空的）；`70crypt` 的 hostonly 过滤也不会保留目标系统的条目。结果 initramfs 里没有 `/etc/crypttab`，generator 不生成任何 unit，`70-luks.rules` 里的 `systemctl start systemd-cryptsetup@….service` 即使命中也没有 unit 可启动 —— 表现同样是「容器链接都在，却一直卡在 `90-crypt.sh`」。

`install.sh --crypttab <目标系统的 /etc/crypttab>` 就是为此加的：它把 crypttab 作为模块资源带进构建机，`module-setup.sh` 编号 95、在 `70crypt` 之后安装，强制覆盖写入 initramfs 的 `/etc/crypttab`；生成后 `lsinitrd` 会校验它确实存在，缺了直接报错。**crypttab 是解密 unit 的来源，缺了就无法解锁**；至于触发，交给 udev 即可。

#### Live 环境生成的镜像缺解密组件

还有一个只会在 Live/宿主环境生成时踩到的坑，表现同样是「容器链接都在，但就是不弹密码」：`dracut` 默认 `hostonly=yes`，在 Live 里只能看到光盘和宿主磁盘，`host_fs_types` 里没有 `crypto_LUKS`。于是 `70crypt` 和 `71systemd-cryptsetup` 的 `check()` 都返回 **255（仅在显式指定时包含）** 而被跳过，initramfs 里缺：

| 缺失项 | 由谁提供 | 后果 |
| --- | --- | --- |
| `cmdline/30-parse-crypt.sh` | `70crypt` | 启动时没人生成 `/etc/udev/rules.d/70-luks.rules` 和 `initqueue/finished/90-crypt.sh` |
| `systemd-cryptsetup-generator` | `71systemd-cryptsetup` | `/etc/crypttab` 有条目也不生成 `systemd-cryptsetup@<映射名>.service`；`systemctl status` 报 `Unit … could not be found` |
| `systemd-cryptsetup` helper | `71systemd-cryptsetup` | 解密 unit 的 `ExecStart` 不存在 |
| `libcryptsetup.so.*` | `71systemd-cryptsetup` | helper 起不来 |

更隐蔽的是：`parse-crypt.sh` 生成 `70-luks.rules` 时有 `if ! crypttab_contains "$luksid"`，目标系统的 `/etc/crypttab` 里有该 UUID，`RUN+="… systemctl start systemd-cryptsetup@…"` 这条规则**不会生成**，解密完全依赖 generator 生成的 unit。所以即使 `70crypt` 在、`71systemd-cryptsetup` 不在，udev 规则也不会点火。两条路径一起断，就是"什么都不发生"。

在**已安装好的 Fedora 里**生成时，`host_fs_types` 能检测到本机的 `crypto_LUKS`（或 `/etc/crypttab`），两个模块自动包含，所以同一份脚本生成的镜像能正常解密——差异不在镜像里的 vduse 脚本，而在 dracut 的模块选择。

`install.sh` 在给出 `--crypttab` 时会自动加 `--add "crypt systemd-cryptsetup"` 强制包含（`--add` 是 `add_dracutmodules` 的追加，不影响 `50-vduse-qcow2.conf`），并在生成后用 `lsinitrd` 硬性校验上面几项。手工跑 dracut 时记得自己加：

```bash
sudo dracut -f --kver <KVER> --add "crypt systemd-cryptsetup" <输出文件>
```

对比两份镜像时，用这条命令看差异最直观：

```bash
sudo lsinitrd <initramfs> | grep -E 'systemd-cryptsetup|parse-crypt|crypt-lib|70-luks|crypttab'
```

重新生成 GRUB 配置（**用宿主系统的命令**）：

```bash
# 宿主是 Fedora/RHEL 系
sudo grub2-mkconfig -o /etc/grub2.cfg                       # BIOS
sudo grub2-mkconfig -o /etc/grub2-efi.cfg                   # UEFI，或
sudo grub2-mkconfig -o /boot/efi/EFI/fedora/grub.cfg        # 视发行版而定

# 宿主是 deepin / Ubuntu 系
sudo update-grub
```

UEFI 且开启 Secure Boot 的宿主若不接受 `linux` / `initrd`，换成 `linuxefi` / `initrdefi`。调试期保留 `rd.debug loglevel=7` 能看到 initqueue 日志，但**加密启动项别长期开着**：它会不停刷警告，把输入密码的提示刷出屏幕，看起来像卡死；真要排查解密问题，先去掉 `rd.debug` 再试。稳定后可去掉 `rd.debug`。

重启选这一项即可。进入系统后，承载 qcow2 的物理分区挂在 `/run/vduse/dataroot/`，所以真机上的 `/fedora_img/` 在 Fedora 里对应 `/run/vduse/dataroot/fedora_img/`。

## 6. 内核命令行参数

| 参数 | 作用 |
| --- | --- |
| `root=UUID=...` | **qcow2 内部**根分区，dracut 最终挂到 `/sysroot`；启用 LUKS 时这是**解密后** btrfs 的 UUID（从 BLS `options` 抄），不是 LUKS 容器的 UUID |
| `rootfstype=` / `rootflags=` | 从 BLS `options` 抄；Fedora 默认 `btrfs` + `subvol=root` |
| `rd.vduse.enable=1` | 启用本方案；不带则完全跳过（普通虚拟机启动） |
| `rd.luks.uuid=luks-…` | 加密安装时必填：LUKS 容器 UUID。dracut 用它生成 `70-luks.rules` 与 `90-crypt.sh` 的等待/触发条件，`systemd-cryptsetup` 靠它解锁；未加密时删掉 |
| `rd.vduse.host=UUID=...` | 承载 qcow2 的物理分区；支持 `LABEL=` / `PARTUUID=` / `/dev/...` |
| `rd.vduse.img=/fedora_img/fedora.qcow2` | 镜像相对该物理分区根目录的路径 |
| `rd.vduse.hostfstype=ntfs3` | 可选，承载分区是 NTFS 时指定；默认 `auto` |
| `rd.vduse.num_queues=4` | 可选，vduse 多队列数，默认 `1` |
| `rd.retry=60` | 可选，initqueue 等待上限（默认 180）；finished gate 只等后端导出，QSD 由 `vduse-qcow2.service` 拉起 |
| `rd.debug` / `rd.break=cmdline` / `rd.break=initqueue` | 调试：打印详细日志 / 在 cmdline hook 前 / 在 initqueue 前进 emergency shell |

放在 NTFS 分区与 Windows 共存时，模块已经用 `instmods ntfs3` 把内核 NTFS 驱动打进 initramfs，加 `rd.vduse.hostfstype=ntfs3` 即可；老内核没有 ntfs3 时才需要 `ntfs-3g`（`rd.vduse.hostfstype=ntfs-3g`）。

## 7. initramfs 里到底发生了什么

systemd 版 dracut 的启动顺序（`man dracut.bootup`）：

```
dracut-cmdline.service → dracut-pre-udev.service → systemd-udevd
→ dracut-pre-trigger.service → systemd-udev-trigger.service
→ dracut-initqueue.service → sysinit.target
→ initrd-root-device.target → dracut-pre-mount.service
→ sysroot.mount → dracut-mount.service → initrd.target
→ dracut-pre-pivot.service → initrd-switch-root
```

本模块**不用 initqueue 轮询**，而是「cmdline hook 动态注册 udev 规则 → systemd unit」，与 `systemd-cryptsetup-generator` 给 device unit 加 Wants 触发解密 unit 的机制同构。

#### 为什么用 systemd unit，而不是 initqueue --settled

`/sbin/initqueue` 做的事很简单：把命令写成 `$hookdir/initqueue/settled/<job>.sh`，由 `dracut-initqueue.service` 里的 `dracut-initqueue.sh` 主循环在 `udevadm settle --timeout=0` 返回后 source 执行。它只是一层 job 队列，没有状态机、依赖图或失败语义：

| | `initqueue --settled` 排裸脚本 | systemd unit（本方案） |
| --- | --- | --- |
| 状态 | `initqueue/settled/*.sh` 里一段被 source 的 shell，结果只在日志里 | `active` / `failed`；`systemctl status vduse-qcow2.service`、`journalctl -u`、`StandardOutput=journal+console` |
| 顺序 | 与 `systemd-cryptsetup@.service` 没有依赖边，只能靠 `/run/vduse/started` + finished gate 带外同步 | `Before=cryptsetup.target initrd-root-device.target`，接入 systemd 启动事务图 |
| 生命周期 | 在 `dracut-initqueue.service` 的 cgroup 里跑，fork 出去的 QSD 归属不清 | 自己的 cgroup；`Type=oneshot` + `RemainAfterExit=yes` + `KillMode=process` 明确让 QSD 存活 |
| 幂等 / 重试 | 靠 `--unique --onetime --name` 与标记文件去重，失败只能等下一次事件重新排队 | `systemctl start` 对已 active 的 unit 是 no-op；failed 后后续 `SYSTEMD_WANTS` 事件可重新拉起 |
| 循环依赖 | `dracut-initqueue.sh` 一旦 `check_finished` 成立就 `break`，`initqueue/settled/` 里未执行的 job 再没机会 | systemd 事务调度，与 initqueue 循环是否还活着无关 |

上游 `70crypt` 的 systemd 分支**同样保留 `--settled`**（`RUN+="<initqueue> --settled … systemctl start systemd-cryptsetup@….service"`），只是为了等 udev 队列 settle；差别在于**执行层是 unit**。Fedora 加密安装的常见路径（`/etc/crypttab` 已有条目、`crypttab_contains` 为真）连这条规则都不生成，完全靠 generator 给 device unit 加 Wants —— 本方案照搬这条，连 `--settled` 也省掉。

1. **`cmdline/95-vduse-cmdline.sh`**：`dracut-cmdline.service` 阶段执行，早于 `systemd-udevd`。仅在 `rd.vduse.enable=1` 且给了 `rd.vduse.host=` 时：
   - 写 `/etc/udev/rules.d/90-vduse-qcow2.rules`，形如 `ACTION=="add|change", SUBSYSTEM=="block", ENV{ID_FS_UUID}=="<host UUID>", TAG+="systemd", ENV{SYSTEMD_WANTS}+="vduse-qcow2.service"`。`host` 用 `UUID=` 时按 `ID_FS_UUID` 精确筛选；`LABEL=` / `PARTUUID=` / `/dev/...` 或非法 UUID 时不加过滤，由启动脚本自己解析 `rd.vduse.host` 并等该设备就绪。
   - 把 `/usr/libexec/vduse-qcow2-finished` 复制到 `initqueue/finished/50-vduse-finished.sh`，只在本启动项注册 finished 条件，并写 `/run/vduse/enabled`（unit 的 `ConditionPathExists` 也认它）。

   `TAG+="systemd"` 让 systemd-udevd 为该块设备建 `.device` unit，`ENV{SYSTEMD_WANTS}+=` 给这个 device unit 加 Wants；设备一 active，systemd 就启动 `vduse-qcow2.service`。规则里没有 `RUN`，udev worker 不执行任何外部命令。
2. **`vduse-qcow2.service`**：`Type=oneshot`、`RemainAfterExit=yes`、`KillMode=process`、`DefaultDependencies=no`、`TimeoutStartSec=0`，`ExecStart=/usr/libexec/vduse-qcow2-start`。`RemainAfterExit` + `KillMode=process` 是关键——脚本把 QSD fork 到后台后自己退出，unit 保持 active，cgroup 不会被清理，QSD 才能继续服务 I/O；`Before=initrd-root-device.target` 让 root 设备就绪点不会越过后端。
3. **`/usr/libexec/vduse-qcow2-start`**：无命令行参数，从 `rd.vduse.host=` 解析承载分区（`label_uuid_to_dev` / `findfs`，短循环等节点就绪）：挂承载分区 → `modprobe vduse` → 起 `qemu-storage-daemon`（`vduse-blk` export）→ `vdpa dev add` → `blockdev --rereadpt` 重扫分区表 → **`udevadm trigger --action=change --subsystem-match=block` 重跑 blkid** → 写 `/run/vduse/started`。

   这一步不能只 `udevadm settle`：vduse 的 virtio 块设备在 `vdpa dev add` 之后才出现，晚于 udev coldplug；内核发 `add` uevent 时 QSD 后端可能尚未完成 virtqueue 协商，blkid 读分区表/超级块失败，链接就建不出来，之后也不会有第二个 uevent 重跑规则。加密时更要命——`70-luks.rules` 与 generator 的 `.device` 依赖都依赖同一批 udev 属性，规则不命中就永远不弹密码提示。

   **LUKS 场景没有额外步骤**：容器链接建好后 udev/systemd 会自行触发解密（`70-luks.rules` 或 `/etc/crypttab` 生成的 unit），脚本不重放 `add` 事件、不 `daemon-reload`、不 `systemctl start` 解密服务；`initqueue/finished/90-crypt.sh` 由 dracut 自己负责等 `/dev/mapper/luks-*`。
4. **`initqueue/finished/50-vduse-finished.sh`**（动态注册）：只检查 `/run/vduse/started`，后端没起来就返回 1 让 initqueue 继续等；成功后 dracut 移除该条件。这是 dracut 侧的兜底，与 unit 的 `Before=` 互补。`devexists-*.sh` 与 `90-crypt.sh` 照常等 `root=` 与解密后的 dm 设备。
5. **`pre-shutdown/50-vduse-stop.sh`**：关机时 `86shutdown/shutdown.sh` 在 `killall` / `umount` 之前 source，先 `vdpa dev del` 再优雅停 QSD 并 `sync`，保证 qcow2 落盘。

QSD 的 `argv[0]` 被 `exec -a` 设成 `@qemu-storage-daemon`：`@` 前缀是 systemd 的约定，switch-root 与 shutdown 的 killall 会跳过这类进程，后端才能活到真实系统里继续处理 I/O。

## 8. 休眠（S4）的限制

**结论：swap 不能放在 qcow2 内，必须放在物理磁盘上，否则 S4 休眠必然卡死。**

原因是本方案的块 I/O 依赖用户态进程。内核执行休眠时会先 `freeze_processes()` 冻结所有用户态进程，再把内存镜像写到 swap；而 qcow2 的每一次读写都要由用户态的 vduse 后端处理。若 swap 位于 qcow2 内，就形成循环等待：内核等 I/O 完成、I/O 等后端响应、后端已被冻结。S3 待机不受影响，因为冻结期间不需要写几 GiB 镜像。

systemd 版 dracut 的休眠恢复由 `systemd-hibernate-resume-generator` 按 cmdline 的 `resume=` 触发；本方案的 GRUB 启动项不带这个参数，所以**默认就不会尝试恢复**，比 initramfs-tools 版还省事。要启用休眠，把 swap 建在承载 qcow2 的物理分区（或另一块物理盘）上，然后在 GRUB 参数里加：

```
resume=UUID=<物理分区 UUID> resume_offset=<swapfile 偏移>
```

`resume_offset` 用 `sudo filefrag -v <swapfile>` 取第一段的物理偏移，`install.sh` 不改动你的 swap 布局。不需要休眠就直接 `sudo systemctl mask hibernate.target hybrid-sleep.target`。

推广开来：**任何在用户态被冻结期间仍需要块 I/O 的东西，都不能依赖用户态后端**；swap 只是最典型的例子。

## 9. 关机保护

dracut 自带关机回到 initramfs 的机制：`dracut-shutdown.service` 在关机前把当前内核的 initramfs 恢复到 `/run/initramfs`，`systemd-shutdown` pivot 回去后执行 `86shutdown/shutdown.sh`，它会依次 source `pre-shutdown` 与 `shutdown` hooks。

本模块的 `vduse-stop.sh` 注册在 `pre-shutdown`，位置在 `killall_proc_mountpoint /oldroot` 和 `umount_a` **之前**，是停后端最安全的窗口：

- `vdpa dev del vduse-disk0` 先摘设备；
- 按 `argv[0]` 扫 `/proc` 找到 `@qemu-storage-daemon`（pidfile 是运行时写的，重新解包的 initramfs 里不一定有，所以以扫描为主）；
- `SIGTERM` 并等待最多 15 秒，超时才 `SIGKILL`；
- `umount` 承载分区（best-effort，可能 stacked 两层，所以试两次）+ `sync`。

`install.sh` 会确认 `dracut-shutdown.service` 已启用。如果 `systemctl is-enabled dracut-shutdown.service` 不是 enabled，手工 `sudo systemctl enable dracut-shutdown.service`。

## 10. 日常维护

- **内核升级要同步**：`add_dracutmodules` 写在了 `/etc/dracut.conf.d/`，所以 Fedora 每次装新内核时 `kernel-install` / `dracut` 会自动把 vduse 组件打进新 initramfs，**不用重跑 `install.sh`**。但真机 `/fedora_img/` 下的是取出来的副本，所以每次升级后仍需：在 Fedora 里确认新 `/boot/initramfs-<新kver>.img` 生成 → 用 `extract-boot-files.sh` 重新取 `vmlinuz` 和 `initramfs` 覆盖 `/fedora_img/` 里的旧文件 → 回宿主系统改 GRUB 启动项里的两个文件名。
- **换镜像 / 换机器**：只需改 `rd.vduse.img=` 和 `rd.vduse.host=`；`root=`（以及加密时的 `rd.luks.uuid=`）是 qcow2 内的 UUID，只要不重建里面的文件系统就不变，宿主换成哪台机器都一样。
- **快照代替重装**：`qemu-img snapshot` 回滚比在真机上重装省事得多。
- **I/O 性能**：可用 `rd.vduse.num_queues=4` 开多队列；后端保持 `discard=unmap`，guest 侧用 `discard` 挂载或 `fstrim.timer` 才能回收空间。
- **不要把启动关键组件放进 qcow2**：除了 swap，initramfs 阶段要访问的一切（内核模块、固件、resume 设备）都必须在物理分区上。

## 11. 小结

本质仍是：**用 QEMU 完成安装和镜像制作，用 initramfs + vduse 把 qcow2 变成真机可启动的根文件系统**。移植到 dracut 之后，最麻烦的两件事反而变简单了——模块依赖由 `instmods` 自动解析，关机保护由 dracut 原生 hook 接管；代价是要记住 `root=` 现在指的是 qcow2 内的根分区，以及 Fedora 的 btrfs subvol 参数。把这两点、加密时"`root=` 与 `rd.luks.uuid` 是两个 UUID、initqueue 等的是容器"，以及"冻结期间不能依赖用户态后端"的边界划清楚，剩下的都是常规配置。

---

## 附录 A：为什么不再需要 initrd 增量包

deepin 版要手工拼一个 cpio 增量包，是因为 initramfs-tools 的 hook 机制不便于在目标系统外重建 initrd，而且分发时不想让使用者回虚拟机跑 `update-initramfs`。代价是一堆容易踩的坑：目录条目必须打进 cpio（否则 `kernel/drivers/vdpa/` 下的模块会被内核静默丢弃）、13 个 `modules.*` 索引必须原样带上、LZ4 legacy 压缩与 4 字节零头、包与内核版本强绑定。

dracut 版不需要这些：

- `instmods` 直接按 `modules.dep` 解析依赖并生成索引，目录结构由 dracut 自己建立；
- `inst_multiple` 自动复制 ELF 的动态库依赖；
- `dracut -f` 在 Fedora 里是常规操作，`add_dracutmodules` 让每次内核升级都自动带上模块；
- 生成的 `/boot/initramfs-<kver>.img` 本身就是一份完整 initramfs，GRUB 只写一个 `initrd`，没有拼接、没有版本绑定的分发包。

代价是**必须先在 Fedora 系统里跑一次 `install.sh`**（第 4 节）。这也符合 Fedora 的常规工作流：内核与 initramfs 本来就是成对的。

> 不要下载 deepin 仓库 Release 里的 `initrd.img-6.18.56-amd64-desktop-rolling-delta`：那是 deepin 内核 6.18.56 的增量包，与 Fedora 内核的模块完全不匹配。

## 附录 B：排错

启动时按 `rd.break=cmdline`（查规则有没有生成）或 `rd.break=initqueue`（查设备）进 emergency shell，也可看 `rd.debug` 日志（`/run/initramfs/rdsosreport/`）。常见检查：

```bash
cat /proc/cmdline                      # 确认 rd.vduse.enable=1 / host / img / root=
ls -l /dev/vduse/control /dev/vduse/vduse-disk0
vdpa dev show
lsblk -f                               # /dev/vda 及其分区是否出现；加密时看 crypto_LUKS
ls -l /dev/disk/by-uuid/               # LUKS 容器 / 解密后 btrfs 的链接各在哪
cat /etc/udev/rules.d/90-vduse-qcow2.rules   # 有没有 TAG+=systemd 与 SYSTEMD_WANTS
cat /run/vduse/enabled                 # 有内容说明 cmdline hook 注册过
systemctl status vduse-qcow2.service   # unit 是 active / failed / not found？
journalctl -u vduse-qcow2.service      # unit 的 stdout/stderr（ExecStart 全过程）
udevadm info --query=property --name=<承载分区> | grep -E 'ID_FS_UUID|SYSTEMD_WANTS|TAGS'
ls -l /var/lib/dracut/hooks/initqueue/finished/50-vduse-finished.sh
cat /run/vduse/started                 # 标记存在说明 ExecStart 执行完了
cat /etc/crypttab                      # 加密时必须有；没有就回第 4 节用 --crypttab 重建
cat /etc/udev/rules.d/70-luks.rules    # 看有没有 systemctl start 的 RUN 规则
systemctl list-units 'dev-disk-by*' --all | grep <LUKS UUID>   # .device unit 状态
systemctl status systemd-cryptsetup@*.service   # 加密时解密服务有没有起来
lsinitrd /boot/initramfs-$(uname -r).img | grep -E 'vduse|vdpa|qemu-storage'
lsinitrd /boot/initramfs-$(uname -r).img | grep -E 'systemd-cryptsetup|parse-crypt|crypttab'   # 加密时必须有 generator
```

| 现象 | 排查方向 |
| --- | --- |
| 后端完全没启动、`/dev/vda` 不出现 | 先看 `systemctl status vduse-qcow2.service` 与 `journalctl -u vduse-qcow2.service`；再确认 `rd.vduse.enable=1` 与 `rd.vduse.host=`、`/etc/udev/rules.d/90-vduse-qcow2.rules`、`/run/vduse/enabled`；用 `udevadm info --query=property --name=<承载分区>` 核对 `ID_FS_UUID` 与 `SYSTEMD_WANTS`，`/usr/libexec/vduse-qcow2-start` 是否可执行 |
| `Unit vduse-qcow2.service not found` / `failed` | 前者是 unit 没装进 initramfs（`lsinitrd \| grep vduse-qcow2.service`）；后者看 `journalctl -u`，修好后 `systemctl start vduse-qcow2.service` 手工重试，或再触发一次 `udevadm trigger --action=change --subsystem-match=block` |
| `/dev/vduse/control` 不存在 | 内核没启用 `CONFIG_VDUSE`；`modinfo vduse`；initramfs 里 `vduse.ko` 是否被打进（注意 `hostonly=''`） |
| `vdpa dev add` 失败 | `vdpa.ko` / `virtio_vdpa.ko` 缺失或依赖没解析；`dmesg | grep -i vdpa` |
| 进系统后 QSD 立刻被杀 | unit 少了 `RemainAfterExit=yes` / `KillMode=process`，ExecStart 退出后 cgroup 被清理；`systemctl show -p KillMode -p RemainAfterExit vduse-qcow2.service` |
| initqueue 超时、"does not exist" | `root=` 填错（加密时最容易把 LUKS 容器 UUID 当成 root=）；或 `90-vduse-qcow2.rules` 没匹配、unit 没成功、finished gate 未放行；或 udev 没建好 by-uuid 链接，见下方「加密时卡在 initqueue」 |
| 加密时不弹密码、`90-crypt.sh` 一直不过 | 先看是不是 `rd.debug` 刷屏把密码提示盖住了；再确认 initramfs 里有 `/etc/crypttab`（Live 环境生成时最容易漏）、容器 by-uuid 链接已建好。见下方「加密时卡在 initqueue」 |
| `Unit systemd-cryptsetup@…service could not be found`、`cryptsetup.target` inactive | Live 环境生成时 `70crypt` / `71systemd-cryptsetup` 被 hostonly 跳过，缺 generator 与 unit 模板；`lsinitrd \| grep systemd-cryptsetup` 可确认。重建时加 `--add "crypt systemd-cryptsetup"`（`install.sh --crypttab` 已自动加），见 5.1 节 |
| `sysroot.mount` 挂不上 | `rootfstype` / `rootflags` 不对，回 `/boot/loader/entries/*.conf` 抄 `options`；btrfs 别漏 `subvol=root` |
| 进系统后后端进程消失 | `exec -a @qemu-storage-daemon` 被改掉了；`ps -ef | grep qemu-storage` 确认 `@` 前缀 |
| 关机后 qcow2 损坏 | 确认 `dracut-shutdown.service` 已启用、`pre-shutdown` hook 在 initramfs 里；看关机控制台的 `[vduse]` 日志 |

### 加密时卡在 initqueue（`90-crypt.sh` 一直不过）

先分清等的是哪个链接：`rd.luks.uuid` 对应 **LUKS 容器**（`/dev/vda3`），`root=` 对应**解密后**的 btrfs。容器链接没建好，udev 就不会触发解密，root 链接自然永远不出现。

**最常见的假死**：启动参数里开着 `rd.debug loglevel=7`，控制台不停刷警告，密码提示被刷出屏幕，看起来像一直卡在 `90-crypt.sh`。直接输入密码即可正常解锁；想看到提示就去掉 `rd.debug`（或降低 `loglevel`）再启动。

按顺序判断：

```bash
cat /etc/crypttab                          # 关键：不存在就回到第 4 节用 --crypttab 重建
ls -l /usr/lib/systemd/system-generators/systemd-cryptsetup-generator \
      /usr/lib/systemd/systemd-cryptsetup  # 缺任一项就是 5.1「Live 环境缺解密组件」
cat /etc/udev/rules.d/70-luks.rules        # 看有没有 systemctl start 的 RUN 规则
systemctl list-units 'dev-disk-by*' --all | grep <LUKS UUID>
systemctl status systemd-cryptsetup@*.service
ls -l /dev/disk/by-uuid/                  # 有没有 <LUKS UUID> 那一条
```

若 `/etc/crypttab`、`systemd-cryptsetup-generator` 或 `systemd-cryptsetup`
不存在，emergency shell 里救不回来，只能重建 initramfs（在 Live 环境里用
`install.sh --crypttab …`，脚本会自动加 `--add "crypt systemd-cryptsetup"`，
见第 4 节与 5.1 节）。若容器 by-uuid 链接还没建，重跑 blkid 即可
（分区没扫出来先重扫）：

```bash
blockdev --rereadpt /dev/vda
udevadm trigger --action=change --subsystem-match=block
udevadm settle
ls -l /dev/disk/by-uuid/
```

`change` 只重建符号链接；链接建好后 udev 会自行命中解密规则并弹出密码提示，
**不需要** `--action=add` 重放、`systemctl daemon-reload` 或手动
`systemctl start`。若 `systemd-cryptsetup@*.service` 是 `inactive` 且在等
device unit，先确认链接存在、`dev-disk-by*` unit 状态，再查 udev 规则
（`70-luks.rules` / `crypttab_contains()` 是否跳过 RUN 规则）有没有命中。

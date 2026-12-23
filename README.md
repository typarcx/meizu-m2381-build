# Meizu 20 (m2381) Flash Package Build

从主线 Linux 内核源码与 Arch Linux ARM64 rootfs 生成 Meizu 20 (`m2381`, SM8550 / kalama)
可刷入的完整分区镜像包。项目拆成两个完全独立的仓库：

| 仓库 | 内容 |
|---|---|
| [`typarcx/m2381-linux`](https://github.com/typarcx/m2381-linux) | 内核源码树（约 96,128 个文件） |
| 本仓库 `typarcx/meizu-m2381-build` | `build.sh` 与可版本化的配置素材（约 45 KB） |

两个仓库之间不用 git submodule，而是由 `kernel.lock` 记录内核仓库地址与精确
commit；`build.sh` 启动时校验本地源码树的 HEAD，`setup.sh` 负责检出。
`KERNEL_SRC` 可指向任意本地路径，默认仓库同级的 `m2381-linux/`。

| 项 | 值 |
|---|---|
| 设备 | Meizu 20 / `m2381` |
| SoC | Qualcomm SM8550 (kalama) |
| 内核 | Linux 7.3 主线，`ARCH=arm64 LLVM=1` |
| 用户空间 | Arch Linux ARM64 rootfs |
| 主入口 | `build.sh` |
| 当前 `kernel.lock` | `2e763fc465e7204b91e775879b1e043eef43fde7`（内核 `2e763fc46`：defconfig 启用 `CONFIG_SOFT_WATCHDOG=y`） |
| 当前 `dist/` 镜像版本 | `7.3.0-g2e763fc465e7`（s2idle 短睡+长睡唤醒 + 电源键策略 + Goodix 灭屏手势 + 软件看门狗；已刷入真机验证） |
| 蓝牙固件 | wcn7850 `qca/hmtbtfw20.tlv` + `hmtnv20.bin` 由 rootfs 的 `linux-firmware-atheros` 包提供（不在 `source/` 专有固件内）；2026-12-22 真机配对/连接/profile 协商验证通过 |
| 传感器栈 | 传感器组经高通 SSC 从 DSP 侧读取，依赖 rootfs 的 `libssc`（0.4.4，`/usr/local/lib`）+ `hexagonrpcd.service`（sensors PD FastRPC 隧道），不由内核 IIO 暴露；2026-12-22 六类传感器真机验证全部通过 |
| 整机硬件状态 | 2026-12-22 真机逐项实检 37 项：已验证 29、就绪 3、受限 5（受限均为外部条件/厂商 HAL/用户态组件，非内核缺陷）；完整逐项矩阵见内核仓库 `m2381-linux/README.md` 的「整机硬件状态矩阵」 |

> **状态说明**：`kernel.lock` 指向 `2e763fc465e7204b91e775879b1e043eef43fde7`（内核提交
> `2e763fc46`：defconfig 启用 `CONFIG_SOFT_WATCHDOG=y`；此前 `492a246e9` 移除
> `PM_DEBUG` / `PM_TEST_SUSPEND` / `DPM_WATCHDOG`，`165ac2f68` 引入 `s2idle` + 电源键策略均保留）；
> `dist/` 镜像已按该提交重建并通过 `verify.sh`，已刷入设备 slot a 的
> `boot/init_boot/vendor_boot/dtbo/vbmeta`（b 槽未动），模块包
> `linux-m2381-7.3.0.g2e763fc465e7-1-aarch64` 已 `pacman -U` 同步。设备当前运行
> `7.3.0-g2e763fc465e7`：`/dev/watchdog0` 由 systemd 以 30 s 超时周期喂狗；`/sys/power/pm_test`、`pm_debug_messages` 节点已消失，`CONFIG_PM_DEBUG is not set`；
> 短时（6–7 s）s2idle 唤醒与普通重启正常。**长睡/RTC 闹钟复位已修复**（设备侧，无内核改动）：
> 根因是 s2idle 下 `cpuidle/state1`（PSCI power-collapse）丢弃 SPMI/PMIC 唤醒路由；
> `m2381-powerkey-policy` 进入 s2idle 前临时禁用全部 CPU `cpuidle/state1+`、resume 后恢复，
> 真机 RTC 闹钟 50 s / 92 s 均正常 `PM: suspend exit`、`suspend_stats success=2 fail=0`、无复位。
> A/B 槽已由 `qbootctl` + `slot-mark.service`（开机 `qbootctl -m a`）标记成功，不再因
> 反复复位重试耗尽落入 fastboot（`fastboot-reason:avb`）。这些改进在设备运行环境生效，
> 现已版本化在本仓 `source/userdata/`（含 `m2381-powerkey-policy.c` 源码，属用户态程序，不归内核仓），
> 但 `build.sh` 目前不自动装入 `userdata.img`，刷机后需按 `source/userdata/USERSPACE.md` 部署。
> 设备侧自定义 systemd 单元已统一为去前缀的标准命名
> （`audiod` / `cpufreq-governor` / `modem-bringup` / `modem-data` / `gnss` / `hexagonrpcd` /
> `inputd` / `powerkey-policy` / `slot-mark`），drop-in 统一为 `NN-*.conf`。设备侧后续整合：
> `audio-setup.service` 并入 `audiod.service` 的 `ExecStartPre`，`volkeyd.service` 删除（由 `inputd` +
> `audiod` 覆盖），`en.network`+`eth.network` 合并为 `wired.network`；`cpufreq-governor.service`
> 经实测保留（内核默认 governor 为 `performance`）；modem 侧改名
> `modem-online.service` → `modem-bringup.service`，脚本去 `m2381-` 前缀，并新增
> `modem.target`（4 个单元带 `PartOf=modem.target`）作一键重跑入口。本仓库 `build.sh` 仍只安装镜像自包含的
> `audio-setup.service`（镜像内无 `m2381-audiod`，作为无 audiod 时的混音器默认值兜底），当前
> `dist/userdata.img` 仍安装旧名 `m2381-audio-setup.service`，下次重建生效。旧镜像
> （`45b509e5b`、`12bae2bfd`、`165ac2f68` 等）仅保留作回滚参考。

## 目录结构

```
build.sh                          # 唯一构建入口
setup.sh                          # 按 kernel.lock 检出内核源码
verify.sh                         # 构建结束前自动执行的产物校验
kernel.lock                       # 内核仓库地址 + 锁定 commit
source/
  dtbo/dtbo.dts                   # 自造 DTBO 模板
  init_boot/init.c                # init_boot 的 init 程序
  vbmeta/vbmeta.info              # vbmeta 描述符元数据
  vendor_boot/{cmdline,bootconfig}
  userdata/                       # 整套 Linux rootfs 的构建素材
    root/.ssh/authorized_keys     # 将安装到 rootfs 内 /root/.ssh/ 的 SSH 公钥
    audio/ rmtfs/ qbt/            # build.sh 自动装入 userdata.img 的既有素材
    camera/ modem/ powerkey/ systemd/   # 设备侧服务/脚本/用户态程序源码的版本化副本
    USERSPACE.md                  # 上述组件的部署映射与编译/安装说明
```

构建/校验脚本（`build.sh` / `setup.sh` / `verify.sh`）放在仓库根目录；`source/` 下
按 `boot/`、`init_boot/`、`vendor_boot/`、`dtbo/`、`vbmeta/`、`userdata/` 分区分类
（OEM `super` 分区不再使用），只放属于对应分区的文件。`source/userdata/` 存放
整套 Linux rootfs 的构建素材（根文件系统归档、内核模块包、固件、getty/网络配置、
将安装到 `/root/.ssh/authorized_keys` 的 root 公钥）；其中 `audio/`、`rmtfs/`、`qbt/`
由 `build.sh` 自动装入镜像，新增的 `camera/`、`modem/`、`powerkey/`、`systemd/`
为设备侧服务/脚本与用户态程序源码的版本化权威副本，按 `USERSPACE.md` 部署，
`build.sh` 暂不自动装入。USB gadget 由 `init_boot` 的
`init.c` 在启动早期通过 configfs 创建，rootfs 内不再安装任何自定义 `.sh` 运行时脚本，
sshd 与 systemd-networkd 使用 Arch rootfs 自带的启用项。最终生成的镜像与内核模块包统一放入 `dist/`
（调试变体为 `dist-debug/`），体积较大，按 `.gitignore` 仅保留在本地，不进版本控制。

以下为**本地输入/产物，不纳入本仓库版本控制**（见 `.gitignore`）：

| 路径 | 用途 |
|---|---|
| `source/userdata/arch-rootfs.tar.gz` (+ `.sig`) | Arch Linux ARM64 根文件系统归档 |
| `source/userdata/kernel-modules.tar.gz` | 内核模块归档，由脚本重建后打包成 pacman 本地包 |
| `source/userdata/firmware/qcom/sm8550/meizu/*.mbn` | 设备专有固件 |
| `source/vendor_boot/dtb` | 内核编译产物，由脚本写入 |
| `dist/*.img` | 最终 6 个刷机镜像 |
| `dist/*.pkg.tar.zst` | 内核模块 pacman 本地包（镜像内已预装同版本） |
| `SHA256SUMS.txt` / `SHA256SUMS-debug.txt` | 最近一次构建产物的校验清单，由 `build.sh` 生成、`verify.sh` 回读，随镜像只留本地 |

## 获取代码

```bash
git clone https://github.com/typarcx/meizu-m2381-build.git
cd meizu-m2381-build
./setup.sh                        # 检出 kernel.lock 锁定的内核源码到仓库同级目录
```

`setup.sh` 默认检出到仓库同级的 `m2381-linux/`，可用 `./setup.sh /path/to/kernel`
或 `KERNEL_SRC` 环境变量指定其他位置；已有检出时只校验 HEAD，不会覆盖本地编译产物。

采用新内核版本时，只需改 `kernel.lock` 的 `KERNEL_COMMIT` 一行，并让本地源码树
前进到该 commit；仓库改名同理，只改 `KERNEL_REPO` 一行。无需同步 gitlink 或
`.gitmodules`，本地目录名也不受仓库名约束。

## 前置条件

内核源码由 `setup.sh` 按 `kernel.lock` 检出（或自带任意本地检出树）。其余依赖：

工具：`clang`、`ld.lld`、`llvm-ar`、`llvm-nm`、`llvm-objcopy`、`llvm-objdump`、
`llvm-readelf`、`llvm-strip`（内核按 `ARCH=arm64 LLVM=1` 构建），以及 `avbtool`、
`mkbootimg`、`unpack_bootimg`、`dtc`、`img2simg`、`mke2fs`、`e2fsck`、`fakeroot`、
`bsdtar`、`cpio`、`zstd`、`aarch64-linux-gnu-gcc`（仅编译 init_boot 的 `/init`）、
`python3`、`make`、`git` 等（`build.sh` 启动时逐个校验）。

外部凭据：`~/.local/share/meizu-m2381-avb/boot-arch-key.pem`（自签 AVB 密钥）。

内核配置：`.config` 不由用户自备——`build.sh` 每次构建都先从内核仓库入库的
`arch/arm64/configs/m2381_defconfig` 重新生成它（`.config` 被内核树 `.gitignore`
忽略），再叠加 `CONFIG_BOOT_CONFIG`、USB gadget、四路相机等必需选项并 `olddefconfig`
校验，因此换机器 clone 后即可构建。要求 `CONFIG_BLK_DEV_INITRD`、`CONFIG_RD_XZ`、
`CONFIG_RD_ZSTD`、`CONFIG_DEVTMPFS`、`CONFIG_SCSI_UFSHCD`、`CONFIG_SCSI_UFS_QCOM`、
`CONFIG_EXT4_FS`、`CONFIG_EFI_PARTITION` 内建，`CONFIG_CMDLINE` 为空且
`CONFIG_CMDLINE_FORCE` 关闭。

## 用法

```bash
./build.sh                               # 标准构建
./build.sh --usb-serial-debug            # 启用 USB 串口控制台，输出 SHA256SUMS-debug.txt
KERNEL_SRC=/path/to/kernel ./build.sh    # 使用其他内核源码树
```

脚本启动即比对内核源码 HEAD 与 `kernel.lock`，随后每阶段校验输入、DTB bootargs、
bootconfig、DTBO 板型匹配与 AVB 链，任一不符即中止。

构建结束前**自动运行 `verify.sh`**，无需手动执行：回读 `SHA256SUMS.txt`、
逐字节比对 `boot.img` 与 `vendor_boot.img` 中的内核与主线 dtb、重编译比对
`init_boot` 的 `/init`、复核 DTBO 按 phandle 定位与 10/10 空 overlay、模块 pacman
包的元数据与内容（`/usr/lib/modules/<release>`，不含 `build`/`source` 链接）与 AVB
全链；任一不符即构建失败。也可用 `./verify.sh` 单独复核当前 `dist/`。

## 输出

`dist/` 下 6 个镜像（整套同时刷入同名分区）+ 1 个 pacman 本地包：

`boot.img`、`init_boot.img`、`vendor_boot.img`、`dtbo.img`、`vbmeta.img`、`userdata.img`，
以及 `linux-m2381-<版本>-1-aarch64.pkg.tar.zst`（内核模块包，已预装在
`userdata.img` 这个 rootfs 内，同时留在镜像的 `/var/cache/pacman/pkg/`）。
其中 `userdata.img` 是 225 GiB 分区的整套 Linux rootfs（含 `/home`、`/var`、`/root`
及 root 的 SSH 公钥）；OEM `super` 分区不再使用。

`vbmeta.img` 含 `dtbo` hash 描述符，不可与旧版 `dtbo.img` 混用。
刷机前用 `sha256sum -c SHA256SUMS.txt` 核对。

## 关键实现

- **内核版本锁定**：`kernel.lock` 用纯数据声明内核仓库与 commit，`build.sh`
  校验 HEAD；保留可复现性，同时去掉 submodule 的路径约束、改名同步与两步提交。
  内核固定以 `ARCH=arm64 LLVM=1`（clang + ld.lld）构建。
- **init_boot ramdisk**：仅含静态 `/init`（由 `init.c` 编译）的 newc cpio，用
  zstd（magic `28b52ffd`）压缩，由内核解压（`CONFIG_RD_ZSTD=y`），仍放在
  `init_boot.img`（与原厂 Android 13 GKI 布局一致：`boot.img` 仅内核、ramdisk 0 B）。
  原厂 `init_boot` 的 16 项 Android first-stage ramdisk（2,035,129 B LZ4，含 Android
  `init`、`snapuserd`、`build.prop` 等）已归档到 `archive/oem-init-boot-ramdisk/`。
- **不再携带 vendor ramdisk**：OEM 的 `vendor_ramdisk00`（解压后 349 项：Android
  `first_stage_ramdisk/fstab.qcom`、6 个模块元数据、339 个 vermagic 为
  `5.15.119-…` 的原厂 Android 模块）只服务于原厂 5.15 内核的 Android first-stage
  init，对主线内核既不能加载也无人读取，还会在 initramfs 里白占约 33 MiB 内存。
  因此 `build.sh` 不再传 `--vendor_ramdisk_fragment`，`vendor_boot.img` 只保留
  dtb、cmdline 与 bootconfig（vendor ramdisk 大小与 table 均为 0）。
- **模块打成 pacman 本地包**：内核模块不再手工塞进 `/usr/lib/modules`，而是构建成
  本地 pacman 包 `linux-m2381-<版本>-1-aarch64`（`.PKGINFO` + `.MTREE`，内容为
  `/usr/lib/modules/<kernelrelease>`，并剔除指回内核源码树的 `build`/`source`
  软链）。生成 `userdata.img` 时在镜像内用 `pacman -U` 安装，并先用
  `pacman -Rdd linux-aarch64` 移除原厂内核包、清空残留模块目录，因此镜像的
  pacman 数据库自洽（`pacman -Q linux-m2381`、`pacman -Qo` 均可查），模块属于
  包管理而非裸文件。换内核时：在设备上直接
  `pacman -U /var/cache/pacman/pkg/linux-m2381-<新版本>-1-aarch64.pkg.tar.zst`
  （包里自带该文件，包也在 `dist/` 中）即可更新 userdata 上的 rootfs，无需刷机；
  若从构建产物重刷，则需同时重刷 `boot` 与 `userdata`（rootfs 在 userdata 分区）。
  包内的 `depmod` 结果在构建时已生成，pacman 事务用 `--noscriptlet` 并临时移开
  alpm hook 目录（它们都是 aarch64 程序，在构建机上无法执行）。
- **模块自动重建与 rootfs 缓存**：每次运行以当前 `kernelrelease`、用
  `ARCH=arm64 LLVM=1`（clang/ld.lld）重编译内核与 `modules`，以确定性 tar 参数重建
  `kernel-modules.tar.gz`，旧版本模块不残留，再据此生成 pacman 包（`builddate`
  固定为内核 commit 时间，保证同输入同字节）。内核源码树必须干净（改动先提交，
  `kernel.lock` 指向该 commit），因此 `kernelrelease` 始终是 `7.3.0-g<commit>`，
  不会出现 `-dirty` 后缀；`build.sh`/`verify.sh` 都会拒绝脏树和 `-dirty` 版本。
  rootfs 的 ext4 UUID 仍由输入指纹派生（SHA-256 覆盖 arch-rootfs、模块包、
  `source/userdata/` 下的固件与配置及 rootfs 配方版本，再映射为 UUID），仅作为
  镜像标识与缓存键：任一输入变化即重建 `userdata.img`，未变化时复用已有镜像。
- **主线 DTB 零 OEM 符号 + 自造 DTBO 运行时注入**：内核以 `ARCH=arm64 LLVM=1`
  （clang + ld.lld）构建、以 `DTC_FLAGS=-@` 编译 DTB，`/__symbols__` 由全部主线标签生成；板级 DTS 已删除 `arch_timer` 等
  所有 OEM 符号标签。根文件系统定位与 rootfs 内容解耦：内核 DTS 的
  `/chosen/bootargs` 与 `source/vendor_boot/{cmdline,bootconfig}` 只写占位符
  `root=PARTUUID=@ROOT_PARTUUID@`，`build.sh` 在构建时替换为 userdata 分区的固定
  GPT PARTUUID（`2ecf7789-537d-16df-f8f0-dbba2d080798`）。这样 rootfs/模块/固件
  更新不会改变引导镜像；ext4 UUID 只作标识，不再出现在 `root=` 中。
  `build.sh` 解包 DTB 后从 `/__symbols__` 删除 `spmi_bus`、`arch_timer` 两行
  （`spmi_bus` 标签定义在 `sm8550.dtsi`，无法从板级源码移除，只能事后清理导出
  项；二者都不再由 DTBO 引用），最终 622 项自然符号；同时给 `/__symbols__`
  节点注入一个空闲 `phandle`（当前最大 +1），供 DTBO 定位。
  板级 DTS 根节点写入 `meizu,board-id = <1 15>;`（实测匹配 EFI 身份变量），
  仅保留外设真正需要的 pinctrl sleep / USB3 PHY port-select 属性。自造 DTBO
  保留 10 条 OEM board-id 卡片，两个 fragment 的 `target` 都写基础 DTB 中
  的字面 phandle（ABL 不支持 `target-path`）：`fragment@0` 指向
  `/soc@0/spmi@c400000`（空 overlay），占位 fixup 改用主线天然存在的
  `&tlmm`；`fragment@1` 指向 `/__symbols__`，overlay 写入
  `arch_timer = "/timer"`，ABL 合并 DTBO 后原厂 Gunyah RM 即可查到该符号。
  t15 运行时注入方案已离线 `fdtoverlay` 验证，并于 2026-12-20 真机实测 PASS
  （11 s 到登录）；回退版为 t13（DTS 保留 `arch_timer` 标签，623 符号，
  2026-12-19 实测 10.4 s 到登录）。
- **归档复用**：`archive/` 保存 279 项原符号表清单、190 个 OEM overlay 符号、
  被移除的 DTS 节点快照、62 项保留清单、272 个主线 binding 格式的 TLMM 引脚状态
  模板（`tlmm-states-templates.dtsi` / `.md`），以及已从启动镜像移除的两份 OEM
  ramdisk 原件与清单：`archive/oem-vendor-ramdisk/`（`vendor_ramdisk00`，349 项，
  含 339 个 OEM 5.15 模块、`fstab.qcom` 与模块元数据）和
  `archive/oem-init-boot-ramdisk/`（原厂 `init_boot` generic ramdisk，16 项，含
  Android first-stage `init`、`snapuserd`、`build.prop`），将来启用新总线/外设或
  需要恢复时可直接取用。
- **分区布局与按需最小刷写（解耦后）**：OEM `userdata`（sda22，225 GiB）格式化为
  ext4 根文件系统（`userdata.img`，整套 Linux 用户空间，`/home`、`/var`、`/root`
  都是其中普通目录）；OEM `super`（sda17，8 GiB）不再使用（不生成 `super.img`，
  启动也不挂载）。
  首次/整套刷入用 `flash.ps1 -Dir <镜像目录> -Parts all`（6 个镜像）；之后：
  - rootfs/模块/固件/配置变化：只刷 `userdata`（`-Parts userdata`，写入 userdata
    分区；因为 `/home`、`/root` 也在 rootfs 内，会覆盖 userdata 上现有数据，刷前需
    备份），或设备上 `pacman -U` 新模块包；
  - 内核 Image 变化：只刷 `boot`（`-Parts boot`），boot 是 AVB chain 分区，
    公钥不变时无需重刷 vbmeta；
  - DTB/cmdline 变化：刷 `vendor,vbmeta`；改 `init.c`：刷 `init,vbmeta`；
    改 DTBO：刷 `dtbo,vbmeta`。
  若设备未烧录自签 AVB 公钥，首次需把 `vbmeta.img` 换成空 vbmeta。
- **启动链**：保留 ABL，内核 DTB / vendor_boot 的 `root=PARTUUID=<userdata 分区 GUID>`
  由 init_boot 的 `/init` 解析（`init.c` 也支持 `UUID=`），挂载 userdata 上的整套
  rootfs；`/root` 是 rootfs 内的普通目录；`init.c` 启动时修复 rootfs 的 ext4 journal
  extent 校验和；不改 GPT。
- **内核升级**：构建前提交内核改动并更新 `kernel.lock`（保证无 `-dirty`），
  重跑 `build.sh` 生成整套产物后刷 `boot` + 在设备上 `pacman -U` 新模块包即可；
  仅 DTS/DTB 变化时才需追加 `vendor_boot/vbmeta`（及依赖新符号的 `dtbo`）。
  注意 `dist/` 与 `SHA256SUMS.txt` 必须来自同一次构建：只更新 `kernel.lock`
  而不重建产物会留下"锁文件新、镜像旧"的不一致状态（见文首状态说明）。
- **蜂窝数据（运行环境，非本仓库产物）**：真机端到端拨号依赖设备上的
  ModemManager（qcom-soc 插件 + SIM identifier reprobe 补丁）、
  `/usr/local/bin/modem-bringup`、`/usr/local/bin/modem-data` 与
  `modem-bringup.service` / `modem-data.service` 自动连接；内核侧只需 `45b509e5b`
  起的 IPA IMEM 映射修复。无 SIM 容错与热插卡自愈由设备侧 `sim-watch.service`
  （ModemManager D-Bus 事件驱动）和 `sim-recover.timer`（60 s 兜底，不唤醒 suspend）
  完成，细节见 `m2381-linux/README.md`。这些用户态组件现已版本化在本仓
  `source/userdata/{camera,modem,powerkey,systemd}/`，刷机后按 `source/userdata/USERSPACE.md`
  部署确认（内核/驱动源码归 `m2381-linux`，服务/脚本归本仓）。
  2026-12-23 三项原红色边界已闭环：① 看门狗——APSS 硬件看门狗未由 bootloader/DT 暴露，
  `2e763fc46` 启用 `CONFIG_SOFT_WATCHDOG=y` + 设备 `RuntimeWatchdogSec=30s`，`/dev/watchdog0`
  实测被 PID1 周期喂狗、RTC 20 s 挂起不误复位；② GNSS——高通 GNSS 位于 modem 侧经 QMI LOC over QRTR
  提供（无需 `/dev/gnss*`），`gnss.service` 实测 `standalone`、追踪 21–55 颗星、真实定位
  `22.8516/114.1615`；③ 相机完整成像链——设备侧 `/usr/local/bin/m2381-cam` 用 `media-ctl` 自动发现
  `s5kgn5sp -> csiphy -> csid -> vfe -> videoN`，采 4080×3060 `pGAA` 10-bit Bayer 后以纯开源
  numpy/PIL 软件 ISP（去马赛克+AWB+gamma）产出真实 JPEG，无厂商 HAL。
  2026-12-23 0.2 s 高精度计时实测：双卡物理插卡→拨号联网 ~45.9 s（QMI 检出 SIM 后 +25.93 s），
  其中 ~20 s 为 modem/固件侧 SIM 检测延迟、1.58 s 为 D-Bus 主路径触发、15.5 s bring-up、8.8 s 拨号；
  `ping 223.5.5.5` 0% 丢包验证 IP 层，`generate_204` HTTP 204 验证 DNS+TCP+HTTP 全链无劫持。
  冷启动无卡约 8–10 s 跳过且 `--failed` 0，不拖慢启动；`sim-recover.timer` 评估后维持
  60 s / `AccuracySec=10s` / `WakeSystem=false`（82 次兜底触发中全部真实恢复均由 D-Bus 完成，
  缩到 10 s 对典型场景零收益且徒增清醒时轮询开销），详见内核仓 README。
- **AVB**：`boot` 链分区 + `vbmeta` 聚合其余描述符，
  末尾 `avbtool verify_image --follow_chain_partitions` 全链验证。

## 许可与免责

构建脚本与配置素材按各文件 SPDX 标头使用；内核源码遵循 GPL-2.0。
专有固件不随本仓库分发，请自行从设备提取。
刷机会清除数据并可能使设备无法启动，操作前请自行备份并确认分区布局相符。

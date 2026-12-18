# Meizu 20 (m2381) Flash Package Build

从主线 Linux 内核源码与 Arch Linux ARM64 rootfs 生成 Meizu 20 (`m2381`, SM8550 / kalama)
可刷入的完整分区镜像包。项目拆成两个独立仓库：

| 仓库 | 内容 |
|---|---|
| [`typarcx/linux-meizu-m2381`](https://github.com/typarcx/linux-meizu-m2381) | 内核源码树（约 96,128 个文件） |
| 本仓库 `typarcx/meizu-m2381-build` | `build.sh` 与可版本化的配置素材（约 45 KB） |

内核仓库以 **git submodule** 挂到本仓库的 `linux/` 路径，由 gitlink 锁定精确
commit，因此 `build.sh` 的 `KERNEL_SRC="$WORKSPACE/linux"` 无需任何改动。

| 项 | 值 |
|---|---|
| 设备 | Meizu 20 / `m2381` |
| SoC | Qualcomm SM8550 (kalama) |
| 内核 | Linux 7.3 主线，`ARCH=arm64 LLVM=1` |
| 用户空间 | Arch Linux ARM64 rootfs |
| 主入口 | `build.sh` |

## 目录结构

```
build.sh                          # 唯一构建入口
.gitmodules                       # 内核源码 submodule 声明
linux/                            # submodule 检出的内核源码树
source/
  dtbo/dtbo.dts                   # 自造 DTBO 模板
  init_boot/init.c                # init_boot 的 init 程序
  vbmeta/vbmeta.info              # vbmeta 描述符元数据
  vendor_boot/{cmdline,bootconfig}
  userdata/getty.conf             # 串口 getty 配置
SHA256SUMS.txt                    # 最近一次产物的校验清单
```

以下为**本地输入/产物，不纳入本仓库版本控制**（见 `.gitignore`）：

| 路径 | 用途 |
|---|---|
| `原厂/` | 原厂分区镜像、`rawprogram0.xml`、`gpt_main0.bin` |
| `source/userdata/arch-rootfs.tar.gz` (+ `.sig`) | Arch Linux ARM64 根文件系统归档 |
| `source/userdata/kernel-modules.tar.gz` | 内核模块包，由脚本自动重建覆盖 |
| `source/userdata/firmware/qcom/sm8550/meizu/*.mbn` | 设备专有固件 |
| `source/vendor_boot/dtb` | 内核编译产物，由脚本写入 |
| `spoof/*.img` | 最终 6 个刷机镜像 |

## 获取代码

```bash
git clone --recurse-submodules https://github.com/typarcx/meizu-m2381-build.git
cd meizu-m2381-build
```

若已 clone 过但没带 submodule：`git submodule update --init`。
`.gitmodules` 使用 HTTPS 地址以便公开克隆；本地如需推送内核提交，
可把 `linux/` 内的 origin 改为 SSH，并按需 `git submodule update --remote`
前进到内核仓库新提交后由本仓库提交新的 gitlink。

## 前置条件

内核源码由上述 submodule 提供，无需另外放置。其余依赖：

工具：`avbtool`、`mkbootimg`、`unpack_bootimg`、`dtc`、`img2simg`、`mke2fs`、
`e2fsck`、`fakeroot`、`bsdtar`、`cpio`、`zstd`、`aarch64-linux-gnu-gcc`、
`python3`、`make` 等（`build.sh` 启动时逐个校验）。

外部凭据：`~/.local/share/meizu-m2381-avb/boot-arch-key.pem`（自签 AVB 密钥）。

内核配置要求：`CONFIG_BLK_DEV_INITRD`、`CONFIG_RD_XZ`、`CONFIG_DEVTMPFS`、
`CONFIG_SCSI_UFSHCD`、`CONFIG_SCSI_UFS_QCOM`、`CONFIG_EXT4_FS`、
`CONFIG_EFI_PARTITION` 内建，`CONFIG_CMDLINE` 为空且 `CONFIG_CMDLINE_FORCE` 关闭。

## 用法

```bash
./build.sh                    # 标准构建
./build.sh --usb-serial-debug # 启用 USB 串口控制台，输出 SHA256SUMS-debug.txt
```

脚本每阶段会校验输入、DTB bootargs、bootconfig、DTBO 板型匹配与 AVB 链，
任一不符即中止。

## 输出

`spoof/` 下 6 个镜像，需整套同时刷入：

`boot.img`、`init_boot.img`、`vendor_boot.img`、`dtbo.img`、`vbmeta.img`、`userdata.img`。

`vbmeta.img` 含 `dtbo` hash 描述符，不可与旧版 `dtbo.img` 混用。
刷机前用 `sha256sum -c SHA256SUMS.txt` 核对。

## 关键实现

- **模块自动同步**：每次运行以当前 `kernelrelease` 重编译 `modules`，用
  `--strip-debug` 与确定性 tar 参数重建 `kernel-modules.tar.gz`，旧版本模块不残留；
  rootfs UUID 不变时复用已有 `userdata.img`，避免重复生成 1.9 GiB 镜像。
- **主线 DTB 直通**：内核以 `DTC_FLAGS=-@` 编译，dtb 原生带 `/__symbols__`，
  满足原厂 ABL `ufdt_overlay_do_fixups` 契约；自造 DTBO 仅保留 `spmi_bus` 一条
  fixup 且 `__overlay__` 为空，对主线 dtb 零属性写入。
- **启动链**：保留原厂 ABL，用 `root=PARTUUID=...` 由内核解析根；
  `super` 分区复用为普通 ext4 数据卷，不改 GPT。
- **AVB**：`boot` 链分区 + `vbmeta` 聚合其余描述符，
  末尾 `avbtool verify_image --follow_chain_partitions` 全链验证。

## 许可与免责

构建脚本与配置素材按各文件 SPDX 标头使用；内核源码遵循 GPL-2.0。
原厂镜像与专有固件不随本仓库分发，请自行从设备提取。
刷机会清除数据并可能使设备无法启动，操作前请自行备份并确认分区布局相符。

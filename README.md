<p align="center"><img src="docs/assets/n-stack.svg" width="84" height="84" alt="N Stack"></p>

# N Stack

**N Stack（堆栈）** 把同一次连拍的相机 RAW 合成为一张可继续调色的 DNG。你可以按多个降噪强度处理同一组照片，在 100% 视图里同时看暗部噪点、字边和随风摆动的叶片，再导出喜欢的一档。

RAW burst stacking for macOS. Merge a burst into a mosaic DNG, compare denoising strengths side by side, and inspect local motion before choosing a result. [Desktop usage and build instructions in English](electron/README.md)

[下载 macOS 版](https://github.com/NIKKO-cloud/N-Stack/releases/latest)

## 选择处理方式

| 拍摄情况 | 可以先试 | 看图时留意 |
|---|---|---|
| 一般手持连拍 | Fast 或 Higher quality（HQ），比较 1–22 档 | Fast 在空间域融合，HQ 在频域融合。HQ 的末端锐化可以关闭，便于观察文字边缘和颗粒。 |
| 树叶或衣袖在动，背景大致稳定 | 在“合成算法”选 **运动保护 HQ** | 强降噪继续作用于静止区。在移动轮廓处，软件优先采用与主帧位置相符的观测。 |
| 建筑转角、文字交点有清楚的二维纹理 | 选 **高质量** 或 **运动保护 HQ**，勾选 **细调静态细节** | 至少三张 Bayer RAW。额外一帧帮助复核亚像素位移，平墙和重复图案通常沿用原配准。 |
| 飞虫等短时遮挡，想保留背景 | 在“合成算法”选 **清理短时遮挡** | 至少四张不同的 Bayer RAW。一个位置需要有占多数的可靠背景观测。遮挡持续过久或对比度过低时，仍可能留下痕迹。 |
| 三脚架固定、场景和曝光稳定 | 单独比较 23 档静态平均 | 直接平均传感器上相同位置的观测。微风、快门震动和轻微位移都会影响边缘。 |

## 使用

N Stack 适用于 macOS 13 或更新版本。拖入同一次连拍的 RAW、一个文件夹，或点击“选择”。DNG 可直接处理，NEF、ARW 等格式需先安装 Adobe DNG Converter。[Adobe DNG Converter](https://helpx.adobe.com/camera-raw/using/adobe-dng-converter.html)

1. **自动建议。** 首次打开时默认推荐算法并试算强度。测量时先显示初步算法和主帧，完成后给出有测量支持的档位。在“查看测量与判断依据”中可以检查暗部噪声、纹理响应、运动边缘或保存 JSON 报告。只想看算法时，可选“快速判断算法”。
2. **保存或放大比较。** 点“保存推荐 DNG”写入“图片/N Stack”。若有一段推荐范围，点“比较 … 档”打开联动预览；选 100% 看边缘，导出 A、B 或全部档位。批量导出的 DNG 放在所选位置的新子文件夹里。
3. **自己决定。** 点“手动选档”可沿用建议的主帧，自选强度；也可直接切换到“单张 DNG”或“多档对比”。用“合成这组”或“比较这组”可重复处理，无需再选照片。运动保护、短时遮挡清理和静态细调使用 1–22 档；Fast 和普通 HQ 的单张模式另有 23 档静态平均。HQ、运动保护和清理均可关闭 HQ 末端锐化。
4. **同档对比算法。** 切换到“算法对比”，从 1–22 档选一个共用档位。A、B 各自设置算法、静态细调、HQ 锐化、曝光、对齐块大小、搜索距离和输出位深。也可以两边选同一种算法，只改一项参数。两张图共用原始连拍与主帧，并可单独或一起导出。若选了“清理短时遮挡”，两边都使用清理模式选出的主帧。

<img src="docs/assets/desktop-advice.png" width="460" alt="九帧模拟摆叶的桌面诊断结果，推荐运动保护 HQ 第 13 档，可比较 13–15 档">

建议器会试算几个代表强度。推荐静态平均前，还会在全幅 Bayer RAW 上逐帧检查运动。共同模糊和低于噪声的微小运动可能漏检，证据有限时建议手动比较。推荐导出沿用实际试算的配准、原始位深和关闭曝光调整的设置。[算法依据与验证范围](docs/algorithms.md)

需要脚本化处理时，使用应用自带的 `burst-analyze`。[桌面与命令行用法](electron/README.md)

## 从源码构建

在 macOS 安装 Apple Command Line Tools 和 Python 3.9 或更新版本。从 Electron 的发布页下载与本机架构匹配的运行时压缩包。下面以 Apple Silicon 为例，打包脚本会核对压缩包的 SHA-256。克隆时带上子模块，以取得固定版本的 DNG 依赖。[Electron 45.6.0](https://github.com/electron/electron/releases/tag/v45.6.0)

```sh
git clone --recurse-submodules https://github.com/NIKKO-cloud/N-Stack.git
cd N-Stack
python3 electron/scripts/build-native.py
python3 electron/scripts/package-mac.py \
  --electron-zip "$HOME/Downloads/electron-v45.6.0-darwin-arm64.zip" --out releases/local
open "releases/local/N Stack.app"
```

普通 Git 克隆可在仓库根目录执行 `git submodule update --init` 补齐依赖。GitHub 的源码 ZIP 省略子模块，构建请使用 Git 克隆。[构建和测试说明](electron/README.md)

## 算法来源与许可

处理引擎基于 Burst Photo v1.7，算法源自 Google 2016 年的 HDR+ 论文。研究文献、继承的代码与本项目改动列在算法来源页。项目代码采用 GPL-3.0。[算法来源](docs/algorithms.md) · [第三方声明](NOTICES.md) · [许可证](LICENSE)

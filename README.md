<p align="center"><img src="docs/assets/n-stack.svg" width="84" height="84" alt="N Stack"></p>

# N Stack

**N Stack（堆栈）** 把同一次连拍的相机 RAW 合成为一张可继续调色的 DNG。你可以按多个降噪强度处理同一组照片，在 100% 视图里同时看暗部噪点、字边和随风摆动的叶片，再导出喜欢的一档。

RAW burst stacking for macOS. Merge a burst into a mosaic DNG, compare denoising strengths side by side, and inspect local motion before choosing a result. [Desktop usage and build instructions in English](electron/README.md)

## 选择处理方式

| 拍摄情况 | 可以先试 | 看图时留意 |
|---|---|---|
| 一般手持连拍 | Fast 或 Higher quality（HQ），比较 1–22 档 | Fast 在空间域融合，HQ 在频域融合。HQ 的末端锐化可以关闭，便于观察文字边缘和颗粒。 |
| 树叶或衣袖在动，背景大致稳定 | 命令行选 `motion` | 强降噪继续作用于静止区。在移动轮廓处，软件优先采用与主帧位置相符的观测。 |
| 建筑转角、文字交点有清楚的二维纹理 | 给 `hq` 或 `motion` 加 `--static-detail` | 至少三张 Bayer RAW。额外一帧帮助复核亚像素位移，平墙和重复图案通常沿用原配准。 |
| 飞虫等短时遮挡，想保留背景 | 命令行手动选 `clean` | 至少四张不同的 Bayer RAW。一个位置需要有占多数的可靠背景观测。遮挡持续过久或对比度过低时，仍可能留下痕迹。 |
| 三脚架固定、场景和曝光稳定 | 单独比较 23 档静态平均 | 直接平均传感器上相同位置的观测。微风、快门震动和轻微位移都会影响边缘。 |

## 使用

在 macOS 13 或更新版本打开 **N Stack**，拖入一组 DNG 或选择文件夹。处理 NEF 等相机原始格式时，先安装 Adobe DNG Converter。选 **Compare levels** 可设起点、终点和步长，选 **Single DNG** 可直接保存一档。比较窗口支持两侧联动缩放、平移和分别导出 DNG。[Adobe DNG Converter](https://helpx.adobe.com/camera-raw/using/adobe-dng-converter.html)

随应用附带的 `burst-analyze` 可以先诊断，再按需导出。把下面的应用和照片路径换成本机位置。第一条处理命令输出带传感器坐标的报告，第二条导出关闭 HQ 末端锐化的运动保护对照档。

```sh
analyze="/Applications/N Stack.app/Contents/Resources/burst-analyze"
"$analyze" "/path/to/burst" --json
"$analyze" "/path/to/burst" --method motion --levels 13-15 --no-gain --export "/path/to/output"
```

建议器在选定区域试算 1、7、13、19、22 档，测量暗部噪声、纹理响应和运动边缘拖影。准备建议 23 档时，还会在整幅 Bayer RAW 上逐帧检查运动。报告可给出需人工比较的结果。短于一次曝光的运动、所有帧共有的模糊，以及弱于噪声的变化，都可能在检查中漏过。[算法依据与验证范围](docs/algorithms.md)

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

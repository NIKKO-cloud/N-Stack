# RAW 连拍合成的算法来源

N Stack 的代码直接派生自 **Burst Photo v1.7**。Google 的 HDR+ 论文解释了配准和融合的研究原理，Burst Photo 把这些原理实现为 macOS 上的 Swift/Metal 程序。本项目在这份实现上改动，并保留原有 Fast、HQ 和静态平均三条处理路径。[上游固定版本](https://github.com/martin-marek/hdr-plus-swift/tree/69cb0572bb6712e160c448260125cb6099bdfd87) · [原作者与依赖](../NOTICES.md)

## 上游算法及文献

| 来源 | 在软件中的对应关系 |
|---|---|
| Hasinoff 等，*Burst photography for high dynamic range and low-light imaging on mobile cameras*，SIGGRAPH Asia 2016 | 在等曝光 Bayer RAW 连拍中选一张参考帧，其他帧经金字塔分块配准，再用随差异和噪声变化的频域权重融合。参考帧确定输出坐标和运动物体的时刻。论文还包含后续显影，本项目的主要交付物是可继续显影的 DNG。[论文](https://research.google/pubs/burst-photography-for-high-dynamic-range-and-low-light-imaging-on-mobile-cameras/) |
| Martin Marek 等，*Burst Photo* v1.7 | 直接沿用其多级块配准、Fast 空间域加权、HQ 频域融合、23 档不配准平均以及 DNG 读写。包围曝光支持也来自这一实现。常规等曝光处理以时间中间帧作参考。HQ 末端对部分频率施加增益，本分支提供关闭选项。[上游版本](https://github.com/martin-marek/hdr-plus-swift/tree/v1.7) · [空间域实现](../burstphoto/merge/spatial.metal) · [频域实现](../burstphoto/merge/frequency.metal) |
| Liba 等，*Handheld Mobile Photography in Very Low Light*（2019）；Monod、Delon、Veit，*An Analysis and Implementation of the HDR+ Burst Denoising Method*（2021）；Delbracio、Sapiro，*Burst Deblurring*（2015） | 上游 HQ 内核在权重计算处列出了这些来源。它参考了运动失配对去噪强度的调节、成对 Wiener 收缩，以及用频率幅值影响帧的权重。具体增益和四个 CFA 通道间的权重组合以代码为准。[Liba 等](https://research.google/pubs/handheld-mobile-photography-in-very-low-light/) · [Monod 等](https://www.ipol.im/pub/art/2021/336/) · [Delbracio 与 Sapiro](https://openaccess.thecvf.com/content_cvpr_2015/html/Delbracio_Burst_Deblurring_Removing_2015_CVPR_paper.html) |
| Shi、Tomasi，*Good Features to Track*（1994）；Lucas、Kanade，*An Iterative Image Registration Technique with an Application to Stereo Vision*（1981）；Wronski 等，*Handheld Multi-Frame Super-Resolution*（2019） | 新静态细调使用梯度矩阵的较小特征值筛选二维纹理，再用局部 Lucas–Kanade 拟合小数位移。Wronski 等给出了在多帧 RAW 粗匹配后做局部细调的研究先例。本项目保留输入分辨率，在四个 Bayer 相位上分别采样并输出马赛克 DNG。[Shi 与 Tomasi](https://publications.ri.cmu.edu/good-features-to-track) · [Lucas 与 Kanade](https://publications.ri.cmu.edu/an-iterative-image-registration-technique-with-an-application-to-stereo-vision-ijcai) · [Wronski 等](https://research.google/pubs/handheld-multi-frame-super-resolution/) |

## 本项目的改动

- **选主帧与多帧模板。** 自动主帧模式在时间中点附近最多五张候选中评估边缘，扣除噪声贡献。包围曝光先看最低曝光组的高光裁切。不一致的粗配准网格可以参考局部中位数模板，估计某帧时把它从模板中排除。模板用于定位，融合从各张原始 RAW 读取。[主帧选择与模板](../burstphoto/merge/BackgroundRecovery.swift)
- **摆动的树叶与短时遮挡。** `motion` 在有运动证据的轮廓处偏向与主帧相符的观测，让静止背景继续降噪。`clean` 追求不同的拍摄结果。当不同时段的观测支持同一背景时，可以去掉只出现两三帧的飞虫。两种模式都使用实测 RAW。Clean 的眼部保护调用本机 Apple Vision 定位眼区，在该范围内偏向主帧表情。[合成内核](../burstphoto/merge/BackgroundRecovery.metal) · [眼部定位代码](../burstphoto/merge/ReferenceEyes.swift) · [Apple Vision](https://developer.apple.com/documentation/vision/vndetectfacelandmarksrequest)
- **静态细节的亚像素配准。** 检查梯度能否约束两个方向、附近是否有同样好的匹配，再用第三帧复核位移是否闭合。两个独立采样集合都确认误差下降，才在该块使用修正。文字和建筑角点由局部亮度梯度定位，不需要 OCR、物体识别或生成纹理。[判定与采样内核](../burstphoto/merge/StaticDetail.metal) · [对照实验](static-detail-validation.md)
- **选档与可复核的建议。** 桌面窗口和命令行共用建议器，测量噪声、纹理保留和运动边缘。普通配准融合从五个代表强度试算；对可能适合 23 档平均的序列，还会用相互覆盖的 8×8 RAW 窗口检查各帧、各 Bayer 相位。JSON 报告记录采样区域、触发运动检查的位置与建议依据。缺少可靠观测时可返回人工比较。这个判断是工程阈值，目前没有跨机型标定的正确率。[建议逻辑](../electron/native/BurstAnalysis.swift) · [整帧检查](../electron/native/FullFrameMotion.metal) · [测试场景](../tests/burst_advisor.py)

## 怎样理解验证结果

静态细调在七组原生相机连拍上做了留帧验证。每组中间五张参与合成，首尾两张留给评分。强度 22 时，可可靠配准区域的预测误差在六组下降 0.87%–3.41%，一组持平。受控笔画和直角另有已知真值，可分别测量边缘误差与空白区域的噪声。[逐组结果、评分偏差与复现方法](static-detail-validation.md) · [早期整数细调对照](static-guide-study.md)

运动和遮挡使用了已知轨迹的模拟叶片、受控暗斑，以及在真实 RAW 连拍中注入的遮挡。真实树叶或飞虫没有逐像素真值。弱对比度、持续占据多数帧的遮挡、整幅同向运动和每张共有的曝光内模糊，都会限制判定。实拍研究使用 Google HDR+ Burst Photography Dataset；公开仓库提供实验方法、测量值和示意图。[运动及遮挡的分项结果](background-recovery-validation.md) · [数据集和许可](https://hdrplusdata.org/dataset.html)

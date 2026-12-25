# 虚拟摄像头（Wam Bam A Free Cam 中文版）

越狱 iOS 的虚拟摄像头：把视频或图片设为摄像头画面，所有打开相机的 App（系统相机、抖音、微信等）看到的都是你的素材。可以全局生效，也可以只对指定 App 生效。

原项目由 [awolfafterdark](https://github.com/awolfafterdark/Vcam) 开发（MIT 许可），中文版在此基础上加了简体中文界面、按时间戳同步的帧引擎、离线授权、App 内预览和空闲省电。

> 英文原版说明见 [README.en.md](README.en.md)。

## 支持范围

| 项目 | 说明 |
|---|---|
| iOS | 15、16、17、18、26+ |
| 越狱 | Dopamine 2/3（rootless）、rootful、roothide |
| 架构 | arm64、arm64e |
| 注入 | ElleKit、Substrate、Substitute |

iOS 18 起相机采集进程是 `cameracaptured`，iOS 15–17 是 `mediaserverd`，插件会自动识别。

## 功能

**素材**
- 视频：按源视频时间戳解码（支持任意帧率，原速播放不加速），循环播放
- 图片：作为静帧输出
- 从相册（PHPicker）或文件（文件 App）导入；导入是原子操作
- **App 内预览（中文版）**：在 App 里直接播放素材并带原声，开播前就能核对画面和口型

**画面**
- 填充 / 适应 / 拉伸三种模式
- 旋转 0° / 90° / 180° / 270°
- 水平、垂直镜像
- 缩放、左右/上下偏移、重置画面

**声音**
- 静音 / 视频原声 / 麦克风 / 自定义音频文件（循环播放）

**作用范围**
- 全局生效，或
- 按 App 开关（带搜索的已安装 App 列表）

**控制方式（三个，按方便程度排序）**
1. 桌面悬浮球（可拖动；开/暂停/关、暂停键 II、水平镜像 ⇄、镜头 双/后/前、麦克风静音）
2. 系统设置里的面板（PreferenceLoader）
3. 主 App（所有功能都能在这里操作）

**安全**
- 连续崩溃自动熔断（防开机卡死），可在 App / 设置里解除
- 每个 hook 安装前校验，可单独跳过
- 重启摄像头进程按钮，不用重启手机

**省电（中文版）**
- 3 秒内没有 App 请求相机画面时暂停解码，开直播/开相机时自动恢复

## 授权（中文版）

中文版带**离线授权**（一机一码 / 永久买断）：

1. 打开 App →「授权」一栏显示「设备码」（16 位十六进制），点一下可复制
2. 把设备码发给卖家 → 卖家生成授权码
3. 点「输入授权码」粘贴 → 激活 → 状态变成「已授权」

授权码用 ECDSA P-256 私钥签名，插件内只放公钥，**不需要联网**。授权绑定共享目录里的 `device_id` 文件，删除 `/var/mobile/Library` 下的 WamBam 目录会更换设备码（需要重新发码）。未授权时插件不会替换画面（使用真实摄像头），也不替换音频。

## 工作原理（简述）

- 相机每一帧都经过 `CMCapture.framework` 的 `BW*` 节点图，插件在输出节点（`BWNodeOutput -emitSampleBuffer:`、`BWImageQueueSinkNode`、`BWRemoteQueueSinkNode`、`BWPhotoEncoderNode`、`BWStillImageSampleBufferSinkNode`、`BWStillImageScalerNode`、`BWVideoCompressorNode`、`BWAudioConverterNode`）注入，用素材帧替换真实相机帧。
- 帧引擎（`VCamHost/VCamFrameEngine.m`）：30Hz timer，按源视频 PTS 判断当前该显示哪一帧；落后时跳帧，下一帧未到时保持当前帧；按客户端请求的尺寸/像素格式缓存渲染结果（LRU，最多 4 种）。
- 音频：`VCamAudioEngine`（守护进程内，替换麦克风采集）和 `VCamClientAudio`（App 内 AudioUnit/AudioQueue/AVAudioEngine 采集替换），文件音轨循环播放。
- 配置：`VCamConfig` 写 plist 并发布到 `VCamSharedState` 共享内存，Darwin 通知 + 0.5s 轮询兜底。
- 防卡死：dylib 构造函数里先查 boot guard，连续 3 次崩溃写熔断开关，下次启动不再注入。

### 防卡死保护流程

1. 确认自己确实在相机守护进程中
2. **先查 boot guard**（在任何分配/hook 之前）
3. 检测系统版本、确认采集宿主
4. 打开共享内存（失败就安静退出）
5. 初始化 Metal、解析素材
6. 安装 hooks（每个单独校验、可跳过）
7. 订阅配置变更
8. 启动帧泵
9. 写入"存活"标记，清空崩溃计数

启动时发现残留标记 → 上次运行中途死了；窗口内连续三次 → 写熔断开关 → 后续不再注入。解除方法：App 或设置里点「解除防卡死开关」。

## 构建

需要 [Theos](https://theos.dev)。roothide 用 [roothide fork](https://github.com/roothide/theos)。

```bash
# rootless（Dopamine / palera1n rootless）
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
# rootful
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=
```

本仓库的 GitHub Actions（`.github/workflows/build.yml`）构建 rootless + rootful 两种 deb；`syntax-check.sh` 在 Linux 上用真实 iOS SDK 做语义检查。产物在 Actions 的 `wambamvcam-rootless` artifact。

## 目录结构

- `VCamHost/`：守护进程内 dylib（帧引擎、音频引擎、hooks）
- `VCamClient/`：App 内 dylib（按 App 判定、客户端音频替换）
- `VCamSpringBoard/`：悬浮球 HUD
- `VCamApp/`：主 App（授权、素材、预览、诊断）
- `VCamPrefs/`：系统设置面板
- `Shared/`：共享代码（配置、路径、授权 `VCamLicense`、共享内存、防卡死）
- `layout/`：deb 打包文件与 postinst/postrm

## 已知限制

- 越狱插件无法完全防住有心人反编译或修改二进制，授权防的是普通复制传播。
- 视频是单素材循环，暂不支持多视频播放列表。
- 音画如果仍有固定偏差，需要后续加延迟微调参数。

## 许可

MIT License。原项目版权归 yiffysec 所有，修改与分发需保留 `LICENSE` 中的版权声明。

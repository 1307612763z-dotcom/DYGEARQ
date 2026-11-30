# DYGEARQ

iOS 抖音「强制最高画质」自签 dylib（非越狱，注入式）。

> 目标版本：抖音 **41.2.0（412021）**，iOS 27.0.1，iPhone 16 Pro Max。
> 机制为**只读 getter 接管**，不修改抖音任何模型对象。

## 1. 结论先行

抖音 iOS 在 `AWEVideoModel` 上同时存在两份码流数据：

| 字段 | 内容 | 实测 |
|---|---|---|
| `bitrateModels` | 服务端**已选中**的 1 条流 | count = 1 |
| `manualBitrateModels` | **完整码流梯子**（清晰度菜单的数据源） | count = 3~7 |
| `bitrateRawData` | 原始码流数据（接口原始） | 0~8 |
| `bitrateModels_origin` | 原始模型列表 | 多为 0 |

播放器实际取流走的是 `AWEVideoModel` 的 getter：

- `- (NSArray *)bitrateModels`
- `- (AWEURLModel *)playURL`
- `- (AWEVideoBSModel *)playBSModel`

因此**不需要写回模型**，只要在这三个 getter 里返回「梯子中最高档」那一条即可。
这是本项目唯一的核心实现，也是 DYYY（MIT）采用的同类思路；本项目把它适配到
`manualBitrateModels` 才是梯子的 41.2.0 版本，并按**分辨率优先**选档。

日志实测（v17）：

```
选档[bitrateModels] gear=1080_1_2 1080x1350 rate=539608（候选 5）
选档[playURL]      gear=1080_…
getter 命中 playBSModel: orig=(nil) manual=5
```

## 2. 数据结构（AWEVideoBSModel，实测 21 个 ivar）

```
_gearName      NSString    档位名，如 1080_1_2 / adapt_lowest_1080_1 / 4_1_1
_qualityType   NSNumber    质量枚举
_bitrate       NSNumber    码率（bps），选档主要依据之一
_playAddr      AWEURLModel 播放地址；分辨率在 imageWidth/imageHeight
_isH265        NSNumber    1=H.264 / 2=ByteVC(H.265)
_realBitrate / _videoBitrate / _vGearId / _vGearTag / _uVmaf
_hdrType / _hdrBit / _videoFPS / _selectedSpeed / _videoExtra ...
```

`AWEURLModel` 关键字段：`originURLList`（多 CDN 地址）、`imageWidth`、`imageHeight`、
`URLKey`、`fileHash`。

选档算法（Tweak.m `DKQPickBestModel`）：

1. 分辨率面积 `imageWidth * imageHeight` 优先；
2. 面积相同则比 `bitrate`；
3. 返回该 `AWEVideoBSModel`。

## 3. Hook 清单

| 类 | 方法 | 作用 |
|---|---|---|
| `AWEVideoModel` | `bitrateModels` | 返回梯子最高档（单元素数组） |
| `AWEVideoModel` | `playURL` | 返回最高档的 `playAddr` |
| `AWEVideoModel` | `playBSModel` | 返回最高档 `AWEVideoBSModel` |
| `AWEPlayVideoViewController` | `setModel:` / `_bitrateRawDataWithVideoModel:` | 只读诊断 |
| `AWEDPlayerViewController_Merge` | `setModel:` / `updateWithPlayerModel:` / `play` | 只读诊断 |

所有 hook 只替换返回值，**不做任何 KVC 写入**。开关：`gEnabled`（总开关）、
`gRewriteModels`（getter 接管）。

## 4. 踩过的坑（重要，勿重犯）

1. **不要写 `bitrateModels` / `manualGearType` / `switchableGearsType`**
   - `manualGearType` 是枚举，不是数组下标；写 manual 下标到 bitrate 索引空间会越界；
   - 写共享 feed 模型会触发 KVO 风暴，表现为「播 3 秒闪退」，且不可逆。
2. **不要 `@autoreleasepool` 包住返回 autoreleased 对象的 getter**
   - 池在 return 时回收数组 → 调用方拿到悬垂指针，必崩。
3. **`DKQLog` 是 C `vsnprintf`，不支持 `%@`**
   - 历史事故：格式串改成 `%s` 但实参仍是 `id` → 段错误；现已开启
     `-Wformat -Wformat-signedness`，由编译器拦截。
4. **hook 安装顺序**：先 `method_getImplementation` 写入全局原实现，再
   `method_setImplementation`，否则存在「hook 已生效、原实现还是 NULL」的窗口，会丢调用。
5. **继承方法不要改父类 Method**：会污染整个类族，极端时 `gOrig == hook` 自递归。
6. 日志与取值层的历史缺陷与修复清单见 `docs/审查报告-*.md`。

## 5. 配置与目标分辨率

### 5.1 现状（默认）

不限制分辨率，始终返回 `manualBitrateModels` 梯子里**分辨率最高**的一档
（面积优先，其次码率）。对绝大多数视频就是该视频可用的最高档。

### 5.2 编译期锁定目标（已支持）

`Tweak.m` 顶部：

```c
/* 目标分辨率上限（短边像素）。0 = 不限制，始终取梯子里最高档。 */
static const long long gTargetHeight = 0;
```

| 想要 | 取值 | 行为 |
|---|---|---|
| 最高（默认） | `0` | 梯子里最高档 |
| 锁 1080p | `1080` | 只在短边 ≤1080 的候选里挑最高；没有可用候选时回退到最高档 |
| 锁 1440p | `1440` | 同上 |
| 锁 720p | `720` | 省流量模式 |

改完重新构建即可，启动日志会打印 `targetH=…` 自证。

### 5.3 运行时配置（规划，尚未实现）

理想形态是 `Documents/DYGEARQ.conf`：

```ini
enabled=1
target_height=1080     # 0 = 最高
verbose=0
```

目前**没有实现**，原因是非越狱环境下 App 沙盒内的可写通道不稳定：

- WQFiles 是**只读**的，无法在手机上直接写该文件；
- 抖音默认不开启 `UIFileSharingEnabled`，文件 App 看不到它的 Documents；
- 若强行实现「读文件」，用户拿不到编辑手段，等于死配置。

因此现阶段推荐**编译期常量**（5.2）。若后续出现可写通道（例如通过注入的
其他插件写文件、或做一个带 UI 的独立插件），再按 5.3 的键名实现即可，
不需要改 hook 逻辑。

## 6. 日志

路径（双写）：

```
<App 沙盒>/Documents/DYGEARQ.log
<App 沙盒>/tmp/DYGEARQ.log
```

默认（`gVerboseLog = 0`）只写：启动信息、hook 安装结果、前 3 条模型摘要、前 6 次选档。
完整诊断需要把 `gVerboseLog` 改为 1 重新编译。

## 7. 构建

### GitHub Actions（推荐）

push 到 `main` 后自动构建（`macos-15-intel` + Theos + iOS 16.5 SDK），产物：
`DYGEARQ-dylib` → `DYGEARQ.dylib`（arm64 + arm64e，ldid 签名）。

### 本地

```bash
export THEOS=~/theos
make clean all
# 产物：.theos/obj/debug/arm64/DYGEARQ.dylib
```

## 8. 安装（非越狱）

用签名工具（LCSign 等）注入抖音 IPA：

1. 删除旧插件条目（覆盖安装不生效）；
2. 添加 `DYGEARQ.dylib`，注入方式选「通过主程序」或「通过 LoadControl」；
3. 签名并安装；
4. 打开抖音刷视频，观察 `Documents/DYGEARQ.log`。

## 9. 已验证效果

- AWEVideoBSModel 梯子 5 档（如 720p 784kbps → …），播放器取到梯子中最高分辨率档
  （示例 1080x1350 / 539kbps）；
- 主观画质提升明显，放大后细节清晰；
- v16 / v17 / v18 连续验证无闪退。

## 10. 已知限制

- 服务端不下发更高档位时无解（模型里没有的档不能凭空造）；
- 覆盖范围：短视频推荐流（`AWEPlayVideoViewController` / `AWEDPlayerViewController_Merge`）；
  直播、下载暂未覆盖；
- 抖音升级后类名/字段可能变化，需重新确认三个 getter 与 `manualBitrateModels`。

## 11. 致谢与许可

- getter 接管思路来自 [Wtrwx/DYYY](https://github.com/Wtrwx/DYYY)（MIT）；
- 代码审查结论见 `docs/审查报告-Hook与改写层.md`、`docs/审查报告-日志与取值层.md`。

本项目以 MIT 协议发布，见 `LICENSE`。

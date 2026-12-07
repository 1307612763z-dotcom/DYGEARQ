# DYGEARQ

> ⚠️ **免责声明：本项目仅用于个人学习、安全研究与技术测试，严禁用于任何违法或侵权活动。**
> 使用前请完整阅读 [DISCLAIMER.md](DISCLAIMER.md)；下载、构建、安装或使用即视为已阅读并同意该声明。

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

选档算法（Tweak.m `DKQPickBestModel`，v22）：

1. 分辨率面积 `imageWidth * imageHeight` 优先；
2. 面积相同则优先 **H.265**（`_isH265 == 2`），降低同画质码率；
3. 再比 `bitrate`；
4. 若 `gTargetHeight > 0`，只在短边 ≤ 目标的候选里选，没有则回退最高档。

## 3. Hook 清单

| 类 | 方法 | 作用 |
|---|---|---|
| `AWEVideoModel` | `bitrateModels` | 返回梯子最高档（单元素数组） |
| `AWEVideoModel` | `playURL` | 返回最高档的 `playAddr` |
| `AWEVideoModel` | `playBSModel` | 返回最高档 `AWEVideoBSModel` |
| `AWEVideoModel` | `downloadURL` / `h264URL` / `playLowBitURL` | 下载路径 → 按 vid 缓存的最高档（v24~v26） |
| `AWEVideoBSModel` | `playAddr` | 只读诊断 |
| `AWEImageAlbumImageModel` | `urlList` | 图集原图优先 + 非 `.image` 优先（v29~v30） |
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

### 5.3 运行时配置（可直接在手机上编辑，推荐）

`Tweak.m` 读取 `Documents/DYGEARQ.conf`，**热加载**：保存后约 0.5~1 秒生效，
不需要重启抖音。首次启动若文件不存在，会自动生成模板（已实测生成 462 字节）：

```ini
# DYGEARQ config (auto-generated template, edit then save)
enabled=1
target_height=0      # 0=最高档；可写 720/1080/1440
verbose=0
log=1
```

**手机上修改方法（WQFiles 自带文本编辑功能）**：

1. WQFiles 打开 `抖音/Documents/DYGEARQ.conf`；
2. 点右上角「编辑」，改 `target_height`（例如 `1080`）或 `verbose`（改 `1` 看完整诊断）；
3. 保存；
4. 回到抖音继续刷视频，约 1 秒内生效；日志会打印 `getter hook: … targetH=1080` 自证。

注意：文件是 UTF-8 纯文本，只改数字即可；`#` 开头是注释。

补充：`engine` 键默认 **0**（v21 起关闭引擎层切档）——画质已由 getter 接管保证；
设为 1 会走 `setPlayerResolution:` 让 App 自己切档，属实验性路径（历史闪退高发区，
日志里表现为 `请求切档 → N`），非必要不建议开启。

### 5.4 图集图片（保存图片路径，v27~v30）

图集（图文作品）的每张图片挂在 `AWEImageAlbumImageModel` 上，实测 27 个 ivar，关键字段：

| ivar | 含义 |
|---|---|
| `_width` / `_height` | **原图宽高**（服务端给出的上限） |
| `_urlList` | 显示/保存用 URL 列表（DYYY 读这个） |
| `_downloadURLList` | 下载直链（`biz_tag=aweme_images`，无 x-signature） |
| `_watermarkFreeUrlList` | 无水印 URL 列表 |
| `_compressedUrlListModel` | 压缩版本模型 |

同一张图在 `_urlList` 里通常有三种形态（实测）：

```
# 1) 缩放版（如 1290x2796），DYYY 原来命中的就是它 → 保存出来糊
.../tos-cn-i-xxx/_offtrans__1290x2796_<hash>

# 2) 原图（W:H 与 _width/_height 一致，q80）
.../ogE9...~tplv-dy-aweme-images-ds-rs-v1:1920:4162:q80.jpeg

# 3) 下载/无水印直链（biz_tag=aweme_images）
.../tos-cn-i-xxx?biz_tag=aweme_images&se=false&sc=image&l=...
```

DYYY 的保存逻辑是「遍历 `urlList`，取第一个路径后缀不是 `.image` 的 URL」——
它**不看分辨率**，所以会命中第 1 种缩放版；若候选全是 `.image`（动图容器格式），
则报「没有找到合适格式的图片」。

插件在 `AWEImageAlbumImageModel -urlList` 里做三件事：

1. 解析每个 URL 的尺寸/质量：`~tplv-…:W:H:qN` 与 `_offtrans__WxH`；
2. 选「面积最大 → 质量最高」，并**优先排除 `.image` 后缀**；
3. 返回 `[原图, 其余候选…]` 数组——原图排第一，同时保留兜底，避免 DYYY 跳过 `.image` 后无候选。

日志（v30 起每会话最多 4 条）：

```
[img] 选图 -> 面积=5921280 质量q=80 后缀image=0（候选 3）
```

`1920 × 3084 = 5,921,280`，说明选中的就是原图。

注意：原图尺寸由服务端决定，有的作品原图本身只有 400×762，这种情况下保存出来就是 400 宽，
不是插件没生效。图集字段诊断（ivar dump、每条 URL 路径）默认关闭（`gImgDiagBudget = 0`），
需要排查时把它改成 6 重新编译即可。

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

## 9. 已验证效果与验证方法

- AWEVideoBSModel 梯子 5~8 档（如 720p 784kbps → 2160p 8074kbps），播放器取到梯子中最高分辨率档
  （示例 1080x1350 / 539kbps、1920x1200 / 1916kbps、2160p / 8074kbps）；
- 主观画质提升明显，放大后细节清晰；
- v16 / v17 / v18 连续验证无闪退。

**怎么确认"真的在播高画质"**（v22 起自动打一行）：

```
[验证] 选中 ame_bvc1_vip_direct_vs_r1_adapt_lower_4_1 3840x2160 8074kbps → 实际 8074kbps res=4 ✅匹配
```

判据是三个数：

| 数值 | 来源 | 含义 |
|---|---|---|
| `选中 … kbps` | 我们返回的 `AWEVideoBSModel._bitrate` | 目标档位码率 |
| `实际 … kbps` | `videoBitrateDidChange:resolution:bitrate:` 回调参数 | **实际在播码率** |
| `✅匹配` | 两者相差 ≤20% | 真的在播该档 |

注意：`res=4` 是 `TTVideoEngine` 枚举，不是分辨率；判断 2K/4K 只看码率是否对得上。
历史日志中的实证：`码率回调 bitrate=8074988` 与选中档 `rate=8074988` 完全一致。

## 10. 已知限制

- 服务端不下发更高档位时无解（模型里没有的档不能凭空造）；
- 覆盖范围：短视频推荐流（`AWEPlayVideoViewController` / `AWEDPlayerViewController_Merge`）；
  直播、下载暂未覆盖；
- 抖音升级后类名/字段可能变化，需重新确认三个 getter 与 `manualBitrateModels`；
- 图集原图受服务端限制（有的作品原图本身只有 400px 宽，保存出来不可能更清晰）；
- 视频下载走「按 vid 缓存的最高档」：同一视频需先在本次启动内播放过才有缓存，
  否则只能拿到下载实例自身的梯子（可能比播放档低）。

## 11. 致谢与许可

- getter 接管思路来自 [Wtrwx/DYYY](https://github.com/Wtrwx/DYYY)（MIT）；
- 代码审查结论见 `docs/审查报告-Hook与改写层.md`、`docs/审查报告-日志与取值层.md`。

本项目以 MIT 协议发布，见 `LICENSE`。

[![](https://img.shields.io/badge/powered_by-dsh-4D6BFE?style=flat-square&logo=deepseek&logoColor=white)](https://github.com/deepseek-ai/deepseek-harness)

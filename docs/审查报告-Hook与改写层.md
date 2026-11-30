# DYGEARQ Hook 机制与模型改写 —— 只读代码审查

**审查对象**：[Tweak.m](dykiller-fork/plugins/quality/Tweak.m)（799 行，未做任何修改）
**构建前提**（据同目录 `Makefile` / `control` 核实）：

```
ARCHS = arm64 arm64e
DYGEARQ_CFLAGS = -fobjc-exceptions -fno-objc-arc -Wno-everything
```

**审查方式**：纯静态分析（无越狱设备可跑）。所有"A 方法怎么实现"的判断都来自抖音 41.3.0 的常见形态，凡属未验证的假设，报告里会显式标注"待设备验证"。行号均指当前文件。

**一句话结论**：取原始 IMP 的手法本身没问题（arm64e 上不是 PAC 问题），真正的崩溃源是 ①"先装 hook、后发布 gOrig"的窗口 ②继承兜底把钩子装到父类 Method ③在引擎码率回调里无闩锁、无重入保护、`completion:nil` 地调切档 API ④`enabled=0` 关不掉第③条。模型改写那段（`gRewrite=0`）现在是**死代码但一旦打开就是高危**，建议永久放弃"写 `bitrateModels`/写 `originURLList`"这两条路。

---

## 结论速览（对应你列的 7 个问题）

| # | 问题 | 结论 | 详见 |
|---|---|---|---|
| 1 | `method_setImplementation` 返回值当 original 调用是否安全 | **手法正确**（这就是 objc4 官方取旧 IMP 的方式，内部会 flush 方法缓存；arm64e 上 IMP 与 C 函数指针同一 ptrauth key，转型调用不会 PAC 失败）。**不安全的是封装方式**：先 swap、后写全局变量（S1 窗口丢调用）；签名/ABI 完全没校验（M8：`void` 声明接 BOOL/struct 返回值会污染返回寄存器）；用 `gOrig != NULL` 当"已安装"标记（S1/S2） | S1、S2、M8 |
| 2 | KVO 子类反复 hook 是否重复包装/递归 | **当前不会**（只用 `objc_getClass`，从不 hook `object_getClass` 返回的动态类）。但这是"靠不变量成立"而非"靠代码保证"：一旦有人改成 `object_getClass(self)`，`NSKVONotifying_*` 的 setter 是它的 own method，会被反复包装且 `gOrig` 只能存一个 → 立刻退化成丢调用或自递归。**真正的 KVO 风险是"写"**：`setValue:forKey:` 触发 notifying setter → 观察者同步回调 → 重入 `setModel:` | Q2 专项、S5、M7 |
| 3 | 主线程/后台并发 + 全局 `gOrig*` 无锁 | 8 字节对齐指针 store 在 arm64 上原子，**不会读到半个指针**；真正的危害是顺序与可见性（S1）以及 `static` 计数器无锁导致的越界写（S7：`dumpedClasses[16]`） | S1、S7、M10 |
| 4 | hook 内调 App 方法（`respondsToSelector`/`setPlayerResolution`）的线程与重入 | **这是本文件最可能的闪退源**：在 `videoBitrateDidChange:` 回调里同步调 `setManualResolution:`/`setPlayerResolution:`（引擎回调线程 + 可能持引擎内部锁 + `completion:nil` + 每次回调都请求、无闩锁）→ 重入死锁 / 非法枚举 / nil block；且 `enabled=0` 关不掉 | S3、S4 |
| 5 | "写回 bitrateModels / manualGearType" 触发 KVO 的后果 | ①把数组换成 1 元素、却把 `manualBitrateModels` 的下标写进 `bitrateModels` 的索引空间 → 越界 ②观察者同步被叫醒 → 重入/非主线程 UI ③破坏共享 feed 模型且不可逆。**替代做法见文末路线一/二** | S5、M1、M2 |
| 6 | `@try/@catch` 覆盖是否完整、异常对象生命周期 | 覆盖**相当好**（几乎每个 App 调用点都有）。缺口 4 个：`debug`/`gears` 的悬垂指针跨语句使用且第 545 行日志在 try 外（M6）；在 try 里做 KVO 写会留下失衡的 willChange（M7①）；吞掉一切异常会掩盖 App 的控制流异常（M7②）；`-Wno-everything` 把编译期签名检查也关了（M7④）。异常对象本身在 MRC 下**只限 catch 块内使用**，本文件用法正确；但 `DKQDesc` 返回的 `const char*` 指向 autorelease 缓冲，不可外传 | M6、M7 |
| 7 | 死循环/递归/野指针 | 死循环：S3 的切档风暴（逻辑上无界）、M10 的 500ms 永久 install 循环。递归：无任何重入保护（S3/S5/M1）。野指针：S6 的 `gKey*` autorelease 全局、M6 的 `debug/gears`、`DKQDesc` 返回值。**没有** unretained 长期持有点（所有 KVC 结果即用即弃），这点是好的 | S3、S6、S7、M6、M10 |

---

## 严重（会崩溃）

### S1. 先安装 hook，后发布 `gOrig*` —— 窗口内原实现被整个丢掉 / 返回 nil

- **行号**：678–692（swap）、711、714、718–742（发布）、615–616、627、633、639、645、658（消费）
- **问题代码**：

```objc
/* L686：这一瞬间钩子已经生效，任意线程都可能进来 */
original = method_setImplementation(methods[i], replacement);
free(methods);
return original;          /* L691 */

/* L711：返回值到这里才写进全局 */
gOrigBitrateP = DKQHookOwn(play, "videoBitrateDidChange:resolution:bitrate:", (IMP)DKQHookBitrateP);
```

```objc
/* L615：读到 NULL 就直接不调原实现 */
if (gOrigBitrateP) ((void (*)(...))gOrigBitrateP)(self, _cmd, player, resolution, bitrate);

/* L658：读到 NULL 就 return nil */
id result = gOrigRaw ? ((id (*)(id, SEL, id))gOrigRaw)(self, _cmd, model) : nil;
```

- **为什么错**：`method_setImplementation` 生效的瞬间起，主线程的 `setModel:`、引擎线程的 `videoBitrateDidChange:` 都可能已经走进 hook，而 `gOrigX` 还是 NULL。此时 hook 是"**静默丢弃原实现**"：void 方法 = 抖音自己的切档/模型设置被吞（VC 的 model 没设上，后续 `self.model.video` 拿到 nil → 空指针路径）；`DKQHookRaw` 更直接，把播放器的原始码流数据变成 `nil` 返回给引擎，下游一解引用就崩。这个窗口只有纳秒~微秒级，但目标进程是"极不稳定"的抖音，且入口是高频回调，概率不可忽略。更糟的是这个坑有第二个触发面：`DKQInstallHooks` 每 500ms 重试一次（L764–768），任何"暂时不存在、后由 App 动态注册"的选择器（`AWEDPlayerViewController_Merge` 这种 `_Merge` 类很可能就是运行时生成的）都会**在出现的那一轮重新踩一次同样的窗口**。
- **最小修复**：把"发布"提到"生效"之前 —— 先读 IMP 再 swap：

```objc
static IMP DKQHookOwn(Class cls, const char *selector, IMP replacement, IMP *outOrig) {
    ...
    IMP old = method_getImplementation(methods[i]);   /* 先读 */
    if (outOrig) *outOrig = old;                      /* 先发布 */
    method_setImplementation(methods[i], replacement);/* 后生效 */
    ...
}
```
   并给每个 hook 加"orig 为 NULL 时不要静默丢弃"的兜底（例如 `if (!gOrigX) { DKQLog("orig 未就绪，跳过 %s", sel); } ` 之外，更重要的是：装 hook 前先 `method_getImplementation` 校验到非 NULL 才算装成功）。另外别把 `gOrigX != NULL` 当作"已安装"标记，单独用一个 `gHookedMask` 位图/结构体记录状态。

### S2. 继承兜底把钩子装到**父类**的 Method 上 —— 污染整个类族 + 串链（潜在自递归）

- **行号**：712–716、732–736
- **问题代码**：

```objc
if (!gOrigBitrateP) {
    gOrigBitrateP = DKQHookOwn(play, "videoBitrateDidChange:resolution:bitrate:", (IMP)DKQHookBitrateP);
    if (!gOrigBitrateP) {
        Method inherited = class_getInstanceMethod(play, sel_registerName("videoBitrateDidChange:resolution:bitrate:"));
        if (inherited) gOrigBitrateP = method_setImplementation(inherited, (IMP)DKQHookBitrateP);
    }
}
```

- **为什么错**：`class_getInstanceMethod` 会沿父类链查找，返回的是**父类自己的 `Method` 对象**。`method_setImplementation` 改的是父类的实现，于是：
  1. **父类的所有子类/实例全被 hook**（抖音里播放器 VC 往往有多个兄弟/派生类，包括非视频详情页的实例），永久生效、无法回退，而且是在我们根本不知道对方是什么类的条件下。
  2. `play` 与 `merge` 都走兜底且继承自同一个祖先时，**第二次 swap 返回的"original"是第一次装进去的 `DKQHookBitrateP`**，即 `gOrigBitrateM == DKQHookBitrateP`，形成 hookM → hookP → 真实现 的串链。这不是死循环，但同一个回调被处理两次、切档逻辑在 Merge 实例上也被触发、日志翻倍，且 `gOrigBitrateP` 与"当前真实实现"的对应关系彻底错位。
  3. 这条链在"某一环的 original 恰好是自己"时会变成**直接自递归 → 栈溢出**。当前靠"只有一个 installer 线程 + 每个选择器只装一次"侥幸不成立，但这是个没有任何代码保证的不变量：将来只要多一个装 hook 的入口（例如 `applicationDidBecomeActive:` 里补装），`gOrigX` 为 NULL 而 hook 已装 → `method_setImplementation` 返回的就是 hook 自己 → 无限递归。
  4. 与 `if (!gOrigX)` 耦合：串链发生后标记非 NULL，但实现可能已被 App 再次 swizzle 覆盖（我们永远不会重装），也可能被另一个复制品包住；标记与真实状态脱节。
- **最小修复**：删掉兜底；如果确实需要"父类有实现也要生效"，只能在**本类上加覆盖**，绝不动父类：

```objc
Method inherited = class_getInstanceMethod(cls, sel);      /* 仅为拿 encoding */
IMP old = method_getImplementation(inherited);
gOrigX = old;                                             /* 先发布 */
if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(inherited))) {
    class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(inherited));
}
```
   并且日志里必须打印"钩子实际装到了哪个类 + encoding + 原 IMP"，否则永远不知道自己在污染谁。

### S3. `DKQNotePlayback` 在引擎码率回调里同步调播放器切档 API（重入 / 后台线程 / `completion:nil` / 无闩锁的请求风暴）

- **行号**：519–611（主体）、574–587、595–610；调用点 617（`DKQHookBitrateP`）
- **问题代码**：

```objc
static void DKQHookBitrateP(id self, SEL _cmd, id player, unsigned long long resolution, long long bitrate) {
    if (gOrigBitrateP) ((void (*)(...))gOrigBitrateP)(self, _cmd, player, resolution, bitrate);
    DKQNotePlayback(self, resolution, bitrate);      /* L617：没有 gEnabled、没有重入保护 */
}
...
if (switchMax > current) {
    [vc setManualResolution:switchMax completion:nil];   /* L578 */
} else if ([vc respondsToSelector:@selector(setPlayerResolution:completion:)]) {
    [vc setPlayerResolution:switchMax completion:nil];   /* L581 */
}
...
if (current >= maximum) return;
[vc setPlayerResolution:maximum completion:nil];         /* L597：同一回调里可能连发第二个请求 */
```

- **为什么错**（五条独立的问题叠在一起）：
  1. **重入引擎**：`videoBitrateDidChange:resolution:bitrate:` 是 TTVideoEngine/播放器从自己的回调线程、很可能**持内部锁**时同步发出的。在回调里再调 `setManualResolution:`/`setPlayerResolution:` 会重入引擎状态机 → 死锁或内部断言失败（抖音闪退的典型形态）。`respondsToSelector` 通过**不能**证明"此刻调用是合法的"。
  2. **后台线程**：视频回调不保证主线程；这两个 API 会去动 `AWEAwemeModel`、播放器、UI 层，非主线程调用属于未定义行为。
  3. **`completion:nil`**：这类 API 的常见写法是 `if (completion) completion(...)`，但**没有任何保证**（也常见 `!completion ?: completion(YES)` 或直接把 block 丢进队列）。一旦 App 没判空，执行地址 0x0 → EXC_BAD_ACCESS。给一个真的 block 的成本几乎为零，没有理由传 nil。
  4. **无闩锁 = 切档风暴**：`currentResolution` 要等切档真正生效才变，而切档期间每次码率回调（秒级甚至更密）都会再请求一次；L574–587 与 L595–610 两个分支还可能在**同一次回调里连发两个互相冲突的请求**（先 manual 到 switchMax，再 player 到 maximum）。引擎被反复 cancel/restart → 花屏、掉帧、甚至把播放器打挂。这是"逻辑上的死循环"，比死循环更难查。
  5. **枚举语义未验证**：`switchMax > current`、`current >= maximum` 把"枚举值大小"当"清晰度高低"。`supportedResolutionTypes` 可能是位掩码、`switchableGears` 可能是 **档位下标** 而不是引擎枚举、`currentResolution` 可能是第三套值域。三套值域互相比较，结论很可能是错的（例如下标 2 vs 枚举 7 → 永远"不满足"，或者反之疯狂切档）。
- **最小修复**（按性价比排序）：

```objc
static __thread int gInHook;          /* 重入保护，iOS/arm64 支持 __thread */
static _Atomic int gSwitchReq;        /* 每个 VC/每个 model 只请求一次 */
...
/* hook 里：只记录，不做任何播放器调用 */
if (gInHook) return; gInHook = 1;
... 写日志 / 置 flag ...
gInHook = 0;

/* 真正切档挪到主线程 + 延迟 + 闩锁 */
if (atomic_exchange(&gSwitchReq, 1) == 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!pthread_main_np() || !gEnabled) return;
        if (!DKQIsMemberOfSupported(vc, max)) return;      /* 值域校验 */
        [vc setPlayerResolution:max completion:^(BOOL ok){ /* 非 nil */ }];
    });
}
```
   并且**用 `videoBitrateDidChange:` 回来的 `resolution` 作为"已生效"的唯一判据**，生效后彻底停止请求；失败最多重试 2 次、间隔 ≥3s。

### S4. `enabled=0` 关不掉上面那条最危险的路径（总开关失效）

- **行号**：550（`if (!gEngine) return;`）、617（无 `gEnabled` 判断）、对照 471（`DKQApplyModel` 有判断）、176（配置语义）
- **问题代码**：

```objc
/* L617 */
DKQNotePlayback(self, resolution, bitrate);       /* 不看 gEnabled */
/* L550 */
if (!gEngine) return;                            /* 只看 engine */
```

- **为什么错**：文件头注释（L1–22）和 `enabled` 的读取（L176）都把 `enabled` 定义成"总开关"，但 `setManualResolution:`/`setPlayerResolution:` 只受 `engine` 控制。也就是说，用户把 `enabled=0` 之后，S3 的崩溃路径**仍然活着**；而且 `DKQNoteModel` 的整套 KVC/日志也照跑。对一个"错误 hook 就会闪退"的目标进程来说，这等于**没有热关闭手段**，出问题只能卸载 dylib。
- **最小修复**：`DKQNotePlayback` 第一行加 `if (!gEnabled) return;`，把 `gEngine` 降级成"允许切档"的二级开关；同时把 `DKQLog` 的 `if (!gLog) return;`（L196）提到 `vsnprintf`（L190–194）之前。

### S5. 模型改写：1 元素数组 + 索引语义混用 + 未校验 URL（`gRewrite` 一旦打开即高危）

- **行号**：446–456（写回）、414–444（挑档/探测）、407–410（读字段）
- **问题代码**：

```objc
id best = DKQIndex(manualModels, bestIndex);                 /* manualBitrateModels 的下标 */
@try {
    [video setValue:@[best] forKey:DKQKey("bitrateModels")];  /* 换成 1 元素数组 */
    [video setValue:@(bestIndex) forKey:DKQKey("manualGearType")];
    [video setValue:@(bestIndex) forKey:DKQKey("switchableGearsType")];
```

- **为什么错**：
  1. **索引空间混用**：`bestIndex` 是 `manualBitrateModels` 的下标，却被写进 `bitrateModels`/`switchableGearsType` 的语义里。App 之后只要出现 `[bitrateModels objectAtIndex:manualGearType]` 或拿 `manualGearType` 当枚举/位掩码用，就是 `NSRangeException` 或非法枚举 —— App 里没人 catch 这两个 → 闪退；TTVideoEngine 收到非法 resolution 枚举也可能直接断言。
  2. **数组长度被改掉**：把 `bitrateModels` 变成只有 1 个元素，而 `manualGearType`/`switchableGearsType`/当前档位索引/播放器缓存里的 count 全都还按旧长度思考 → 只要能越界读一次就炸。
  3. **`@[best]` 遇 nil 抛异常**：数组在"挑档"和"再取一次"之间被 App 改动 → `best == nil` → `+[NSArray arrayWithObjects:count:]` 抛 `NSInvalidArgumentException`。当前被 L448 的 `@try` 吃掉（不会崩，但会打出一条"写回最高档异常"，而且此时模型可能已经被改了一半）。
  4. **没校验目标档有没有可用地址**：若挑中的 manual model 的 `playAddr.originURLList` 为空，播放器拿到"无 URL 的档位" → 黑屏/播放失败/引擎空指针。
  5. **KVO 副作用**：这三个 `setValue:forKey:` 会走 `NSKVONotifying_AWEAwemeModel` 的 notifying setter（见下文"Q2 专项"）→ 观察者（播放器、ABR、埋点、预加载）在**同步**回调里被叫醒 → 与引擎状态机竞争；观察者若顺手改模型/重设 model，就重入到 `setModel:` → `DKQNoteModel` → 又改一次（全链路无重入保护）→ 递归/风暴。
  6. **破坏共享模型**：改的是抖音 feed 里共享的 `AWEAwemeModel`，改动不可逆 —— 滑走再滑回、或模型来自预加载/持久化缓存时，读到的都是被改坏的模型（画质选择、埋点、甚至风控指纹都跟着歪）。
- **最小修复**：**不要写 `bitrateModels`**。退一步的最小改法（如果一定要保留改写能力）：① 保持数组**长度与索引语义完全不变**（只把目标档的内容搬到"当前档位"那一个位置上，`manualGearType` 仍指向原位置）；② 写前校验 `best != nil && DKQCount(best.playAddr.originURLList) > 0 && bestIndex < DKQCount(bitrateModels)`；③ 在 `setModel:` 的 **original 之前**、且仅在**主线程**做；④ 用 `class_getInstanceVariable` + `object_setIvar` 直写 ivar 绕开 KVO（本文件 L365 的 `DKQDumpIvars` 正好能 dump 出 ivar 名与 encoding 用来核对）；⑤ 加 `static _Atomic int gRewriting` 重入保护。**但更推荐直接删掉这段，改走文末路线。**

### S6. `gKey*` 是 autorelease 字符串，MRC 下存进全局 → 悬垂指针

- **行号**：148–149（全局声明）、268–273（`DKQKey`）、695–704（赋值）
- **问题代码**：

```objc
static id gKeyVideo, gKeyBitrateModels, gKeyPlayAddr, gKeyOriginURLList;   /* L148 */
...
gKeyVideo = DKQKey("video");      /* L696：+stringWithUTF8String: 返回 autoreleased */
```

- **为什么错**：`+stringWithUTF8String:` 返回 autorelease 对象，本工程是 `-fno-objc-arc`，`DKQKey`（L268–273）**没有 retain**，却被塞进静态全局并被任意线程的 hook 长期使用（`valueForKey:` / `setValue:forKey:`）。现在"没炸"只是因为 `DKQInstallHooks` 跑在裸 pthread（`DKQWorker`，无 `@autoreleasepool`）里，autorelease 对象没人 drain → **泄漏但存活**。一旦有人给 worker 加个 pool、或改成在 App 的线程上首次装 hook（哪怕只是重试路径落到主线程），pool drain 之后这些 NSString 就被释放 → 后续 `valueForKey:gKeyVideo` 拿着野指针当 key → 崩，或抛 `NSInvalidArgumentException`。这是典型的"今天侥幸、明天必炸"。
- **最小修复**：用永不释放的字符串。最省事是字面量（ObjC 字符串字面量常驻）：

```objc
gKeyVideo = @"video";  gKeyBitrateModels = @"bitrateModels";  /* … */
```
   （若坚持走 `DKQKey`，则必须 `gKeyVideo = [DKQKey("video") retain];`，并在 MRC 下统一约定"全局 id 必须 retain"。）

### S7. `DKQDumpIvars` 的静态数组无锁 —— 竞态下越界写

- **行号**：365–383（重点 368–373）
- **问题代码**：

```objc
static Class dumpedClasses[16];
static int dumpedCount;
for (int i = 0; i < dumpedCount; i++) { if (dumpedClasses[i] == cls) return; }
if (dumpedCount < 16) dumpedClasses[dumpedCount++] = cls;    /* L373 */
```

- **为什么错**：该函数被 `DKQNoteModel` 调用，而 `DKQNoteModel` 会从主线程（`setModel:`）和引擎回调线程（同一条 hook 链）同时进入。`dumpedCount` 的"读—判—写"没有任何同步：两个线程同时看到 `15`，一个写 `[15]` 并置 `count=16`，另一个写 **`[16]`——数组越界写**（`static Class[16]` 之后通常紧邻 `dumpedCount`，会把它写成一个指针值），紧接着 L370 用这个巨大的 `dumpedCount` 越界读静态内存 → 野指针比较 → 直接崩，而且是"内存破坏型"闪退，最难定位。概率低，但代价是进程。
- **最小修复**：一把静态锁包住这 10 行（`static pthread_mutex_t gDumpLock = PTHREAD_MUTEX_INITIALIZER;` 或 `os_unfair_lock`）。顺带把 L541 的 `static double lastLog`、L434 的 `static int dumpedBS` 一起保护（这两处无锁目前只是"可能多打一行日志"，属轻微）。

---

## 中等（行为错误）

### M1. hook 顺序反了：`original` 先跑，改写后跑 → 改写对当前播放无效

- **行号**：626–636（`DKQHookSetModelP/M`）、638–642（`DKQHookUpdateModelM`）、644–655（`DKQHookPlay`）
- **问题代码**：

```objc
if (gOrigModelP) ((void (*)(id, SEL, id))gOrigModelP)(self, _cmd, model);
DKQNoteModel(model, "Play.setModel");
DKQApplyModel(model, "Play.setModel");
```

- **为什么错**：`setModel:` 的 original 已经把 model 交给播放器/引擎（很可能已经 snapshot 了 URL 列表、建好 ABR、开始拉流）。之后我们再改 `bitrateModels`/`originURLList`，对这次播放**基本无效**；如果引擎保留的是 model 指针并异步再读，就会读到"与它已经做出的决定不一致"的数据 → 行为不可预测。另外同一个 model 会经过 `setModel:`/`updateWithPlayerModel:`/`play` 三个入口各改写一次 → 3 倍 KVO 风暴。
- **最小修复**：改写挪到 original **之前**；`DKQHookPlay` 里的改写去掉（只留诊断）；并用"每个 model 只处理一次"的标记（`objc_setAssociatedObject` 打标，或 MRC 下比 `static id gLastModel` 指针——注意指针会被复用，不如 associated object）。

### M2. `DKQApplyModel` 把目标档的 URL 列表灌进**所有**档位 —— 档位元数据与真实流不一致

- **行号**：470–516（重点 488–507、493）
- **问题代码**：

```objc
if (gMode > 0 && targetSide > 0 && side > targetSide + 60) { skipped++; continue; }   /* L493 */
...
[address setValue:targetURLs forKey:gKeyOriginURLList];                                /* L502 */
```

- **为什么错**：每个档位的 `playAddr.originURLList` 与它自己的 `imageWidth/Height`、`bitrate`、`gearName` 是绑定的。把 1080p 的 URL 塞进 720p 的档位、而 width/height 仍写 720 → 引擎按 720 建解码器却收到 1080 的流（尺寸/解码不匹配），ABR 与埋点也会因为"以为在低档"而反复切；抖音的埋点/风控看到 gear 与真实流不一致。更严重的是 `gMode == 0`（auto）时会**连最高档一起改**（L493 的跳过条件要求 `gMode > 0`），把"没有指定目标"变成"所有档位都是同一路流"。而且这是在**共享的 feed 模型**上做不可逆修改（同 S5⑥）。
- **最小修复**：不改 `originURLList`。真要"固定档位"，走文末路线；若必须操作数组，最多做"**同批对象重排**"（保持每个元素自身的属性自洽、长度不变），绝不混填 URL。

### M3. 中文档位名下 `DKQParseShortSide` 恒为 0 → 目标档选择静默退化

- **行号**：303–319（解析）、321–331（取值）、333–362（挑档）
- **问题代码**：

```objc
for (int i = 0; i < 8 && name[i]; i++) {
    if (c >= '0' && c <= '9') { value = value * 10 + (c - '0'); seen = 1; }
    else if (seen) break;
    else if (c != ' ' && c != '_') break;      /* L314：遇到 '高'/'超'/'标' 直接 return 0 */
}
```

- **为什么错**：抖音档位名多为 `高清 1080P`、`超清`、`标清 720P`，首字符是汉字 → 立刻 break → 返回 0（UTF-8 多字节前缀一律失败，且只扫前 8 字节）。于是 `DKQGearShortSide` 完全依赖 `playAddr.imageWidth/Height`；这两个字段在部分 model 上不存在 → 所有档 `side == 0` → `DKQPickTarget` 在 `gMode > 0` 时所有候选的 `diff` 相等 → **退化成"第一个 / 码率最大者"**，用户配 2160 实际选到哪个档是随机的。
- **最小修复**：全串扫描第一段"后面跟着 `p/P` 或 `k/K`"的数字（或 `rangeOfString:` + `NSRegularExpressionSearch` 抓 `\d{3,4}`）；并且**当 `side == 0` 时不要参与比较**——打一条警告并放弃改写，比"静默选错档"安全。

### M4. 两套切档 API 在同一回调里混用，语义互相打架

- **行号**：574–587（优先 `setManualResolution:`）、595–610（优先 `setPlayerResolution:`）
- **为什么错**：`manual` 通常意味着"关闭自动码率、锁死手选档"，`setPlayerResolution:` 走的是另一条（自动/引擎层）路径。同一回调里可能先 manual 到 `switchMax`、再 player 到 `maximum`，把抖音自己的"自动/手动"状态机弄成互相矛盾的状态（本意是选最高，实际可能被第二条请求回退到自动）。
- **最小修复**：二选一并写进配置说明；同一时刻只允许一条路径，另一条在日志里标记"跳过"。

### M5. `DKQInt`/`DKQCount` 对非预期类型一律静默返回 0

- **行号**：232–239（`DKQInt`）、241–248（`DKQCount`）、250–257（`DKQIndex`）
- **为什么错**：`DKQCount` 只认 `NSArray`，`DKQInt` 只认 `respondsToSelector:@selector(longLongValue)`。如果 `supportedResolutionTypes` 是 `NSSet`/位掩码、`switchableGears` 是字典/`NSOrderedSet`、或元素是自定义 model 而不是 NSNumber，全部退化为 0/空 —— 于是 `switchMax = 0`、`maximum = 0`，逻辑**静默不生效**，而日志里看不出任何原因（这正是"诊断型 tweak"最不该有的行为）。
- **最小修复**：给 `NSSet`/`NSDictionary`/元素类补分支，并在日志里用 `DKQClass(value)` 打印实际类名，遇到不认识就把整条链路标记为 "unsupported" 并**不做任何 switch**。

### M6. `debug` / `gears` 指向 autorelease 缓冲、跨语句使用，且使用点在 `@try` 之外

- **行号**：526–547（重点 530–537、545）
- **问题代码**：

```objc
@try {
    if ([vc respondsToSelector:@selector(getDebugVideoPlayQualityStr)]) {
        const char *text = [[vc getDebugVideoPlayQualityStr] UTF8String];   /* L531：缓冲属于临时 NSString */
        if (text) debug = text;
    }
    ... /* 中间又调 getBitrateGearNameSet、+[NSDate timeIntervalSinceReferenceDate] 等 */
} @catch (id exception) { }
...
DKQLog("... debug=%s gears=%s%s", ..., debug, gears, ...);                  /* L545：@try 之外 */
```

- **为什么错**：`UTF8String` 返回的缓冲只在那个 NSString 存活期间有效。中间还夹了 `getBitrateGearNameSet`、`+[NSDate timeIntervalSinceReferenceDate]`、`[vc currentResolution]` 等调用（抖音的日志封装里常自带 `@autoreleasepool`），一旦池被 drain，`debug`/`gears` 就是悬垂指针，L545 用 `%s` 读已释放内存 → 崩或乱码；而且这一行在 `@try` 之外。
- **最小修复**：拿到就立刻 `snprintf` 进栈上 buffer（`char debug[192];` / `char gears[192];`），并把 526–548 整体放进一个 `@try`。

### M7. `@try/@catch` 的 4 个具体缺口（含"异常安全≠KVO 安全"）

- **行号**：199–204、448–456、501–506、527–539、559–564、576–586、595–610、646–650
- **问题**：
  1. **在 `@try` 里做 KVO 写**（L449–451）：App 的 setter 若在 `willChangeValueForKey:` 之后抛异常，`didChange` 就永远不发 → KVO 观察状态失衡，之后的观察者回调/dealloc 阶段崩（"observeValueForKeyPath 收到已释放对象"）。异常被 catch 不等于状态安全。
  2. **`@catch (id exception)` 吞掉一切**：把 App 用异常做的控制流（`NSRangeException` 转档、assert 风格异常）也吞了，流程不一致 → 比直接崩更难查；写路径（L449–451、L502）被吞后还会留下"半改"的模型。
  3. **`DKQDesc` 的返回值不可外传**：L286–293 返回 `[[object description] UTF8String]`，指向 autorelease 缓冲。本文件都在同一条语句里用（`DKQLog(...DKQDesc(...) ...)`），**当前是安全的**；但任何"先存起来再用"就是悬垂。异常对象本身在 MRC 下也只在 catch 块内有效——本文件（L454、L505、L585）用法正确。
  4. **编译期被 `-Wno-everything` 关掉了最后一道检查**（Makefile L6）：签名不匹配、格式串错误、隐式声明全告警消失。`-fobjc-exceptions` 确实开了 ✔，但"能编译"完全不等于"ABI 对"。
- **最小修复**：写路径改成 ivar 直写或干脆不写（绕 KVO）；`@catch` 里用 `[exception name]/[exception reason]` 记录（MRC 下同样只限块内），**不做后续写操作**；把 `-Wno-everything` 收窄成具体项（至少保留 `-Wformat -Wobjc-method-access -Wundeclared-selector`）。

### M8. 所有 hook 函数签名零校验（返回类型/参数宽度/struct 返回）

- **行号**：614–676（全部 hook）、678–692（`DKQHookOwn`，完全可以在这校验却没做）
- **问题代码**（示例）：

```objc
static void DKQHookPlay(id self, SEL _cmd) {
    if (gOrigPlay) ((void (*)(id, SEL))gOrigPlay)(self, _cmd);
    ... [self valueForKey:DKQKey("model")] ...          /* 返回值寄存器 w0 已被 clobber */
}
```

- **为什么错**：
  - **ARM64e 本身不是问题**：`method_setImplementation` 的返回值是合法 IMP（按 function pointer key 签名），转成别的 C 函数指针类型调用不会 PAC 失败 —— 网上"arm64e 必须走 trampoline"的说法指的是 **struct 返回 ABI**，不是 PAC。真正的风险是 **ABI**：
  - **返回值**：hook 声明 `void` 而真实方法返回 `BOOL/NSInteger/id` 时，caller 读的是 x0 的残留值。`DKQHookPlay` 调完 original 又执行了一堆 KVC/日志，x0 早被覆盖 → App 读到随机布尔（"play 返回 NO 但其实播了"），行为错乱；struct 返回值更糟（需要把调用方传进来的 x8 隐藏指针原样转发）。反过来，声明 `id` 接一个返回 `NSData`/struct 的方法同样错。
  - **参数宽度**：`videoBitrateDidChange:resolution:bitrate:` 的第 2/3 个参数若实际是 `int`/`TTVideoEngineResolutionType`（4 字节）或 `float`，hook 按 `unsigned long long`/`long long` 收下，**高 32 位是垃圾**，再原样转发给 original → 引擎收到非法 resolution。`_bitrateRawDataWithVideoModel:` 的返回类型也完全靠猜（`DKQHookRaw` 假定 `id`）。
  - `-Wno-everything` 让编译器一句都不提醒，所以这类错误只会在设备上以闪退的形式出现。
- **最小修复**：装 hook 前把 encoding 打出来并校验，不认识的**不装**：

```objc
const char *enc = method_getTypeEncoding(m);              /* 例：v32@0:8@16Q24q32 */
DKQLog("SIG %s.%s %s orig=%p", class_getName(cls), selector, enc, old);
if (enc[0] != 'v') { DKQLog("跳过：返回类型非 void"); return; }   /* 按选择器逐个写规则 */
```
   通用规则：**hook 的返回类型必须与真实返回类型逐字节一致**（void→void、BOOL→BOOL 并 `return` 原值、struct→struct 并原样返回），参数只允许"同宽整数"与"同为对象指针"的替换。

### M9. `DKQHookPlay` 大概率根本装不上（死代码）+ 诊断不可见

- **行号**：741–742、644–655
- **为什么错**：`play` 在 VC 家族里通常定义在基类/基类 category 上，`DKQHookOwn`（只扫 own method list）找不到 → `gOrigPlay` 永远 NULL → 重试循环每 500ms 做一次 `class_copyMethodList` 空转，而 L651–654 的改写逻辑是死代码。同理 `setModel:` 在 `AWEPlayVideoViewController` 上、`setTTVideoEngineResolutionType:` 等也可能不存在，且这些都**没有** S2 那种兜底（这是对的，但结果是静默失效）。
- **最小修复**：把"每个选择器的命中结果"（装了/没装/装到哪个类/encoding/orig）在启动后汇总打一条日志，一次性看清；同时把 permanently-not-found 的选择器标记 `done`，别无限重扫。

### M10. 500ms 永久 install 循环 + 每次重读配置文件

- **行号**：764–768（循环）、152–186（每次 fopen）、766
- **为什么错**：① 全部装好后仍在跑；对"永远不存在"的选择器每 500ms 一次 `class_copyMethodList` → malloc/free 抖动 + 争用运行时锁；② 每 500ms `fopen` 一次沙盒 Documents 里的配置文件（长期 IO/耗电，且与 App 自己的沙盒写可能互相干扰）；③ `gEnabled/gEngine/gMode` 被这个线程无锁改写、主线程随时读——对齐 int 不会撕裂，但没有内存序保证，更重要的是 `enabled` 语义本身就不完整（S4）。
- **最小修复**：所有选择器都有结论后退出循环；配置改成"5s 一次 + 只有 mtime/大小变化才重读"，或用一个小状态机代替轮询。

### M11. 诊断块在 `gRewrite=0` 时也全速跑 —— 每次 `setModel:` 十几次 KVC + 4 次文件写

- **行号**：414–444（诊断）、423–428（每档 4 次 KVC + 4 次 description）、406–410（每次新建 4 个 key）、189–219（每条日志 fopen/fprintf/fclose ×2）
- **为什么错**：`gRewrite=0` 时 L414–444 仍然执行：每档做 `class`/`gearName`/`width`/`height`/`isH265` 的 KVC+description，再 `DKQLog` 若干行（每行 2 次 `fopen`）。主线程上跑一遍就是十几毫秒级抖动 —— 而这本身会改变时序，让本来就脆的播放器更容易出问题（诊断把被测对象搞坏，是 tweak 的经典自伤）。
- **最小修复**：L414–444 整体塞进 `if (gVerbose || gRewrite)`；把 `bitrateModels_origin`/`bitrateRawData`/`manualBitrateModels`/`switchableGears`/`manualGearType`/`width`/`height`/`isH265`/`gearName` 全部预建并 retain（见 S6）；日志按 model 去重（每个 model 只打一次），且只在 `gLog` 打开时构造参数（把 `if (!gLog) return;` 提到最前）。

### M12. 缺 `@autoreleasepool` —— 长期运行的内存增长

- **行号**：747–770（`DKQWorker` 裸 pthread）、189–220（`DKQLog` 每次都 `NSDate date` + `description`）
- **为什么错**：裸 pthread 上没有 autorelease pool，`DKQLog` 里 `+[NSDate date]`、`[date description]`，以及引擎线程上 hook 里产生的 autorelease 对象都会 "autoreleased with no pool in place - just leaking"。频率受日志节流限制，但长时间运行是**无界增长** → 后台被 OOM kill。
- **最小修复**：`DKQWorker` 的循环体加 `@autoreleasepool { ... }`；`DKQLog` 内部也包一层 `@autoreleasepool`；给 hook 加"日志节流 + 只在调试构建打开"。

### M13. 轻量附加：`-Wno-everything` 掩盖了 no-SDK 分支里的真实问题

- **行号**：43–116（`!DKQ_SDK_BUILD` 分支）、268–273、422
- **为什么错**：该分支把 `BOOL` 定义成 `signed char`（arm64/iOS 上 SDK 的 `BOOL` 是 `bool`）、把 `objc_msgSend` 声明成 `void(void)`，而 L449–451 用的 `@[...]`/`@(x)` 字面量需要 `+[NSArray arrayWithObjects:count:]`、`+[NSNumber numberWith…]` 的声明 —— 没声明就是隐式声明 + ABI 靠运气，且被 `-Wno-everything` 完全静音。本项目实际走 SDK 分支（Theos 找得到 Foundation），所以现在没事，但这套"自声明 Foundation"是**只能看不能改**的地雷：任何人把 `-Wno-everything` 收窄、或换到无 SDK 构建，就会炸出一堆错误/错误 ABI。
- **最小修复**：要么删掉 no-SDK 分支（本项目用不到），要么在文件头加 `#if !__has_include(<Foundation/Foundation.h>) #error "only SDK builds supported" #endif`。

---

## 轻微

- **L189–196**：`DKQLog` 先 `vsnprintf`（L193）再判断 `if (!gLog) return`（L196），关日志时白算一遍格式化；把判断提到最前。
- **L197–219**：同一条日志同时写 Documents 和 tmp 两份 → 双倍 IO；建议只保留一份（或 tmp 只写启动标记）。
- **L406–410**：`DKQKey("bitrateModels_origin")` 等每次调用都新建 NSString（每档、每次 setModel）；key 应全部预建并 `retain`（与 S6 一并修）。
- **L547**：`gVerbose ? "" : ""` 两个分支取值相同 —— 死代码；`gVerbose`（L137/L179）实际上从未参与任何逻辑，配置里写 `verbose=1` 无效，容易误导诊断。
- **L135**：`gRewrite` 硬编码 0 且 `DKQLoadConfig`（L176–183）不解析 `rewrite=` 键，文件头注释（L1–22）也没提它 → 想打开改写必须重编译。建议显式加 `rewrite=` 配置项（并在注释里写清风险），或者干脆删掉这条路径。
- **L128**：`getBitrateGearNameSet` 声明为 `- (id)` 却当字符串用（`UTF8String`）。如果真实返回 `NSSet`/`NSArray`，`@try` 会吞掉异常并显示 `gears=(no-sel)`，诊断信息**看起来像方法不存在**，误导排查；改成先判 `isKindOfClass:NSString` 再取 UTF8。
- **L339 / L419 / L488 / L554 / L567**：魔数上限（64/16/8）数组更长时静默截断；定义为常量并在截断时打一条日志。
- **L365–383**：每类 dump 一次最多 80 个 ivar（一次几 KB），日志追加不轮转，长期占空间；建议 dump 只在 `verbose=1` 且限制条数，或每次启动截断日志（`"w"` 模式写第一次）。
- **L772–798**：constructor 里就 `dlsym` Foundation 并写文件。`DKQStart` 在 dylib load 期执行，此时 Foundation 未必完全就绪；`NSHomeDirectory` 拿不到时 `gConfPath/gLogPath` 静默为空，功能"看起来装了但没反应"。建议把路径解析挪到 `DKQWorker`（300ms 后），并把"配置路径/日志路径解析失败"打一条显式日志。
- **L658–659**：`DKQDesc(result)` 若返回的是 `NSData`，`description` 会把内容截断打印出来 —— 日志爆量；只打 `class + length` 即可。
- **L118**：`DKQ_RTLD_DEFAULT ((void *)-2)` 取值正确（`RTLD_DEFAULT`），无需改；仅提示 `dlsym` 依赖符号导出，已有 nil 兜底 ✔。

---

## Q2 专项：KVO 子类（`NSKVONotifying_AWEAwemeModel`）与重复包装

**当前代码为什么不会重复包装**：全部装点都用 `objc_getClass("AWEPlayVideoViewController")` / `objc_getClass("AWEDPlayerViewController_Merge")`（L706–707）取**静态类**，从不使用 `object_getClass`。KVO 的 notifying 子类是给**模型的被观察 setter** 生成的；它的 `setBitrateModels:` 只做 `willChange → [super setBitrateModels:] → didChange`，而 `super` 会沿类族找到我们 hook 的那个 IMP，**所以 hook 依然生效且只包一层**。这条不变量必须在代码里写死注释：

> 永远只 hook `objc_getClass(...)` 返回的静态类；永不 hook `object_getClass(self)` / `NSKVONotifying_*`。

**一旦违反会怎样**（这是"未来最容易踩的一脚"）：`NSKVONotifying_*` 的 setter 是它**自己**的方法，`DKQHookOwn` 会认为是 "own method" 并装上 → `gOrig` 只能存一个值，之后要么覆盖、要么在不同子类间串链，直接退化为 S1（丢调用）或 S2.3（自递归）。另外 `_Merge` 这种运行时生成/合并的类，如果 App 在运行期重建类，我们的 hook 会被静默架空（`gOrig` 已非 NULL → 永不重装）。

**当前真正的 KVO 风险在"写"不在"hook"**：L449–451、L502 的 `setValue:forKey:` 会走 notifying setter → 观察者（播放器/ABR/埋点/预加载）**同步**被叫醒 → 在任意线程改播放器状态、或再触发 `setModel:` → 重入（全链路零重入保护）→ 递归/状态机错乱；观察者若去动 UI，就是非主线程 UI → 崩。规避方式只有两种：**不写**，或用 `object_setIvar` 直写绕开 KVO（但见 M7①：绕开 KVO 也意味着 App 的派生状态不会更新，所以只在确认无害的字段上用）。

---

## 如果要实现"强制最高画质"：建议的 1~2 条安全路线

### 路线一（首选）：只读探测 + 官方切档 API + 主线程单次请求 + 用回调确认

1. **零写入**：不碰 `bitrateModels`、不碰 `originURLList`、不写 `manualGearType/switchableGearsType`，`gRewrite` 永远 0。
2. **触发点**：只在 `setModel:` / `updateWithPlayerModel:` 的 original **之后**（model 已就绪）置一个原子标记，**不** hook `play`。
3. **动作**：`dispatch_async(main)` + `dispatch_after(200~500ms)`（让引擎完成 init）后执行一次：
   - `pthread_main_np()` 校验；
   - 读 `supportedResolutionTypes`（和/或 `switchableGears`），先**验证值域**：候选值必须 `∈ supportedResolutionTypes`；`0`（Auto）显式跳过；`gMode` 只作为"目标短边 ≥ mode 的档位里取最大"的过滤器（复用现有 `DKQGearShortSide`，但先修 M3）；
   - `[vc setPlayerResolution:max completion:^(BOOL ok){ ... }]`，**completion 绝不为 nil**（MRC 下 block 字面量在栈上，需 `copy` 后传并注意 release）；
   - `static _Atomic int` + `objc_setAssociatedObject` 双保险，保证每个 VC/每个 model 只请求一次；失败最多重试 2 次、间隔 ≥3s。
4. **确认**：用 `videoBitrateDidChange:` 交回来的 `resolution` 值（**不是** `currentResolution`）判断"已生效"，生效即彻底停止一切请求 —— 从根上消灭 S3 的请求风暴与重入。
5. **重入保护**：每个 hook body 首尾 `static __thread int gInHook;`；hook 内**永不**同步调用播放器 `set*` API。

> 为什么最安全：抖音自己的切档路径已经处理好了"何时能切、切完谁回调、怎么重配解码器、completion 怎么调"，我们只提供一个"想要的档位"。注入面只有一个参数。

### 路线二（路线一被抖音覆盖/回退时的备选）：拦截 App 自己的切档入参

- 复用已有的 `setPlayerResolution:completion:` / `setManualResolution:completion:` 钩子（L663–671 现在只记日志），在 **original 之前**把 `value` 抬到 `max`，其余原样转发（`completion` 原样透传，不新建 block）：

```objc
if (gEnabled && DKQIsSupported(vc, value) && value < gMaxRes) value = gMaxRes;  /* 每 VC 只抬一次 */
((void (*)(id, SEL, unsigned long long, id))gOrigSetPR)(self, _cmd, value, completion);
```

- 优点：零模型写、零 KVO、零新增时序、不需要新线程。
- 缺点：只能"抬高 App 自己发起的切档"；纯自动 ABR 场景下 App 可能从不调用 → 此时回退路线一。
- 必做防护：`value` 必须在 `supportedResolutionTypes` 内（否则非法枚举可能直接让 TTVideoEngine 断言）；`0`(Auto) 显式跳过；"每 VC 只抬一次"的闩锁，避免把用户主动选的低画质也强行改回最高。

### 明确不要做的三件事（就是这版代码里的做法）

| 做法 | 位置 | 为什么不行 |
|---|---|---|
| 把 `bitrateModels` 换成 `@[best]` | L449 | 单元素数组 + 索引空间混用 + KVO 风暴 + 破坏共享模型（S5） |
| 把目标档 `originURLList` 灌进所有档 | L502 | 档位元数据与真实流不一致，解码器/ABR/埋点全乱（M2） |
| KVC 写 `manualGearType` / `switchableGearsType` | L450–451 | 值域未知、触发 KVO 与 App 状态机（S5⑤/⑥） |

若确需绕 KVO 直写，用 `class_getInstanceVariable` + `object_setIvar`（本文件 L365 的 `DKQDumpIvars` 正好能 dump 出 ivar 名与 encoding 用于核对字段名/类型），且只在确认"这几个 ivar 就是抖音自己写的那几个、且没有派生状态依赖它们"之后再动手。

### 落地顺序（建议）

1. **先修 S4**（让 `enabled=0` 真的全关）—— 这是出问题时的唯一救命开关，必须最先修。
2. `enabled=0 engine=0 gRewrite=0` 只跑诊断，确认每个选择器"装到了哪个类 / encoding 是什么 / orig 是什么"（M8、M9、S1、S2 的配套日志）。
3. 只开路线二，观察 30 分钟闪退率与日志；稳定后再开路线一。
4. 任何一步出现闪退，立刻回到 `enabled=0`（此时它必须真的什么都不做）。

/*
 * DYGEARQ — 抖音 iOS 画质强制（独立 dylib，无 UI，文件配置）
 *
 * 配置文件：<App沙盒>/Documents/DYGEARQ.conf
 *   enabled=1        总开关（关掉时引擎切档整段不执行）
 *   mode=auto        auto / 2160 / 1440 / 1080 / 720 / 540
 *   engine=0         1=同时调用播放器 setPlayerResolution:
 *   log=1            1=写日志
 *   verbose=0        1=每次码率回调都记录
 *
 * 日志：<App沙盒>/Documents/DYGEARQ.log
 *
 * 挂点（全部只 hook 类自己实现的方法，继承实现一律不装，绝不改父类 Method）：
 *   AWEPlayVideoViewController:
 *     videoBitrateDidChange:resolution:bitrate:   实际码率/档位
 *     setModel: / _bitrateRawDataWithVideoModel:  模型与原始码流
 *     setPlayerResolution:completion: 等           观察抖音自己的切档调用
 *   AWEDPlayerViewController_Merge:
 *     setModel: / updateWithPlayerModel: / play   码率诊断入口（只读，不写模型）
 *
 * 本轮加固（见各处"// "注释）：
 *   1) DKQLog 带 printf 格式属性 + 构建开 -Wformat，格式串错误在编译期暴露；
 *   2) DKQDesc 只对 NSString/NSNumber 做 description，其它对象只打类名；
 *   3) 分辨率/档位走 DKQUInt（无符号）+ 下发前白名单校验；
 *   4) 切档 completion 不再传 nil，改用无操作 block；
 *   5) 全局 key 用 +1 常驻对象，worker/hook 加 @autoreleasepool 也不会悬垂；
 *   6) hook 先取原实现并发布 gOrig，再 method_setImplementation；
 *   7) 继承实现跳过并记录；已包装过的实现不重复包装；
 *   8) 引擎切档受 enabled 总开关控制；每个播放器实例只请求一次切档；
 *   9) dumpedClasses 加锁；模型只读：不再写 bitrateModels/manualGearType/
 *      switchableGearsType/originURLList（编译产物里没有任何 KVC 写调用）。
 *
 * 说明：用最小自声明头 + 运行时 C API，不需要 iOS SDK；所有 KVC 都包在 @try 里。
 */

#import <stdarg.h>
#include <stddef.h>

#if __has_include(<Foundation/Foundation.h>)
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>
#define DKQ_SDK_BUILD 1
#else
#define DKQ_SDK_BUILD 0
#endif

/* ---------------- 运行时与最小 Foundation 声明（无 SDK 时） ---------------- */
#if !DKQ_SDK_BUILD
typedef signed char BOOL;
#ifndef nil
#define nil ((id)0)
#endif
typedef struct objc_method *Method;
typedef struct objc_ivar *Ivar;
typedef void *IMP;
/* 无 SDK 分支可独立编译用的占位声明（本工程实际走 SDK 分支，用系统 <pthread.h>）：
   Darwin 上 pthread_t 是 8 字节指针，pthread_mutex_t 是 64 字节不透明结构。 */
typedef void *pthread_t;
typedef struct { long dkq_sig; char dkq_opaque[56]; } pthread_mutex_t;
#define PTHREAD_MUTEX_INITIALIZER { 0x32AAABA7L, { 0 } }

extern Class objc_getClass(const char *name);
extern SEL sel_registerName(const char *name);
extern Class object_getClass(id object);
extern const char *class_getName(Class cls);
extern Class class_getSuperclass(Class cls);
extern BOOL class_isMetaClass(Class cls);
extern Method class_getInstanceMethod(Class cls, SEL name);
extern Method *class_copyMethodList(Class cls, unsigned int *outCount);
extern SEL method_getName(Method m);
extern IMP method_getImplementation(Method m);
extern const char *method_getTypeEncoding(Method m);
extern const char *sel_getName(SEL s);
extern IMP method_setImplementation(Method m, IMP imp);
extern Ivar *class_copyIvarList(Class cls, unsigned int *outCount);
extern const char *ivar_getName(Ivar v);
extern const char *ivar_getTypeEncoding(Ivar v);
extern void free(void *ptr);
extern void objc_msgSend(void);
extern void *dlsym(void *handle, const char *symbol);

extern int snprintf(char *str, unsigned long size, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));
extern int vsnprintf(char *str, unsigned long size, const char *fmt, va_list ap)
    __attribute__((format(printf, 3, 0)));
extern int fprintf(void *fp, const char *fmt, ...)
    __attribute__((format(printf, 2, 3)));
extern int strcmp(const char *a, const char *b);
extern int strncmp(const char *a, const char *b, unsigned long n);
extern unsigned long strlen(const char *s);
extern int atoi(const char *s);
extern char *getenv(const char *name);
extern void *fopen(const char *path, const char *mode);
extern int fclose(void *fp);
extern char *fgets(char *buf, int size, void *fp);
extern int pthread_create(pthread_t *thread, const void *attr, void *(*start)(void *), void *arg);
extern int pthread_mutex_lock(pthread_mutex_t *mutex);
extern int pthread_mutex_unlock(pthread_mutex_t *mutex);
extern unsigned int sleep(unsigned int seconds);
extern int usleep(unsigned int usec);

__attribute__((objc_root_class))
@interface NSObject
+ (instancetype)alloc;
- (instancetype)init;
- (id)valueForKey:(id)key;
- (BOOL)isKindOfClass:(Class)cls;
- (BOOL)respondsToSelector:(SEL)sel;
- (id)description;
@end

@interface NSString : NSObject
+ (instancetype)stringWithUTF8String:(const char *)s;
- (instancetype)initWithUTF8String:(const char *)s;
- (const char *)UTF8String;
@end

@interface NSArray : NSObject
- (unsigned long)count;
- (id)objectAtIndex:(unsigned long)index;
@end

@interface NSData : NSObject
- (unsigned long)length;
@end

@interface NSNumber : NSObject
- (long long)longLongValue;
- (unsigned long long)unsignedLongLongValue;
@end

@interface NSDate : NSObject
+ (instancetype)date;
+ (double)timeIntervalSinceReferenceDate;
@end

#endif /* !DKQ_SDK_BUILD */

#define DKQ_RTLD_DEFAULT ((void *)-2)

/* 可能不存在的播放器方法：一律先 respondsToSelector 再调（签名保持不变） */
@interface NSObject (DKQPlayer)
- (id)supportedResolutionTypes;
- (unsigned long long)currentResolution;
- (void)setPlayerResolution:(unsigned long long)resolution completion:(id)completion;
- (void)setManualResolution:(unsigned long long)resolution completion:(id)completion;
- (void)setTTVideoEngineResolutionType:(unsigned long long)type;
- (id)getDebugVideoPlayQualityStr;
- (id)getBitrateGearNameSet;
@end

/* ---------------- 全局状态 ---------------- */
static int gInited;
static int gEnabled = 1;
static int gEngine = 0;   /* v21：默认关闭引擎层切档（getter 已保证画质；conf 里 engine=1 可开） */
static int gRewrite = 0;   /* 0 = 只诊断；本版已删除全部写回路径，此开关仅在启动日志里自证为 0 */
static int gRewriteModels = 1;   /* v16：getter 接管（只读，不写模型） */
static int gVerboseLog = 0;      /* v18：0=只留关键日志；1=完整诊断 */

/* v22: remember last pick so the bitrate callback can verify actual playback */
static long long gPickRate = 0, gPickW = 0, gPickH = 0;
static char gPickGear[80] = "";
static int gPickSeq = 0, gVerifiedSeq = -1;
/* 目标分辨率上限（短边像素）。0 = 不限制，始终取梯子里最高档。
   想锁定 1080p 就改成 1080，锁定 1440p 就改成 1440；编译期生效。 */
static long long gTargetHeight = 0;   /* 允许被 DYGEARQ.conf 的 target_height 覆盖 */
static int gLog = 1;
static int gVerbose;
static int gMode;                  /* 0=auto，否则为目标短边像素 */
static char gConfPath[512];
static char gLogPath[512];
static char gTmpLogPath[512];

static IMP gOrigBitrateP, gOrigBitrateM, gOrigRaw;
static IMP gOrigModelP, gOrigModelM, gOrigModelM2, gOrigPlay;
static IMP gOrigSetPR, gOrigSetMR, gOrigSetTT;

/* P0-5：全局 key 一律是 +1 常驻对象（见 DKQKeyRetained），否则自动释放池 drain 后即悬垂 */
static id gKeyVideo, gKeyBitrateModels, gKeyPlayAddr, gKeyOriginURLList;
static id gKeyImageWidth, gKeyImageHeight, gKeyGearName, gKeyBitrate;
static id gKeyBitrateModelsOrigin, gKeyBitrateRawData, gKeyManualBitrateModels;
static id gKeySwitchableGears, gKeyManualGearType, gKeyWidth, gKeyHeight, gKeyIsH265;
static id gKeyModel;

/* M9/S7：跨线程共享状态一律用静态互斥量保护（PTHREAD_MUTEX_INITIALIZER 无需销毁） */
static pthread_mutex_t gLogLock = PTHREAD_MUTEX_INITIALIZER;    /* 日志文件写入串行化 */
static pthread_mutex_t gDumpLock = PTHREAD_MUTEX_INITIALIZER;   /* dumpedClasses 去重表 */
static pthread_mutex_t gLatchLock = PTHREAD_MUTEX_INITIALIZER;  /* 每实例只切一次档的闩锁 */

/* "跳过继承 hook / 重复包装"只记录一次：worker 每 500ms 重试安装，不能每次刷日志 */
enum {
    DKQ_SKIP_BITRATE_P = 0,
    DKQ_SKIP_BITRATE_M,
    DKQ_SKIP_MODEL_P,
    DKQ_SKIP_MODEL_M,
    DKQ_SKIP_MODEL_M2,
    DKQ_SKIP_RAW,
    DKQ_SKIP_SET_PR,
    DKQ_SKIP_SET_MR,
    DKQ_SKIP_SET_TT,
    DKQ_SKIP_PLAY,
    DKQ_SKIP_SLOTS
};
static int gSkipLogged[DKQ_SKIP_SLOTS];
static int gRewrapLogged;         /* 检测到"已经是我们的实现"只记一次 */
static int gRawMissingLogged;     /* 原实现未就绪只记一次 */

/* P0-4：抖音的实现有可能无条件调用 completion，传 nil 就是空 block 调用 → EXC_BAD_ACCESS。
   非 ARC 下用"无捕获的全局 block"替代：它不需要 copy，也不受 autoreleasepool 影响
   （局部栈 block 只在被调用方 copy 之后才能跨作用域使用，全局 block 没有这个前提）。 */
#if defined(__has_feature)
#if __has_feature(blocks)
#define DKQ_HAVE_BLOCKS 1
static void (^gDKQNoopCompletion)(void) = ^{};
#define DKQ_NOOP_COMPLETION() ((id)gDKQNoopCompletion)
#endif
#endif
#ifndef DKQ_HAVE_BLOCKS
/* 编译环境不支持 block：保持"只记录、不主动切档"，绝不用 nil 当 completion 送进 App */
#define DKQ_HAVE_BLOCKS 0
#endif

/* ---------------- 配置 ---------------- */
static int gConfTemplateTried = 0;

/* 首次运行写一份模板：用户即使无法直接编辑，也能看到有哪些键、
   或下载下来改完再通过有写入能力的工具放回 Documents。 */
static void DKQWriteConfigTemplate(void) {
    if (!gConfPath[0] || gConfTemplateTried) return;
    gConfTemplateTried = 1;
    void *wf = fopen(gConfPath, "r");
    if (wf) { fclose(wf); return; }   /* 已存在则不覆盖 */
    wf = fopen(gConfPath, "w");
    if (!wf) return;
    fprintf(wf,
        "# DYGEARQ config (auto-generated template, edit then save)\n"
        "# 说明：本文件热加载，保存后约 0.5~1 秒生效（需先能让 App 读到它）\n"
        "# enabled: 1=开启 0=关闭（关闭后所有 getter 接管立即失效）\n"
        "enabled=1\n"
        "# target_height: 目标分辨率短边上限；0=始终最高档；可写 720/1080/1440\n"
        "target_height=0\n"
        "# verbose: 1=完整诊断日志（含每档明细），0=只留关键日志\n"
        "verbose=0\n"
        "# log: 1=写日志 0=不写\n"
        "log=1\n");
    fclose(wf);
}

static void DKQLoadConfig(void) {
    if (!gConfPath[0]) return;
    void *fp = fopen(gConfPath, "r");
    if (!fp) {
        DKQWriteConfigTemplate();
        fp = fopen(gConfPath, "r");
        if (!fp) return;
    }

    char line[512];
    while (fgets(line, sizeof(line), fp)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == '\n' || *p == '\r' || !*p) continue;

        char *eq = p;
        while (*eq && *eq != '=') eq++;
        if (!*eq) continue;
        *eq = 0;
        char *key = p;
        char *value = eq + 1;

        char *end = key + strlen(key);
        while (end > key && (end[-1] == ' ' || end[-1] == '\t')) *--end = 0;
        while (*value == ' ' || *value == '\t') value++;
        char *vEnd = value + strlen(value);
        while (vEnd > value && (vEnd[-1] == '\n' || vEnd[-1] == '\r' || vEnd[-1] == ' ')) *--vEnd = 0;

        if (!strcmp(key, "enabled")) gEnabled = atoi(value) != 0;
        else if (!strcmp(key, "engine")) gEngine = atoi(value) != 0;
        else if (!strcmp(key, "log")) gLog = atoi(value) != 0;
        else if (!strcmp(key, "verbose")) { gVerbose = atoi(value) != 0; gVerboseLog = atoi(value) != 0; }
        else if (!strcmp(key, "target_height")) {
            long long v = atoll(value);
            gTargetHeight = (v > 0 && v <= 100000) ? v : 0;
        }
        else if (!strcmp(key, "mode")) {
            if (!strcmp(value, "auto")) gMode = 0;
            else gMode = atoi(value);
        }
    }
    fclose(fp);
}

/* ---------------- 日志 ---------------- */
/* P0-1：format 属性让 clang 校验格式串；构建里 -Wformat 已重新打开（见 Makefile） */
static void DKQLog(const char *fmt, ...) __attribute__((format(__printf__, 1, 2)));
static void DKQLog(const char *fmt, ...) {
    if (!gLog) return;   /* L6：先判开关，关日志时不格式化、也不解引用任何 %s 指针 */
    if (!fmt) return;

    char body[2048];
    va_list args;
    va_start(args, fmt);
    int n = vsnprintf(body, sizeof(body), fmt, args);
    va_end(args);
    if (n < 0) return;
    if ((size_t)n >= sizeof(body)) {
        /* M8：截断必须显式标记。先为标记预留空间，再退到 UTF-8 字符边界，
           否则标记会因为没有剩余空间而永远写不进去（等于静默截断）。 */
        size_t cut = sizeof(body) - 32;
        while (cut > 0 && ((unsigned char)body[cut] & 0xC0) == 0x80) cut--;
        body[cut] = 0;
        snprintf(body + cut, sizeof(body) - cut, "…(trunc %d)", n);
    }

    char stamp[64] = "";
    @try {
        id date = [(id)objc_getClass("NSDate") date];
        const char *text = [[date description] UTF8String];
        if (text) snprintf(stamp, sizeof(stamp), "%s", text);
    } @catch (id exception) {
    }

    /* M9：stdio 会缓冲，多线程 fopen/fprintf 会让同一行被拆开交错；写入段串行化 */
    pthread_mutex_lock(&gLogLock);
    if (gLogPath[0]) {
        void *fp = fopen(gLogPath, "a");
        if (fp) {
            fprintf(fp, "%s  %s\n", stamp, body);
            fclose(fp);
        }
    }
    if (gTmpLogPath[0]) {
        void *fp = fopen(gTmpLogPath, "a");
        if (fp) {
            fprintf(fp, "%s  %s\n", stamp, body);
            fclose(fp);
        }
    }
    pthread_mutex_unlock(&gLogLock);
}

/* 只记录一次的日志（"跳过继承 hook"等重复原因不能每 500ms 刷一遍） */
static void DKQLogOnce(int *flag, const char *fmt, ...) __attribute__((format(__printf__, 2, 3)));
static void DKQLogOnce(int *flag, const char *fmt, ...) {
    if (!flag || *flag || !fmt) return;
    *flag = 1;
    char body[512];
    va_list args;
    va_start(args, fmt);
    vsnprintf(body, sizeof(body), fmt, args);
    va_end(args);
    DKQLog("%s", body);
}

/* ---------------- KVC / 取值助手（异常安全） ---------------- */
static id DKQValue(id object, id key) {
    if (!object || !key) return nil;
    @try {
        return [object valueForKey:key];
    } @catch (id exception) {
        return nil;
    }
}

static long long DKQInt(id value) {
    if (!value) return 0;
    @try {
        if ([value respondsToSelector:@selector(longLongValue)]) return [value longLongValue];
    } @catch (id exception) {
    }
    return 0;
}

/* P0-3：分辨率/档位枚举一律走无符号取值。
   有符号 longLongValue 得到负数后被强转 unsigned long long 会变成 1.8e19 的垃圾值。 */
static unsigned long long DKQUInt(id value) {
    if (!value) return 0;
    @try {
        if ([value respondsToSelector:@selector(unsignedLongLongValue)])
            return [value unsignedLongLongValue];
    } @catch (id exception) {
    }
    return 0;
}

static unsigned long DKQCount(id array) {
    if (!array) return 0;
    @try {
        if ([array isKindOfClass:(Class)objc_getClass("NSArray")]) return [(NSArray *)array count];
    } @catch (id exception) {
    }
    return 0;
}

/* P1-4（部分）：bitrateRawData 是 NSData，只有 length 没有 count；原来按数组统计恒为 0，日志误导 */
static unsigned long DKQDataLength(id value) {
    if (!value) return 0;
    @try {
        Class dataClass = (Class)objc_getClass("NSData");
        if (dataClass && [value isKindOfClass:dataClass]) return (unsigned long)[value length];
    } @catch (id exception) {
    }
    return 0;
}

static id DKQIndex(id array, unsigned long index) {
    if (!array) return nil;
    @try {
        if ([array isKindOfClass:(Class)objc_getClass("NSArray")]) return [(NSArray *)array objectAtIndex:index];
    } @catch (id exception) {
    }
    return nil;
}

static NSString *DKQText(id value) {
    if (!value) return nil;
    @try {
        if ([value isKindOfClass:(Class)objc_getClass("NSString")]) return (NSString *)value;
    } @catch (id exception) {
    }
    return nil;
}

/* 热路径用（自动释放对象，仅在同一表达式内立即使用） */
static NSString *DKQKey(const char *name) {
    Class strClass = objc_getClass("NSString");
    /* NUL 安全：NULL/空串都不构造 key，避免 initWithUTF8String: 解引用空指针 */
    if (!strClass || !name || !name[0]) return nil;
    return [strClass stringWithUTF8String:name];
}

/* P0-5：全局 key 必须 +1 常驻。+stringWithUTF8String: 返回自动释放对象，
   一旦 worker/hook 加了 @autoreleasepool，全局 key 就会变成悬垂指针（KVC 全线崩）。
   非 ARC：这里返回的是 +1 对象，故意不释放 —— 语义就是"进程级常量"。 */
static id DKQKeyRetained(const char *name) {
    if (!name || !name[0]) return nil;
    Class strClass = objc_getClass("NSString");
    if (!strClass) return nil;
    id key = [strClass alloc];
    if (!key) return nil;
    return [key initWithUTF8String:name];
}

static id DKQCallFoundation(const char *symbol) {
    void *fn = dlsym(DKQ_RTLD_DEFAULT, symbol);
    if (!fn) return nil;
    return ((id (*)(void))fn)();
}

static const char *DKQDirPath(id dir) {
    if (!dir) return NULL;
    @try {
        /* L4：返回类型被换成 NSURL 等对象时，UTF8String 就是 unrecognized selector */
        if (![dir respondsToSelector:@selector(UTF8String)]) return NULL;
        return ((const char *(*)(id, SEL))objc_msgSend)(dir, sel_registerName("UTF8String"));
    } @catch (id exception) {
        return NULL;
    }
}

static const char *DKQClass(id object);   /* 前置声明：DKQDesc 退化成类名时要用 */

/* P0-2：只对 NSString/NSNumber 走 -description（长度可控、无副作用）；
   NSData/NSDictionary/大数组等一律只打类名，避免无界 description 造成内存/CPU 尖峰与重入。
   返回值指向线程局部轮转缓冲：不在自动释放对象的内部缓冲上，非 ARC 下也不会悬垂。 */
#define DKQ_DESC_SLOTS 4
#define DKQ_DESC_LEN 192
static __thread char gDescBuf[DKQ_DESC_SLOTS][DKQ_DESC_LEN];
static __thread int gDescSlot;

static const char *DKQDesc(id object) {
    if (!object) return "(nil)";
    Class strClass = (Class)objc_getClass("NSString");
    Class numClass = (Class)objc_getClass("NSNumber");
    @try {
        int describable = (strClass && [object isKindOfClass:strClass]) ||
                          (numClass && [object isKindOfClass:numClass]);
        if (!describable) return DKQClass(object);   /* 其它对象只给类名 */
        id text = [object description];
        const char *utf8 = text ? [text UTF8String] : NULL;
        if (!utf8) return "(null)";
        /* 立刻拷进 TLS 轮转缓冲：description 的 UTF8 缓冲只属于临时对象 */
        char *slot = gDescBuf[gDescSlot];
        gDescSlot = (gDescSlot + 1) % DKQ_DESC_SLOTS;
        snprintf(slot, DKQ_DESC_LEN, "%s", utf8);
        return slot;
    } @catch (id exception) {
        return "(desc-exception)";
    }
}

/* 把数值数组打成 "(3,2)" 形式；DKQDesc 出于安全只输出类名，这里专门给 supported/switchable 用 */
static const char *DKQNumbers(id array) {
    static __thread char buffer[256];
    unsigned long count = DKQCount(array);
    size_t used = (size_t)snprintf(buffer, sizeof(buffer), "(");
    for (unsigned long i = 0; i < count && i < 12; i++) {
        int n = snprintf(buffer + used, sizeof(buffer) - used, "%s%lld",
                         i ? "," : "", DKQInt(DKQIndex(array, i)));
        if (n < 0 || (size_t)n >= sizeof(buffer) - used) { used = sizeof(buffer) - 1; break; }
        used += (size_t)n;
    }
    if (used < sizeof(buffer) - 1) snprintf(buffer + used, sizeof(buffer) - used, ")");
    return buffer;
}

static const char *DKQClass(id object) {
    if (!object) return "nil";
    Class cls = object_getClass(object);
    if (!cls) return "?";
    const char *name = class_getName(cls);
    return name ?: "?";
}

/* P0-3：切档值白名单。0（自动档）与超上限值一律不下发，
   避免把"有符号溢出后强转"的 1.8e19 当分辨率送进抖音（越界/断言/闪退）。 */
#define DKQ_RES_MAX 100000ULL
static int DKQResValid(unsigned long long value) {
    return value > 0 && value <= DKQ_RES_MAX;
}

/* ---------------- 档位 ---------------- */
static long long DKQParseShortSide(const char *name) {
    if (!name) return 0;
    long long value = 0;
    int seen = 0;
    for (int i = 0; i < 8 && name[i]; i++) {
        char c = name[i];
        if (c >= '0' && c <= '9') {
            value = value * 10 + (c - '0');
            seen = 1;
        } else if (seen) {
            break;
        } else if (c != ' ' && c != '_') {
            break;
        }
    }
    return seen ? value : 0;
}

static long long DKQGearShortSide(id gear) {
    id address = DKQValue(gear, gKeyPlayAddr);
    long long width = DKQInt(DKQValue(address, gKeyImageWidth));
    long long height = DKQInt(DKQValue(address, gKeyImageHeight));
    if (width > 0 && height > 0) return width < height ? width : height;

    NSString *name = DKQText(DKQValue(gear, gKeyGearName));
    const char *text = name ? [name UTF8String] : NULL;
    long long side = DKQParseShortSide(text);
    return side;
}

static id DKQPickTarget(id models, long long targetSide) {
    unsigned long count = DKQCount(models);
    id best = nil;
    long long bestSide = -1, bestRate = -1;
    unsigned long long bestDiff = ~0ULL;

    for (unsigned long i = 0; i < count && i < 64; i++) {
        id gear = DKQIndex(models, i);
        if (!gear) continue;
        long long side = DKQGearShortSide(gear);
        long long rate = DKQInt(DKQValue(gear, gKeyBitrate));

        if (targetSide <= 0) {
            if (!best || side > bestSide || (side == bestSide && rate > bestRate)) {
                best = gear;
                bestSide = side;
                bestRate = rate;
            }
        } else {
            long long diff = side > targetSide ? side - targetSide : targetSide - side;
            if (!best || (unsigned long long)diff < bestDiff ||
                ((unsigned long long)diff == bestDiff && rate > bestRate)) {
                best = gear;
                bestDiff = (unsigned long long)diff;
                bestRate = rate;
            }
        }
    }
    return best;
}

/* ---------------- 观察 ---------------- */
static void DKQDumpIvars(id object, const char *label) {
    if (!object) return;
    Class cls = object_getClass(object);
    if (!cls) return;
    if (class_isMetaClass(cls)) return;   /* 传进来的是类对象：元类没有 ivar，别浪费日志 */

    static Class dumpedClasses[16];
    static int dumpedCount;
    int seen = 0;
    /* S7：DKQNoteModel 会同时从主线程（setModel:）和引擎回调线程进来，
       dumpedCount 的"读-判-写"必须串行，否则两个线程会同时写 [16] 造成越界。 */
    pthread_mutex_lock(&gDumpLock);
    for (int i = 0; i < dumpedCount; i++) {
        if (dumpedClasses[i] == cls) {
            seen = 1;
            break;
        }
    }
    if (!seen && dumpedCount < 16) dumpedClasses[dumpedCount++] = cls;
    pthread_mutex_unlock(&gDumpLock);
    if (seen) return;

    /* P1-3：class_copyIvarList 只返回本类自己声明的 ivar，
       抖音模型字段大多挂在基类，必须沿 class_getSuperclass 逐层 dump。 */
    Class stop = (Class)objc_getClass("NSObject");
    for (Class current = cls; current && current != stop; current = class_getSuperclass(current)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(current, &count);
        DKQLog("── ivars %s (%u) %s", class_getName(current) ?: "?", count, label ?: "");
        for (unsigned int i = 0; i < count && i < 80; i++) {
            const char *name = ivar_getName(ivars[i]);
            const char *type = ivar_getTypeEncoding(ivars[i]);
            DKQLog("     %s : %s", name ?: "?", type ?: "?");
        }
        if (ivars) free(ivars);
    }
}

static void DKQNoteModel(id model, const char *source) {
    if (!model) return;
    id video = DKQValue(model, gKeyVideo);
    id models = video ? DKQValue(video, gKeyBitrateModels) : nil;
    unsigned long count = DKQCount(models);

    char summary[1024];
    size_t used = 0;
    summary[0] = 0;
    for (unsigned long i = 0; i < count && i < 10; i++) {
        id gear = DKQIndex(models, i);
        long long side = DKQGearShortSide(gear);
        long long rate = DKQInt(DKQValue(gear, gKeyBitrate));
        unsigned long urls = DKQCount(DKQValue(DKQValue(gear, gKeyPlayAddr), gKeyOriginURLList));
        NSString *name = DKQText(DKQValue(gear, gKeyGearName));
        /* P1-2：snprintf 返回"本应写入的长度"，按它累加前必须确认没超过剩余空间，
           否则 used 越界后 sizeof(summary)-used 会下溢成天文数字（栈溢出）。 */
        int n = snprintf(summary + used, sizeof(summary) - used,
                         " [%s %lldp %lldkpbs %luurl]",
                         name ? [name UTF8String] : "?", side, rate / 1000, urls);
        if (n < 0) break;
        if ((size_t)n >= sizeof(summary) - used) {
            used = sizeof(summary) - 1;
            break;
        }
        used += (size_t)n;
        if (used >= sizeof(summary) - 128) break;
    }

    id originModels = DKQValue(video, gKeyBitrateModelsOrigin);
    id rawData = DKQValue(video, gKeyBitrateRawData);
    id manualModels = DKQValue(video, gKeyManualBitrateModels);
    id switchableGears = DKQValue(video, gKeySwitchableGears);
    long long manualGear = DKQInt(DKQValue(video, gKeyManualGearType));
    if (gVerboseLog) {
        DKQLog("extra origin=%lu raw=%lu manual=%lu switchable=%lu gearType=%lld list=%s",
               DKQCount(originModels), DKQDataLength(rawData), DKQCount(manualModels),
               DKQCount(switchableGears), manualGear, DKQDesc(switchableGears));
    }
    (void)originModels; (void)rawData; (void)switchableGears; (void)manualGear;

    /* ---- manualBitrateModels：只读诊断 ----
       历史版本会在这里把"最高码率档"写回 bitrateModels，并往 manualGearType /
       switchableGearsType 写数组下标：索引空间/类型语义都不同，还会触发 KVO 风暴、
       不可逆地污染共享 feed 模型（见审查报告 M13/S5）。该写回路径已整段删除，
       编译产物里不含任何 KVC 写入调用。 */
    unsigned long manualCount = DKQCount(manualModels);
    if (gVerboseLog && gEnabled && manualCount >= 2) {
        for (unsigned long i = 0; i < manualCount && i < 16; i++) {
            id item = DKQIndex(manualModels, i);
            long long rate = DKQInt(DKQValue(item, gKeyBitrate));
            /* L1：改用 DKQClass（内部 object_getClass + nil 守卫），不再绕 -class */
            DKQLog("manual[%lu] cls=%s gear=%s rate=%lld %sx%s h265=%s",
                   i, DKQClass(item),
                   DKQDesc(DKQValue(item, gKeyGearName)), rate,
                   DKQDesc(DKQValue(item, gKeyWidth)),
                   DKQDesc(DKQValue(item, gKeyHeight)),
                   DKQDesc(DKQValue(item, gKeyIsH265)));
        }
        static int dumpedBS = 0;
        if (!dumpedBS && manualCount > 0) {
            dumpedBS = 1;
            id first = DKQIndex(manualModels, 0);
            DKQDumpIvars(first, "bsmodel");
            const char *probeKeys[] = {"gearName", "gear", "bitRate", "bitrate", "width",
                                       "height", "isH265", "qualityType", "playAddr", "urlList"};
            for (unsigned long i = 0; i < sizeof(probeKeys) / sizeof(probeKeys[0]); i++) {
                DKQLog("bsmodel key %s = %s", probeKeys[i], DKQDesc(DKQValue(first, DKQKey(probeKeys[i]))));
            }
        }
    }

    static int summaryBudget = 3;
    if (gVerboseLog || summaryBudget > 0) {
        if (summaryBudget > 0) summaryBudget--;
        DKQLog("%s model=%s video=%s gears=%lu%s",
               source, DKQClass(model), video ? DKQClass(video) : "nil", count,
               count ? summary : " (空)");
    }

    if (gVerboseLog) {
        DKQDumpIvars(video, "video");
        if (count == 0) DKQDumpIvars(model, "aweme");
    }
}

/* ---------------- 码流改写（本版只读） ---------------- */
/* 历史版本会把目标档的 originURLList 覆盖到所有档位（KVC 写）：
   档位元数据与真实流不一致、ABR/解码器/埋点全乱，还会触发 KVO 风暴并不可逆地
   污染共享 feed 模型（审查报告 S5/M2 明确列为"不要做"）。这里保留挑选/统计与日志，
   但不再向 App 写任何值，返回值恒为 0。 */
static int DKQApplyModel(id model, const char *source) {
    if (!gEnabled || !model) return 0;

    id video = DKQValue(model, gKeyVideo);
    id models = video ? DKQValue(video, gKeyBitrateModels) : nil;
    unsigned long count = DKQCount(models);
    if (count < 2) return 0;

    id target = DKQPickTarget(models, gMode);
    if (!target) return 0;

    id targetAddress = DKQValue(target, gKeyPlayAddr);
    id targetURLs = targetAddress ? DKQValue(targetAddress, gKeyOriginURLList) : nil;
    if (DKQCount(targetURLs) == 0) return 0;

    long long targetSide = DKQGearShortSide(target);
    int candidates = 0, skipped = 0;

    for (unsigned long i = 0; i < count && i < 64; i++) {
        id gear = DKQIndex(models, i);
        if (!gear || gear == target) continue;

        long long side = DKQGearShortSide(gear);
        if (gMode > 0 && targetSide > 0 && side > targetSide + 60) {
            skipped++;
            continue;
        }

        id address = DKQValue(gear, gKeyPlayAddr);
        if (!address || !DKQValue(address, gKeyOriginURLList)) continue;
        candidates++;
    }

    DKQLog("%s 只读诊断 → %lldp（候选 %d 档，跳过更高档 %d，未写入）",
           source, targetSide, candidates, skipped);
    return 0;
}

/* ---------------- 引擎切档 ---------------- */
/* S3 缓解：每个播放器实例只允许发起一次切档请求，抑制"码率回调风暴"反复切档。
   只做指针比较、不 retain App 对象；固定 4 槽轮转，不分配内存。 */
#define DKQ_LATCH_SLOTS 4
static id gLatchVC[DKQ_LATCH_SLOTS];
static int gLatchNext;

static int DKQSwitchClaim(id vc) {
    if (!vc) return 0;
    int latched = 0;
    pthread_mutex_lock(&gLatchLock);
    for (int i = 0; i < DKQ_LATCH_SLOTS; i++) {
        if (gLatchVC[i] == vc) {
            latched = 1;
            break;
        }
    }
    if (!latched) {
        gLatchVC[gLatchNext] = vc;
        gLatchNext = (gLatchNext + 1) % DKQ_LATCH_SLOTS;
    }
    pthread_mutex_unlock(&gLatchLock);
    return !latched;   /* 1 = 首次（可以下发），0 = 已请求过 */
}

static void DKQNotePlayback(id vc, unsigned long long resolution, long long bitrate) {
    /* S4：enabled 是总开关，必须连引擎切档一起关掉（出问题时唯一的救命开关） */
    if (!gEnabled) return;
    if (!vc) return;

    unsigned long long current = 0;
    id types = nil;
    /* M6：UTF8String 的缓冲只属于临时 NSString，必须立刻拷到栈上，不能跨语句持有 */
    char debug[192];
    char gears[192];
    snprintf(debug, sizeof(debug), "%s", "(no-sel)");
    snprintf(gears, sizeof(gears), "%s", "(no-sel)");

    @try {
        if ([vc respondsToSelector:@selector(currentResolution)]) current = [vc currentResolution];
        if ([vc respondsToSelector:@selector(supportedResolutionTypes)]) types = [vc supportedResolutionTypes];
        Class strClass = (Class)objc_getClass("NSString");
        if ([vc respondsToSelector:@selector(getDebugVideoPlayQualityStr)]) {
            id text = [vc getDebugVideoPlayQualityStr];
            const char *utf8 = (strClass && [text isKindOfClass:strClass]) ? [text UTF8String] : NULL;
            if (utf8) snprintf(debug, sizeof(debug), "%s", utf8);
        }
        if ([vc respondsToSelector:@selector(getBitrateGearNameSet)]) {
            id text = [vc getBitrateGearNameSet];
            const char *utf8 = (strClass && [text isKindOfClass:strClass]) ? [text UTF8String] : NULL;
            if (utf8) snprintf(gears, sizeof(gears), "%s", utf8);
        }
    } @catch (id exception) {
    }

    static double lastLog = 0;
    double now = [(id)objc_getClass("NSDate") timeIntervalSinceReferenceDate];
    if (gVerboseLog && now - lastLog >= 0.4) {
        lastLog = now;
        DKQLog("码率回调 res=%llu bitrate=%lld cur=%llu supported=%s debug=%s gears=%s",
               resolution, bitrate, current, DKQNumbers(types), debug, gears);
    }

    /* v22：验证“我们选中的档位”是否就是“实际播放的码率” */
    if (gPickSeq != gVerifiedSeq && gPickRate > 0 && bitrate > 0) {
        gVerifiedSeq = gPickSeq;
        long long delta = bitrate - gPickRate;
        if (delta < 0) delta = -delta;
        int match = (delta * 100 <= gPickRate * 20);   /* 15~20% 容差（实测 play_bitrate 会略高于 _bitrate） */
        DKQLog("[验证] 选中 %s %lldx%lld %lldkbps → 实际 %lldkbps res=%llu %s",
               gPickGear, gPickW, gPickH, gPickRate / 1000, bitrate / 1000,
               resolution, match ? "✅匹配" : "⚠️不一致");
    }

    if (!gEngine) return;

    unsigned long long maximum = 0;
    unsigned long count = DKQCount(types);
    for (unsigned long i = 0; i < count && i < 64; i++) {
        /* P0-3：档位枚举一律走无符号取值，避免有符号溢出后被强转成天文数字 */
        unsigned long long value = DKQUInt(DKQIndex(types, i));
        if (value > maximum) maximum = value;
    }
    id modelValue = nil, videoValue = nil, switchable = nil;
    @try {
        modelValue = [vc valueForKey:gKeyModel];
        videoValue = modelValue ? [modelValue valueForKey:gKeyVideo] : nil;
        switchable = videoValue ? [videoValue valueForKey:gKeySwitchableGears] : nil;
    } @catch (id exception) {
    }
    unsigned long long switchMax = 0;
    unsigned long switchCount = DKQCount(switchable);
    for (unsigned long i = 0; i < switchCount && i < 64; i++) {
        unsigned long long value = DKQUInt(DKQIndex(switchable, i));
        if (value > switchMax) switchMax = value;
    }
    DKQLog("switchable=%lu max=%llu cur=%llu supportedMax=%llu",
           switchCount, switchMax, current, maximum);

    if (switchMax > current) {
        DKQLog("尝试手动切档 → %llu", switchMax);
        if (!DKQResValid(switchMax)) {
            DKQLog("跳过切档：switchMax=%llu 不在白名单（>0 且 <=%llu）", switchMax, DKQ_RES_MAX);
        } else {
            @try {
                int canManual = [vc respondsToSelector:@selector(setManualResolution:completion:)];
                int canPlayer = [vc respondsToSelector:@selector(setPlayerResolution:completion:)];
                if (!canManual && !canPlayer) {
                    DKQLog("手动切档接口不存在");
                } else if (!DKQSwitchClaim(vc)) {
                    DKQLog("跳过切档：该实例已请求过（switchMax=%llu）", switchMax);
                } else if (canManual) {
#if DKQ_HAVE_BLOCKS
                    [vc setManualResolution:switchMax completion:DKQ_NOOP_COMPLETION()];
                    DKQLog("已调用 setManualResolution:%llu", switchMax);
#else
                    DKQLog("无 block 支持，跳过 setManualResolution:%llu", switchMax);
#endif
                } else {
#if DKQ_HAVE_BLOCKS
                    [vc setPlayerResolution:switchMax completion:DKQ_NOOP_COMPLETION()];
                    DKQLog("已调用 setPlayerResolution:%llu", switchMax);
#else
                    DKQLog("无 block 支持，跳过 setPlayerResolution:%llu", switchMax);
#endif
                }
            } @catch (id exception) {
                DKQLog("手动切档异常: %s", DKQDesc(exception));
            }
        }
    }

    if (!maximum) return;
    if (current >= maximum) return;
    if (!DKQResValid(maximum)) {
        DKQLog("跳过切档：maximum=%llu 不在白名单（>0 且 <=%llu）", maximum, DKQ_RES_MAX);
        return;
    }

    DKQLog("请求切档 → %llu（res=%llu cur=%llu，supported=%s）",
           maximum, resolution, current, DKQNumbers(types));

    @try {
        int canPlayer = [vc respondsToSelector:@selector(setPlayerResolution:completion:)];
        int canManual = [vc respondsToSelector:@selector(setManualResolution:completion:)];
        int canTT = [vc respondsToSelector:@selector(setTTVideoEngineResolutionType:)];
        if (!canPlayer && !canManual && !canTT) {
            DKQLog("三个切档接口都不存在");
        } else if (!DKQSwitchClaim(vc)) {
            DKQLog("跳过切档：该实例已请求过（maximum=%llu）", maximum);
        } else if (canPlayer) {
#if DKQ_HAVE_BLOCKS
            [vc setPlayerResolution:maximum completion:DKQ_NOOP_COMPLETION()];
            DKQLog("已调用 setPlayerResolution:%llu", maximum);
#else
            DKQLog("无 block 支持，跳过 setPlayerResolution:%llu", maximum);
#endif
        } else if (canManual) {
#if DKQ_HAVE_BLOCKS
            [vc setManualResolution:maximum completion:DKQ_NOOP_COMPLETION()];
            DKQLog("已调用 setManualResolution:%llu", maximum);
#else
            DKQLog("无 block 支持，跳过 setManualResolution:%llu", maximum);
#endif
        } else {
            [vc setTTVideoEngineResolutionType:maximum];
            DKQLog("已调用 setTTVideoEngineResolutionType:%llu", maximum);
        }
    } @catch (id exception) {
        DKQLog("切档异常: %s", DKQDesc(exception));
    }
}

/* ---------------- hooks ---------------- */
/* M12：hook 跑在抖音自己的线程上（引擎回调线程常常没有自动释放池）。
   这里的 @autoreleasepool 只包住"本 tweak 自己产生自动释放对象"的部分（KVC 结果、
   日志里的 NSDate/description），App 的 original 调用一律留在池外：
   ① 不改变抖音自己的自动释放对象生命周期（行为零变化）；
   ② 返回值是对象的方法（DKQHookRaw）若把 original 包进池，池 drain 后返回的指针就悬垂。 */
static void DKQHookBitrateP(id self, SEL _cmd, id player, unsigned long long resolution, long long bitrate) {
    if (gOrigBitrateP)
        ((void (*)(id, SEL, id, unsigned long long, long long))gOrigBitrateP)(self, _cmd, player, resolution, bitrate);
    @autoreleasepool {
        DKQNotePlayback(self, resolution, bitrate);
    }
}

static void DKQHookBitrateM(id self, SEL _cmd, id player, unsigned long long resolution, long long bitrate) {
    if (gOrigBitrateM)
        ((void (*)(id, SEL, id, unsigned long long, long long))gOrigBitrateM)(self, _cmd, player, resolution, bitrate);
    @autoreleasepool {
        DKQLog("[merge] 码率回调 res=%llu bitrate=%lld", resolution, bitrate);
    }
}

static void DKQHookSetModelP(id self, SEL _cmd, id model) {
    if (gOrigModelP) ((void (*)(id, SEL, id))gOrigModelP)(self, _cmd, model);
    @autoreleasepool {
        DKQNoteModel(model, "Play.setModel");
        DKQApplyModel(model, "Play.setModel");
    }
}

static void DKQHookSetModelM(id self, SEL _cmd, id model) {
    if (gOrigModelM) ((void (*)(id, SEL, id))gOrigModelM)(self, _cmd, model);
    @autoreleasepool {
        DKQNoteModel(model, "Merge.setModel");
        DKQApplyModel(model, "Merge.setModel");
    }
}

static void DKQHookUpdateModelM(id self, SEL _cmd, id model) {
    if (gOrigModelM2) ((void (*)(id, SEL, id))gOrigModelM2)(self, _cmd, model);
    @autoreleasepool {
        DKQNoteModel(model, "Merge.updateWithPlayerModel");
        DKQApplyModel(model, "Merge.updateWithPlayerModel");
    }
}

static void DKQHookPlay(id self, SEL _cmd) {
    if (gOrigPlay) ((void (*)(id, SEL))gOrigPlay)(self, _cmd);
    @autoreleasepool {
        id model = nil;
        @try {
            model = [self valueForKey:gKeyModel];
        } @catch (id exception) {
        }
        if (model) {
            DKQNoteModel(model, "Merge.play");
            DKQApplyModel(model, "Merge.play");
        }
    }
}

static id DKQHookRaw(id self, SEL _cmd, id model) {
    if (!gOrigRaw) {
        /* S1：原实现未发布时不能静默把 nil 交给引擎 */
        @autoreleasepool {
            DKQLogOnce(&gRawMissingLogged, "rawBitrate 原实现未就绪，跳过 %s",
                       "_bitrateRawDataWithVideoModel:");
        }
        return nil;
    }
    /* 返回值是自动释放对象：original 必须在 @autoreleasepool 之外调用，
       否则池 drain 后交给调用方的就是悬垂指针。 */
    id result = ((id (*)(id, SEL, id))gOrigRaw)(self, _cmd, model);
    @autoreleasepool {
        DKQLog("rawBitrate model=%s -> %s", DKQClass(model), DKQDesc(result));
    }
    return result;
}

static void DKQHookSetPR(id self, SEL _cmd, unsigned long long value, id completion) {
    @autoreleasepool {
        DKQLog("[app] setPlayerResolution:%llu", value);
    }
    if (gOrigSetPR) ((void (*)(id, SEL, unsigned long long, id))gOrigSetPR)(self, _cmd, value, completion);
}

static void DKQHookSetMR(id self, SEL _cmd, unsigned long long value, id completion) {
    @autoreleasepool {
        DKQLog("[app] setManualResolution:%llu", value);
    }
    if (gOrigSetMR) ((void (*)(id, SEL, unsigned long long, id))gOrigSetMR)(self, _cmd, value, completion);
}

static void DKQHookSetTT(id self, SEL _cmd, unsigned long long value) {
    @autoreleasepool {
        DKQLog("[app] setTTVideoEngineResolutionType:%llu", value);
    }
    if (gOrigSetTT) ((void (*)(id, SEL, unsigned long long))gOrigSetTT)(self, _cmd, value);
}

/* S1：先 method_getImplementation 拿到原实现并写入 *outOrig（发布），
   再 method_setImplementation（生效）—— 消除"钩子已生效但 gOrig 还是 NULL"的窗口。
   只在类自己的方法表里找：绝不碰父类 Method（S2）。 */
static IMP DKQHookOwn(Class cls, const char *selector, IMP replacement, IMP *outOrig) {
    if (!cls || !selector || !replacement) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) return NULL;
    IMP original = NULL;
    for (unsigned int i = 0; i < count; i++) {
        Method method = methods[i];
        const char *name = sel_getName(method_getName(method));
        if (!name || strcmp(name, selector)) continue;
        IMP current = method_getImplementation(method);
        if (current == replacement) {
            /* S2：已经是我们自己的实现，再换一次就是自递归（gOrig 会指向自己） */
            DKQLogOnce(&gRewrapLogged, "skip already hooked %s", selector);
            break;
        }
        if (!current) {
            DKQLog("skip hook：原实现为空 %s", selector);
            break;
        }
        original = current;
        if (outOrig) *outOrig = current;                  /* 先发布原实现 */
        __sync_synchronize();                             /* 发布对其他核可见后，再让钩子生效 */
        method_setImplementation(method, replacement);     /* 后让钩子生效 */
        DKQLog("hook %s.%s enc=%s orig=%p", class_getName(cls) ?: "?", selector,
               method_getTypeEncoding(method) ?: "?", (void *)current);
        break;
    }
    free(methods);
    return original;
}

/* S2：class_getInstanceMethod 会沿父类链查找，命中的就是父类自己的 Method。
   改它会污染整个类族（同级/派生类全被 hook，且第二次 swap 拿到的"原实现"其实是
   第一次装进去的钩子），因此这里只记录、不安装。 */
static void DKQSkipInherited(Class cls, const char *selector, int slot) {
    if (!cls || !selector) return;
    if (!class_getInstanceMethod(cls, sel_registerName(selector))) return;
    if (slot < 0 || slot >= DKQ_SKIP_SLOTS) return;
    if (gSkipLogged[slot]) return;
    gSkipLogged[slot] = 1;
    DKQLog("skip inherited hook %s", selector);
}


/* ---------------- v16：DYYY 式 getter 接管（只改返回值，不写模型） ---------------- */
/* 参考 Wtrwx/DYYY（MIT）的 AWEVideoModel 画质实现思路，适配 41.2.0：
   本版本的梯子在 manualBitrateModels，bitrateModels 通常只有 1 条。 */

static IMP gOrigBitrateModelsGetter;
static IMP gOrigPlayURLGetter;
static int gVideoModelLogBudget = 6;

static id DKQArrayWithObject(id object) {
    if (!object) return nil;
    Class arrayClass = objc_getClass("NSArray");
    if (!arrayClass) return nil;
    return ((id (*)(Class, SEL, id))objc_msgSend)(arrayClass, sel_registerName("arrayWithObject:"), object);
}

/* 选档规则（v22）：分辨率面积 > H.265 优先 > 码率；目标高度过滤单独记录 */
static int DKQModelBetter(long long area, long long h265, long long rate,
                          long long bestArea, long long bestH265, long long bestRate) {
    if (area != bestArea) return area > bestArea;
    if (h265 != bestH265) return h265 > bestH265;   /* 同分辨率优先 H.265（_isH265 2 > 1） */
    return rate > bestRate;
}

static id DKQPickBestModel(id models) {
    unsigned long count = DKQCount(models);
    id best = nil;
    long long bestArea = -1, bestH265 = -1, bestRate = -1;
    id bestFit = nil;
    long long fitArea = -1, fitH265 = -1, fitRate = -1;

    for (unsigned long i = 0; i < count && i < 32; i++) {
        id model = DKQIndex(models, i);
        if (!model) continue;
        long long rate = DKQInt(DKQValue(model, gKeyBitrate));
        id addr = DKQValue(model, gKeyPlayAddr);
        long long width = DKQInt(DKQValue(addr, gKeyImageWidth));
        long long height = DKQInt(DKQValue(addr, gKeyImageHeight));
        long long shortSide = (width > 0 && height > 0) ? (width < height ? width : height) : 0;
        long long area = (width > 0 && height > 0) ? width * height : 0;
        long long h265 = DKQInt(DKQValue(model, gKeyIsH265));

        if (DKQModelBetter(area, h265, rate, bestArea, bestH265, bestRate)) {
            bestArea = area; bestH265 = h265; bestRate = rate; best = model;
        }
        if (gTargetHeight > 0 && shortSide > 0 && shortSide <= gTargetHeight) {
            if (DKQModelBetter(area, h265, rate, fitArea, fitH265, fitRate)) {
                fitArea = area; fitH265 = h265; fitRate = rate; bestFit = model;
            }
        }
    }
    if (gTargetHeight > 0 && bestFit) return bestFit;
    return best;
}

static void DKQCacheBest(id best);   /* 定义在 v26 辅助区 */

static void DKQRememberPick(id best) {
    if (!best) return;
    id addr = DKQValue(best, gKeyPlayAddr);
    gPickRate = DKQInt(DKQValue(best, gKeyBitrate));
    gPickW = DKQInt(DKQValue(addr, gKeyImageWidth));
    gPickH = DKQInt(DKQValue(addr, gKeyImageHeight));
    const char *gear = DKQDesc(DKQValue(best, gKeyGearName));
    snprintf(gPickGear, sizeof(gPickGear), "%s", gear ? gear : "?");
    gPickSeq++;
    DKQCacheBest(best);
}

static void DKQLogPick(const char *source, id best, unsigned long candidates) {
    DKQRememberPick(best);   /* 无论是否打印日志，都要记录本次选档用于后续验证 */
    if (gVideoModelLogBudget <= 0) return;
    gVideoModelLogBudget--;
    id addr = DKQValue(best, gKeyPlayAddr);
    DKQLog("选档[%s] gear=%s %lldx%lld rate=%lld（候选 %lu）",
           source,
           DKQDesc(DKQValue(best, gKeyGearName)),
           DKQInt(DKQValue(addr, gKeyImageWidth)),
           DKQInt(DKQValue(addr, gKeyImageHeight)),
           DKQInt(DKQValue(best, gKeyBitrate)),
           candidates);
}

static id DKQHookBitrateModels(id self, SEL _cmd) {
    if (!gOrigBitrateModelsGetter) return nil;
    /* 注意：这里绝不能包 @autoreleasepool —— 返回的是 autoreleased NSArray，
       内层池会在 return 时把它回收，调用方拿到悬垂指针。 */
    id original = ((id (*)(id, SEL))gOrigBitrateModelsGetter)(self, _cmd);
    static int hitBudget = 1;
    if (hitBudget > 0) {
        hitBudget--;
        DKQLog("getter 命中 bitrateModels: models=%lu manual=%lu enabled=%d",
               DKQCount(original), DKQCount(DKQValue(self, gKeyManualBitrateModels)), gEnabled);
    }
    if (!gEnabled || !gRewriteModels || !original) return original;

    if (DKQCount(original) > 1) {
        id best = DKQPickBestModel(original);
        if (best) {
            id array = DKQArrayWithObject(best);
            if (array) {
                DKQLogPick("bitrateModels", best, DKQCount(original));
                return array;
            }
        }
        return original;
    }

    /* 41.2.0：梯子在 manualBitrateModels */
    id manual = DKQValue(self, gKeyManualBitrateModels);
    if (DKQCount(manual) >= 2) {
        id best = DKQPickBestModel(manual);
        if (best) {
            id array = DKQArrayWithObject(best);
            if (array) {
                DKQLogPick("manual", best, DKQCount(manual));
                return array;
            }
        }
    }
    return original;
}

static id DKQHookPlayURL(id self, SEL _cmd) {
    if (!gOrigPlayURLGetter) return nil;
    id original = ((id (*)(id, SEL))gOrigPlayURLGetter)(self, _cmd);
    static int hitBudgetURL = 1;
    if (hitBudgetURL > 0) {
        hitBudgetURL--;
        DKQLog("getter 命中 playURL: orig=%s manual=%lu",
               DKQDesc(original), DKQCount(DKQValue(self, gKeyManualBitrateModels)));
    }
    if (!gEnabled || !gRewriteModels) return original;

    id manual = DKQValue(self, gKeyManualBitrateModels);
    id source = nil;
    if (DKQCount(manual) >= 2) {
        source = manual;
    } else {
        id models = DKQValue(self, gKeyBitrateModels);
        if (DKQCount(models) > 1) source = models;
    }
    if (!source) return original;

    id best = DKQPickBestModel(source);
    id addr = best ? DKQValue(best, gKeyPlayAddr) : nil;
    if (!addr) return original;
    DKQLogPick("playURL", best, DKQCount(source));
    return addr;
}

static IMP gOrigPlayBSModelGetter;

static id DKQHookPlayBSModel(id self, SEL _cmd) {
    if (!gOrigPlayBSModelGetter) return nil;
    id original = ((id (*)(id, SEL))gOrigPlayBSModelGetter)(self, _cmd);
    static int hitBudgetBS = 1;
    if (hitBudgetBS > 0) {
        hitBudgetBS--;
        DKQLog("getter 命中 playBSModel: orig=%s manual=%lu",
               DKQDesc(original), DKQCount(DKQValue(self, gKeyManualBitrateModels)));
    }
    if (!gEnabled || !gRewriteModels) return original;
    id manual = DKQValue(self, gKeyManualBitrateModels);
    if (DKQCount(manual) >= 2) {
        id best = DKQPickBestModel(manual);
        if (best) {
            DKQLogPick("playBSModel", best, DKQCount(manual));
            return best;
        }
    }
    return original;
}

/* ---------------- v23：下载 / 封面路径只读诊断 ---------------- */
/* 目的：本地下载出来的视频/图片很糊，需要确认 DYYY 下载器读的是哪个 getter。
   这里全部只读：调用原实现、记日志、原样返回，不改变任何行为。 */
static IMP gOrigDownloadURLGetter;
static IMP gOrigPlayLowBitURLGetter;
static IMP gOrigCoverURLGetter;
static IMP gOrigOriginCoverGetter;
static IMP gOrigBSPlayAddrGetter;
static IMP gOrigH264URLGetter;
static IMP gOrigMediumCoverGetter;
static IMP gOrigThumbCoverGetter;
static int gDlBudget[8] = {3, 3, 3, 3, 3, 3, 3, 3};

/* ---------------- v26：按 vid 缓存"见过的最好档" ----------------
   原因：下载时 DYYY 拿到的 AWEVideoModel 实例梯子可能比播放时短（日志里 manual=2 vs 4），
   按 vid 记住播放阶段见过的最好档，下载 getter 直接命中缓存。 */
#define DKQ_VID_CACHE 24
typedef struct {
    char vid[64];
    id addr;
} DKQVidEntry;
static DKQVidEntry gVidCache[DKQ_VID_CACHE];
static int gVidCacheCount = 0;

static const char *DKQVidOfAddress(id addr) {
    if (!addr) return NULL;
    NSString *text = DKQText(DKQValue(addr, DKQKey("URI")));
    return text ? [text UTF8String] : NULL;
}

static long long DKQAreaOfAddress(id addr) {
    if (!addr) return 0;
    long long w = DKQInt(DKQValue(addr, gKeyImageWidth));
    long long h = DKQInt(DKQValue(addr, gKeyImageHeight));
    return (w > 0 && h > 0) ? w * h : 0;
}

static void DKQCacheBest(id best) {
    if (!best) return;
    id addr = DKQValue(best, gKeyPlayAddr);
    const char *vid = DKQVidOfAddress(addr);
    if (!vid || !vid[0]) return;
    long long area = DKQAreaOfAddress(addr);
    for (int i = 0; i < gVidCacheCount; i++) {
        if (strcmp(gVidCache[i].vid, vid) == 0) {
            if (area > DKQAreaOfAddress(gVidCache[i].addr)) {
                ((id (*)(id, SEL))objc_msgSend)(addr, sel_registerName("retain"));
                gVidCache[i].addr = addr;
            }
            return;
        }
    }
    if (gVidCacheCount < DKQ_VID_CACHE) {
        snprintf(gVidCache[gVidCacheCount].vid, sizeof(gVidCache[0].vid), "%s", vid);
        ((id (*)(id, SEL))objc_msgSend)(addr, sel_registerName("retain"));
        gVidCache[gVidCacheCount].addr = addr;
        gVidCacheCount++;
    }
}

static id DKQCacheLookup(id self) {
    if (!self) return nil;
    id addr = nil;
    if (gOrigPlayURLGetter) {
        addr = ((id (*)(id, SEL))gOrigPlayURLGetter)(self, sel_registerName("playURL"));
    }
    if (!addr) {
        id models = gOrigBitrateModelsGetter
            ? ((id (*)(id, SEL))gOrigBitrateModelsGetter)(self, sel_registerName("bitrateModels")) : nil;
        id first = DKQIndex(models, 0);
        addr = first ? DKQValue(first, gKeyPlayAddr) : nil;
    }
    const char *vid = DKQVidOfAddress(addr);
    if (!vid || !vid[0]) return nil;
    for (int i = 0; i < gVidCacheCount; i++) {
        if (strcmp(gVidCache[i].vid, vid) == 0) return gVidCache[i].addr;
    }
    return nil;
}

static id DKQBestCover(id self) {
    if (!self) return nil;
    id candidates[5] = {nil, nil, nil, nil, nil};
    if (gOrigOriginCoverGetter) candidates[0] = ((id (*)(id, SEL))gOrigOriginCoverGetter)(self, sel_registerName("originCover"));
    if (gOrigCoverURLGetter) candidates[1] = ((id (*)(id, SEL))gOrigCoverURLGetter)(self, sel_registerName("coverURL"));
    if (gOrigMediumCoverGetter) candidates[2] = ((id (*)(id, SEL))gOrigMediumCoverGetter)(self, sel_registerName("mediumCover"));
    if (gOrigThumbCoverGetter) candidates[3] = ((id (*)(id, SEL))gOrigThumbCoverGetter)(self, sel_registerName("thumbCover"));
    candidates[4] = DKQValue(self, DKQKey("universalCoverUltimate"));
    id best = nil;
    long long bestArea = -1;
    for (int i = 0; i < 5; i++) {
        if (!candidates[i]) continue;
        long long area = DKQAreaOfAddress(candidates[i]);
        if (area > bestArea) {
            bestArea = area;
            best = candidates[i];
        }
    }
    return best;
}

static int gGetterHookLogged = 0;

/* v24：下载 / 封面路径也接管到最高档（只改返回值，不写模型） */
static id DKQBestPlayAddr(id self) {
    if (!gEnabled || !gRewriteModels) return nil;
    id manual = DKQValue(self, gKeyManualBitrateModels);
    if (DKQCount(manual) < 2) return nil;
    id best = DKQPickBestModel(manual);
    return best ? DKQValue(best, gKeyPlayAddr) : nil;
}

static void DKQDiagPick(const char *name, int slot, id value) {
    if (slot < 0 || slot > 7 || gDlBudget[slot] <= 0) return;
    gDlBudget[slot]--;
    DKQLog("[dl] %s -> %s urlKey=%s %lldx%lld", name, DKQDesc(value),
           DKQDesc(DKQValue(value, DKQKey("URLKey"))),
           DKQInt(DKQValue(value, gKeyImageWidth)),
           DKQInt(DKQValue(value, gKeyImageHeight)));
}

static id DKQHookDownloadURL(id self, SEL _cmd) {
    id original = gOrigDownloadURLGetter ? ((id (*)(id, SEL))gOrigDownloadURLGetter)(self, _cmd) : nil;
    id cached = DKQCacheLookup(self);
    if (cached) {
        DKQDiagPick("downloadURL(缓存最高档)", 0, cached);
        return cached;
    }
    id best = DKQBestPlayAddr(self);
    if (best) {
        DKQDiagPick("downloadURL(替换最高档)", 0, best);
        return best;
    }
    DKQDiagPick("downloadURL", 0, original);
    return original;
}

static id DKQHookPlayLowBitURL(id self, SEL _cmd) {
    id original = gOrigPlayLowBitURLGetter ? ((id (*)(id, SEL))gOrigPlayLowBitURLGetter)(self, _cmd) : nil;
    id cached = DKQCacheLookup(self);
    if (cached) {
        DKQDiagPick("playLowBitURL(缓存最高档)", 1, cached);
        return cached;
    }
    id best = DKQBestPlayAddr(self);
    if (best) {
        DKQDiagPick("playLowBitURL(替换最高档)", 1, best);
        return best;
    }
    DKQDiagPick("playLowBitURL", 1, original);
    return original;
}

static id DKQHookCoverURL(id self, SEL _cmd) {
    id original = gOrigCoverURLGetter ? ((id (*)(id, SEL))gOrigCoverURLGetter)(self, _cmd) : nil;
    /* 封面：优先返回原图 originCover（更高分辨率） */
    DKQDiagPick("coverURL", 2, original);   /* v27：封面不再替换（用户不下载封面，避免信息流加载原图） */
    DKQDiagPick("coverURL", 2, original);
    return original;
}

static id DKQHookOriginCover(id self, SEL _cmd) {
    if (!gOrigOriginCoverGetter) return nil;
    id value = ((id (*)(id, SEL))gOrigOriginCoverGetter)(self, _cmd);
    DKQDiagPick("originCover", 3, value);
    return value;
}

static id DKQHookBSPlayAddr(id self, SEL _cmd) {
    if (!gOrigBSPlayAddrGetter) return nil;
    id value = ((id (*)(id, SEL))gOrigBSPlayAddrGetter)(self, _cmd);
    DKQDiagPick("BS.playAddr", 4, value);
    return value;
}

/* v25：DYYY 保存视频读的是 h264URL（H.264 兜底低档），这里替换成梯子里最高的 H.264 档 */
static id DKQPickBestH264(id models) {
    unsigned long count = DKQCount(models);
    id best = nil;
    long long bestArea = -1, bestRate = -1;
    for (unsigned long i = 0; i < count && i < 32; i++) {
        id model = DKQIndex(models, i);
        if (!model) continue;
        if (DKQInt(DKQValue(model, gKeyIsH265)) != 1) continue;   /* 只看 H.264（_isH265==1） */
        id addr = DKQValue(model, gKeyPlayAddr);
        long long width = DKQInt(DKQValue(addr, gKeyImageWidth));
        long long height = DKQInt(DKQValue(addr, gKeyImageHeight));
        long long area = (width > 0 && height > 0) ? width * height : 0;
        long long rate = DKQInt(DKQValue(model, gKeyBitrate));
        if (area > bestArea || (area == bestArea && rate > bestRate)) {
            bestArea = area;
            bestRate = rate;
            best = model;
        }
    }
    return best;
}

static id DKQHookH264URL(id self, SEL _cmd) {
    id original = gOrigH264URLGetter ? ((id (*)(id, SEL))gOrigH264URLGetter)(self, _cmd) : nil;
    id cached = DKQCacheLookup(self);
    if (cached) {
        DKQDiagPick("h264URL(缓存最高档)", 5, cached);
        return cached;
    }
    if (gEnabled && gRewriteModels) {
        id manual = DKQValue(self, gKeyManualBitrateModels);
        if (DKQCount(manual) >= 2) {
            /* 不再限定 _isH265：iOS 相册能播 HEVC，限定反而把 1080p 档排除成 720p */
            id best = DKQPickBestModel(manual);
            id addr = best ? DKQValue(best, gKeyPlayAddr) : nil;
            if (addr) {
                DKQDiagPick("h264URL(替换最高)", 5, addr);
                return addr;
            }
        }
    }
    DKQDiagPick("h264URL", 5, original);
    return original;
}

/* v25：信息流封面/保存图片可能读 mediumCover/thumbCover，统一换成原图 originCover */
static id DKQHookMediumCover(id self, SEL _cmd) {
    id original = gOrigMediumCoverGetter ? ((id (*)(id, SEL))gOrigMediumCoverGetter)(self, _cmd) : nil;
    DKQDiagPick("mediumCover", 6, original);   /* v27：封面不再替换（用户不下载封面，避免信息流加载原图） */
    DKQDiagPick("mediumCover", 6, original);
    return original;
}

static id DKQHookThumbCover(id self, SEL _cmd) {
    id original = gOrigThumbCoverGetter ? ((id (*)(id, SEL))gOrigThumbCoverGetter)(self, _cmd) : nil;
    DKQDiagPick("thumbCover", 7, original);   /* v27：封面不再替换（用户不下载封面，避免信息流加载原图） */
    DKQDiagPick("thumbCover", 7, original);
    return original;
}

/* ---------------- v27：图集图片诊断 ----------------
   DYYY 保存图集读 AWEImageAlbumImageModel.urlList（取第一个非 .image 后缀的 URL），
   没有任何清晰度选择。这里 dump 真实 ivar 并打印 urlList 内容，确认是否有原图候选。 */
static IMP gOrigImgURLListGetter;
static IMP gOrigImgOriginURLListGetter;
static IMP gOrigImgDownloadURLListGetter;
static int gImgDiagBudget = 0;   /* v31：图集字段诊断默认关闭（排查时改回 6） */

static void DKQLogURLStringList(const char *tag, id list) {
    unsigned long count = DKQCount(list);
    DKQLog("[img] %s count=%lu", tag, count);
    for (unsigned long i = 0; i < count && i < 4; i++) {
        NSString *text = DKQText(DKQIndex(list, i));
        const char *utf8 = text ? [text UTF8String] : NULL;
        if (!utf8) continue;
        /* 只打印 "路径"（https:// 之后到 ? 之前），截断 150 字符，够看出 tplv/尺寸参数 */
        const char *path = utf8;
        if (strncmp(path, "https://", 8) == 0 || strncmp(path, "http://", 7) == 0) {
            path = strstr(path, "://") + 3;
        }
        char buffer[168];
        size_t n = 0;
        while (path[n] && path[n] != '?' && n < sizeof(buffer) - 1) { buffer[n] = path[n]; n++; }
        buffer[n] = 0;
        DKQLog("[img]   %s[%lu] path=%s", tag, i, buffer);
    }
}

/* v29：解析图集 URL 的分辨率/质量，挑原图
   典型两种：
     .../_offtrans__1290x2796_<hash>          → 缩放版
     ...~tplv-dy-aweme-images-ds-rs-v1:1920:4162:q80.jpeg → 原图（:W:H:qQ）
   DYYY 只取第一个"后缀非 .image"的 URL，所以要把原图放到第一位/只返回它。 */
static void DKQParseImageInfo(const char *url, long long *outW, long long *outH, int *outQ) {
    long long w = 0, h = 0;
    int q = 0;
    if (!url) { *outW = 0; *outH = 0; *outQ = 0; return; }
    const char *off = strstr(url, "_offtrans__");
    if (off) {
        long long a = 0, b = 0;
        if (sscanf(off + 11, "%lldx%lld", &a, &b) == 2 && a > 0 && b > 0) { w = a; h = b; }
    }
    const char *tplv = strstr(url, "~tplv-");
    if (tplv) {
        const char *colon = tplv;
        /* 找到最后一个 ":a:b:qN" 形式的尺寸段：从尾部往前扫，避免 tplv 名称里带冒号 */
        for (const char *p2 = tplv; *p2; p2++) {
            long long a = 0, b = 0;
            int qq = 0;
            if (*p2 == ':' && sscanf(p2 + 1, "%lld:%lld:q%d", &a, &b, &qq) == 3 && a > 0 && b > 0) {
                if (a * b >= w * h) { w = a; h = b; q = qq; }
            }
            (void)colon;
        }
    }
    *outW = w; *outH = h; *outQ = q;
}

/* 判断 URL 是否是 .image（动图容器格式）：DYYY 会跳过这种后缀 */
static int DKQURLIsImageExt(const char *url) {
    if (!url) return 0;
    const char *end = url;
    while (*end && *end != '?') end++;
    const char *dot = NULL;
    for (const char *p2 = url; p2 < end; p2++) {
        if (*p2 == '.') dot = p2;
        else if (*p2 == '/') dot = NULL;
    }
    if (!dot) return 0;
    const char *ext = dot + 1;
    if ((size_t)(end - ext) != 5) return 0;
    char buffer[6] = {0};
    for (int i = 0; i < 5; i++) buffer[i] = (char)((ext[i] >= 'A' && ext[i] <= 'Z') ? ext[i] + 32 : ext[i]);
    return strcmp(buffer, "image") == 0;
}

static int gImgPickLogBudget = 4;   /* v31：选图日志每会话最多 4 条 */

static id DKQPickBestImageURL(id list, long long wantW, long long wantH) {
    unsigned long count = DKQCount(list);
    id best = nil, bestNonImage = nil;
    long long bestScore = -1, bestNonImageScore = -1;
    int bestQ = -1;

    for (unsigned long i = 0; i < count && i < 8; i++) {
        id item = DKQIndex(list, i);
        NSString *text = DKQText(item);
        const char *utf8 = text ? [text UTF8String] : NULL;
        if (!utf8) continue;
        long long w = 0, h = 0;
        int q = 0;
        DKQParseImageInfo(utf8, &w, &h, &q);
        long long area = w * h;
        BOOL wantMatch = (wantW > 0 && wantH > 0 && w == wantW && h == wantH);
        long long score = area * 1000 + (wantMatch ? 500 : 0) + q;
        if (score > bestScore) { bestScore = score; bestQ = q; best = item; }
        if (!DKQURLIsImageExt(utf8) && score > bestNonImageScore) {
            bestNonImageScore = score;
            bestNonImage = item;
        }
    }
    id chosen = bestNonImage ?: best;
    if (!chosen || (bestNonImage ? bestNonImageScore : bestScore) <= 0) return nil;
    if (gImgPickLogBudget > 0) {
        gImgPickLogBudget--;
        DKQLog("[img] 选图 -> 面积=%lld 质量q=%d 后缀image=%d（候选 %lu）",
               (bestNonImage ? bestNonImageScore : bestScore) / 1000, bestQ,
               DKQURLIsImageExt(({ NSString *t2 = DKQText(chosen); t2 ? [t2 UTF8String] : NULL; })) ? 1 : 0,
               count);
    }
    return chosen;
}

/* 返回 [best, 其余候选...]，保证 DYYY 的"跳过 .image"逻辑仍有备选 */
static id DKQArrayWithBestFirst(id best, id source) {
    Class arrayClass = objc_getClass("NSMutableArray");
    if (!arrayClass || !best) return nil;
    id array = ((id (*)(Class, SEL))objc_msgSend)(arrayClass, sel_registerName("array"));
    if (!array) return nil;
    ((void (*)(id, SEL, id))objc_msgSend)(array, sel_registerName("addObject:"), best);
    unsigned long count = DKQCount(source);
    for (unsigned long i = 0; i < count && i < 8; i++) {
        id item = DKQIndex(source, i);
        if (!item || item == best) continue;
        ((void (*)(id, SEL, id))objc_msgSend)(array, sel_registerName("addObject:"), item);
    }
    return array;
}

static id DKQHookImgURLList(id self, SEL _cmd) {
    id value = gOrigImgURLListGetter ? ((id (*)(id, SEL))gOrigImgURLListGetter)(self, _cmd) : nil;
    if (gImgDiagBudget > 0) {
        gImgDiagBudget--;
        DKQLog("[img] 尺寸=%lldx%lld 序号=%lld",
               DKQInt(DKQValue(self, DKQKey("width"))),
               DKQInt(DKQValue(self, DKQKey("height"))),
               DKQInt(DKQValue(self, DKQKey("index"))));
        DKQLogURLStringList("urlList", value);
        id wmFree = DKQValue(self, DKQKey("watermarkFreeUrlList"));
        if (wmFree) DKQLogURLStringList("watermarkFree", wmFree);
        DKQDumpIvars(self, "albumImage");
    }
    if (!gEnabled || !gRewriteModels || !value) return value;
    long long wantW = DKQInt(DKQValue(self, DKQKey("width")));
    long long wantH = DKQInt(DKQValue(self, DKQKey("height")));
    id best = DKQPickBestImageURL(value, wantW, wantH);
    if (best) {
        id array = DKQArrayWithBestFirst(best, value);   /* 原图优先 + 其余候选兜底 */
        if (array) return array;
    }
    return value;
}

static id DKQHookImgOriginURLList(id self, SEL _cmd) {
    id value = gOrigImgOriginURLListGetter ? ((id (*)(id, SEL))gOrigImgOriginURLListGetter)(self, _cmd) : nil;
    if (gImgDiagBudget > 0) {
        gImgDiagBudget--;
        DKQLogURLStringList("originURLList", value);
    }
    return value;
}

static id DKQHookImgDownloadURLList(id self, SEL _cmd) {
    id value = gOrigImgDownloadURLListGetter ? ((id (*)(id, SEL))gOrigImgDownloadURLListGetter)(self, _cmd) : nil;
    if (gImgDiagBudget > 0) {
        gImgDiagBudget--;
        DKQLogURLStringList("downloadURLList", value);
    }
    return value;
}

static void DKQInstallImageModelHooks(void) {
    Class imgCls = objc_getClass("AWEImageAlbumImageModel");
    if (!imgCls) {
        DKQLogOnce(&gGetterHookLogged, "AWEImageAlbumImageModel 不存在，跳过图集诊断");
        return;
    }
    if (!gOrigImgURLListGetter) {
        DKQHookOwn(imgCls, "urlList", (IMP)DKQHookImgURLList, &gOrigImgURLListGetter);
    }
    if (!gOrigImgOriginURLListGetter) {
        DKQHookOwn(imgCls, "originURLList", (IMP)DKQHookImgOriginURLList, &gOrigImgOriginURLListGetter);
    }
    if (!gOrigImgDownloadURLListGetter) {
        DKQHookOwn(imgCls, "downloadURLList", (IMP)DKQHookImgDownloadURLList, &gOrigImgDownloadURLListGetter);
    }
    DKQLog("图集诊断 hook: urlList=%d origin=%d download=%d",
           gOrigImgURLListGetter ? 1 : 0, gOrigImgOriginURLListGetter ? 1 : 0,
           gOrigImgDownloadURLListGetter ? 1 : 0);
}

static void DKQInstallVideoModelHooks(void) {
    if (gOrigBitrateModelsGetter && gOrigPlayURLGetter &&
        gOrigDownloadURLGetter && gOrigBSPlayAddrGetter) return;   /* 已装好 */
    Class videoClass = objc_getClass("AWEVideoModel");
    if (!videoClass) {
        DKQLog("AWEVideoModel 不存在，跳过 getter hook");
        return;
    }
    if (!gOrigBitrateModelsGetter) {
        DKQHookOwn(videoClass, "bitrateModels", (IMP)DKQHookBitrateModels, &gOrigBitrateModelsGetter);
        if (!gOrigBitrateModelsGetter) DKQSkipInherited(videoClass, "bitrateModels", 0);
    }
    if (!gOrigPlayURLGetter) {
        DKQHookOwn(videoClass, "playURL", (IMP)DKQHookPlayURL, &gOrigPlayURLGetter);
        if (!gOrigPlayURLGetter) DKQSkipInherited(videoClass, "playURL", 0);
    }
    if (!gOrigPlayBSModelGetter) {
        DKQHookOwn(videoClass, "playBSModel", (IMP)DKQHookPlayBSModel, &gOrigPlayBSModelGetter);
        if (!gOrigPlayBSModelGetter) DKQSkipInherited(videoClass, "playBSModel", 0);
    }
    if (!gOrigDownloadURLGetter) {
        DKQHookOwn(videoClass, "downloadURL", (IMP)DKQHookDownloadURL, &gOrigDownloadURLGetter);
    }
    if (!gOrigPlayLowBitURLGetter) {
        DKQHookOwn(videoClass, "playLowBitURL", (IMP)DKQHookPlayLowBitURL, &gOrigPlayLowBitURLGetter);
    }
    if (!gOrigCoverURLGetter) {
        DKQHookOwn(videoClass, "coverURL", (IMP)DKQHookCoverURL, &gOrigCoverURLGetter);
    }
    if (!gOrigOriginCoverGetter) {
        DKQHookOwn(videoClass, "originCover", (IMP)DKQHookOriginCover, &gOrigOriginCoverGetter);
    }
    if (!gOrigH264URLGetter) {
        DKQHookOwn(videoClass, "h264URL", (IMP)DKQHookH264URL, &gOrigH264URLGetter);
    }
    if (!gOrigMediumCoverGetter) {
        DKQHookOwn(videoClass, "mediumCover", (IMP)DKQHookMediumCover, &gOrigMediumCoverGetter);
    }
    if (!gOrigThumbCoverGetter) {
        DKQHookOwn(videoClass, "thumbCover", (IMP)DKQHookThumbCover, &gOrigThumbCoverGetter);
    }
    Class bsClass = objc_getClass("AWEVideoBSModel");
    if (bsClass && !gOrigBSPlayAddrGetter) {
        DKQHookOwn(bsClass, "playAddr", (IMP)DKQHookBSPlayAddr, &gOrigBSPlayAddrGetter);
    }
    DKQLogOnce(&gGetterHookLogged,
               "getter hook: bitrateModels=%d playURL=%d playBSModel=%d dl=%d low=%d cover=%d origin=%d h264=%d med=%d thumb=%d bs=%d targetH=%lld",
               gOrigBitrateModelsGetter ? 1 : 0, gOrigPlayURLGetter ? 1 : 0,
               gOrigPlayBSModelGetter ? 1 : 0, gOrigDownloadURLGetter ? 1 : 0,
               gOrigPlayLowBitURLGetter ? 1 : 0, gOrigCoverURLGetter ? 1 : 0,
               gOrigOriginCoverGetter ? 1 : 0, gOrigH264URLGetter ? 1 : 0,
               gOrigMediumCoverGetter ? 1 : 0, gOrigThumbCoverGetter ? 1 : 0,
               gOrigBSPlayAddrGetter ? 1 : 0, gTargetHeight);
}

static void DKQInstallHooks(void) {
    if (!gKeyVideo) {
        /* P0-5：安装期一次性建立并 +1 持有，热路径不再反复新建自动释放字符串 */
        gKeyVideo = DKQKeyRetained("video");
        gKeyBitrateModels = DKQKeyRetained("bitrateModels");
        gKeyPlayAddr = DKQKeyRetained("playAddr");
        gKeyOriginURLList = DKQKeyRetained("originURLList");
        gKeyImageWidth = DKQKeyRetained("imageWidth");
        gKeyImageHeight = DKQKeyRetained("imageHeight");
        gKeyGearName = DKQKeyRetained("gearName");
        gKeyBitrate = DKQKeyRetained("bitrate");
        gKeyBitrateModelsOrigin = DKQKeyRetained("bitrateModels_origin");
        gKeyBitrateRawData = DKQKeyRetained("bitrateRawData");
        gKeyManualBitrateModels = DKQKeyRetained("manualBitrateModels");
        gKeySwitchableGears = DKQKeyRetained("switchableGears");
        gKeyManualGearType = DKQKeyRetained("manualGearType");
        gKeyWidth = DKQKeyRetained("width");
        gKeyHeight = DKQKeyRetained("height");
        gKeyIsH265 = DKQKeyRetained("isH265");
        gKeyModel = DKQKeyRetained("model");
    }

    Class play = objc_getClass("AWEPlayVideoViewController");
    Class merge = objc_getClass("AWEDPlayerViewController_Merge");

    if (play) {
        if (!gOrigBitrateP) {
            DKQHookOwn(play, "videoBitrateDidChange:resolution:bitrate:", (IMP)DKQHookBitrateP, &gOrigBitrateP);
            if (!gOrigBitrateP) DKQSkipInherited(play, "videoBitrateDidChange:resolution:bitrate:", DKQ_SKIP_BITRATE_P);
        }
        if (!gOrigModelP) {
            DKQHookOwn(play, "setModel:", (IMP)DKQHookSetModelP, &gOrigModelP);
            if (!gOrigModelP) DKQSkipInherited(play, "setModel:", DKQ_SKIP_MODEL_P);
        }
        if (!gOrigRaw) {
            DKQHookOwn(play, "_bitrateRawDataWithVideoModel:", (IMP)DKQHookRaw, &gOrigRaw);
            if (!gOrigRaw) DKQSkipInherited(play, "_bitrateRawDataWithVideoModel:", DKQ_SKIP_RAW);
        }
        if (!gOrigSetPR) {
            DKQHookOwn(play, "setPlayerResolution:completion:", (IMP)DKQHookSetPR, &gOrigSetPR);
            if (!gOrigSetPR) DKQSkipInherited(play, "setPlayerResolution:completion:", DKQ_SKIP_SET_PR);
        }
        if (!gOrigSetMR) {
            DKQHookOwn(play, "setManualResolution:completion:", (IMP)DKQHookSetMR, &gOrigSetMR);
            if (!gOrigSetMR) DKQSkipInherited(play, "setManualResolution:completion:", DKQ_SKIP_SET_MR);
        }
        if (!gOrigSetTT) {
            DKQHookOwn(play, "setTTVideoEngineResolutionType:", (IMP)DKQHookSetTT, &gOrigSetTT);
            if (!gOrigSetTT) DKQSkipInherited(play, "setTTVideoEngineResolutionType:", DKQ_SKIP_SET_TT);
        }
    }

    if (merge) {
        if (!gOrigBitrateM) {
            DKQHookOwn(merge, "videoBitrateDidChange:resolution:bitrate:", (IMP)DKQHookBitrateM, &gOrigBitrateM);
            if (!gOrigBitrateM) DKQSkipInherited(merge, "videoBitrateDidChange:resolution:bitrate:", DKQ_SKIP_BITRATE_M);
        }
        if (!gOrigModelM) {
            DKQHookOwn(merge, "setModel:", (IMP)DKQHookSetModelM, &gOrigModelM);
            if (!gOrigModelM) DKQSkipInherited(merge, "setModel:", DKQ_SKIP_MODEL_M);
        }
        if (!gOrigModelM2) {
            DKQHookOwn(merge, "updateWithPlayerModel:", (IMP)DKQHookUpdateModelM, &gOrigModelM2);
            if (!gOrigModelM2) DKQSkipInherited(merge, "updateWithPlayerModel:", DKQ_SKIP_MODEL_M2);
        }
        if (!gOrigPlay) {
            DKQHookOwn(merge, "play", (IMP)DKQHookPlay, &gOrigPlay);
            if (!gOrigPlay) DKQSkipInherited(merge, "play", DKQ_SKIP_PLAY);
        }
    }

    DKQInstallVideoModelHooks();   /* v16：放在 gKey* 初始化之后 */
    DKQInstallImageModelHooks();   /* v27：图集图片诊断 */
}

/* ---------------- 线程 ---------------- */
static void *DKQWorker(void *argument) {
    (void)argument;
    usleep(300000);   /* 等 Foundation/ObjC 就绪，避免初始化顺序问题 */

    @autoreleasepool {   /* M12：裸 pthread 上没有自动释放池，启动段对象会无界泄漏 */
        if (gLogPath[0]) {
            void *fp = fopen(gLogPath, "a");
            if (fp) {
                fprintf(fp, "\n==== DYGEARQ 启动 ====\n");
                fclose(fp);
            }
        }
        DKQLoadConfig();
        DKQLog("conf=%s enabled=%d mode=%d engine=%d rewrite=%d log=%d verbose=%d",
               gConfPath, gEnabled, gMode, gEngine, gRewrite, gLog, gVerbose);
        DKQLog("classes: play=%p merge=%p engine=%p",
               (void *)objc_getClass("AWEPlayVideoViewController"),
               (void *)objc_getClass("AWEDPlayerViewController_Merge"),
               (void *)objc_getClass("TTVideoEngine"));
    }

    for (;;) {
        @autoreleasepool {   /* M12：每轮安装/配置解析产生的自动释放对象在轮末回收 */
            DKQLoadConfig();
            DKQInstallHooks();
        }
        usleep(500000);
    }
    return NULL;
}

__attribute__((constructor))
static void DKQStart(void) {
    if (gInited) return;
    gInited = 1;

    const char *home = getenv("HOME");
    const char *tmp = getenv("TMPDIR");
    if (!home || !home[0]) home = DKQDirPath(DKQCallFoundation("NSHomeDirectory"));
    if (!tmp || !tmp[0]) tmp = DKQDirPath(DKQCallFoundation("NSTemporaryDirectory"));
    if (home && home[0]) {
        /* P2-4：snprintf 返回"本应写入长度"，>= 缓冲区就是被截断；
           截断会得到"合法但错误"的路径，宁可不写日志也不要写错目录。 */
        int n = snprintf(gConfPath, sizeof(gConfPath), "%s/Documents/DYGEARQ.conf", home);
        if (n <= 0 || (size_t)n >= sizeof(gConfPath)) gConfPath[0] = 0;
        n = snprintf(gLogPath, sizeof(gLogPath), "%s/Documents/DYGEARQ.log", home);
        if (n <= 0 || (size_t)n >= sizeof(gLogPath)) gLogPath[0] = 0;
    }
    if (tmp && tmp[0]) {
        int n = snprintf(gTmpLogPath, sizeof(gTmpLogPath), "%s/DYGEARQ.log", tmp);
        if (n <= 0 || (size_t)n >= sizeof(gTmpLogPath)) gTmpLogPath[0] = 0;
    }

    /* 启动标记：constructor 里直接写，证明 dylib 已被加载 */
    if (gTmpLogPath[0]) {
        void *fp = fopen(gTmpLogPath, "a");
        if (fp) { fprintf(fp, "==== DYGEARQ loaded (tmp marker) ====\n"); fclose(fp); }
    }
    if (gLogPath[0]) {
        void *fp = fopen(gLogPath, "a");
        if (fp) { fprintf(fp, "==== DYGEARQ loaded (docs marker) ====\n"); fclose(fp); }
    }

    /* P3-1：pthread_t 是 8 字节指针类型，用 unsigned long 存是类型双关；
       线程创建失败原来完全静默，这里补一条日志。 */
    pthread_t tid = 0;
    int rc = pthread_create(&tid, NULL, DKQWorker, NULL);
    if (rc != 0) DKQLog("pthread_create 失败 rc=%d（本次不会产生任何日志）", rc);
}

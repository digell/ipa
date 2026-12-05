//
//  LYRegionTweak.m
//  灵映 3.7 五项功能改造 tweak
//
//  目标进程：stockshelper（注入到 SpringBoard 的增强进程）
//  依赖：仅 Objective-C runtime + Foundation + UIKit（不依赖 CydiaSubstrate，适配纯 TrollStore）
//
//  改造内容：
//    1. 识图/识色/识字选择框：禁用双指等比例缩放，启用自由（非等比）四角缩放
//    2. "找到后的操作"：暴露 双击 / 长按 / 点一下 三种
//    3. 不操作时记录选区坐标，下一步添加点击任务自动传参
//    4. 条件内外动作跨层拖动
//    5. OCR 结果捕获：存入文本变量 + 写入日志 + 同步到剪贴板（供"插入文本/粘贴"动作原样调用）
//
//  编译：见 build_on_mac.sh
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <unistd.h>

#pragma mark - 状态日志（用于确认 tweak 是否在 helper 进程内成功加载）
// 用户可用文件管理器查看此文件，判断启动服务问题是否与 tweak 相关
static NSString * const LYStatusLogPath = @"/var/mobile/Library/Caches/com.zjx.zxtouch.ly_tweak_status.log";
static void LYStatusLog(NSString *msg) {
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    [fmt setDateFormat:@"HH:mm:ss"];
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:[NSDate date]], msg];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:LYStatusLogPath]) {
        [line writeToFile:LYStatusLogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:LYStatusLogPath];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    }
}

#pragma mark - 防御式 swizzle 工具

static void LYSwizzle(Class cls, SEL origSel, SEL newSel) {
    if (!cls) return;
    Method orig = class_getInstanceMethod(cls, origSel);
    Method newM = class_getInstanceMethod(cls, newSel);
    if (!orig || !newM) return;
    if (class_addMethod(cls, origSel,
                        method_getImplementation(newM),
                        method_getTypeEncoding(newM))) {
        // origSel 来自父类：本地已加入我们的实现，
        // 把 newSel 换成父类原实现，保证 hook 里调用 ly_xxx 命中原逻辑而非递归自身
        class_replaceMethod(cls, newSel,
                            method_getImplementation(orig),
                            method_getTypeEncoding(orig));
    } else {
        method_exchangeImplementations(orig, newM);
    }
}

// 判断对象中某个 BOOL ivar 的当前值（按方法名取值，避免直接访问 ivar 偏移）
static BOOL LYBool(id obj, NSString *getter) {
    SEL s = NSSelectorFromString(getter);
    if (![obj respondsToSelector:s]) return NO;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:
                         [obj methodSignatureForSelector:s]];
    [inv setSelector:s];
    [inv invokeWithTarget:obj];
    BOOL v = NO;
    [inv getReturnValue:&v];
    return v;
}

#pragma mark - 全局坐标槽（需求三）

// 进程内静态变量即可；helper 内选区与点击编辑器处于同一进程
static CGPoint kLYLastMatchPoint = {0.0, 0.0};
static BOOL   kLYHasLastMatchPoint = NO;

static NSString * const LYCoordKey = @"com.zjx.zxtouch.lyLastMatchCoordinate";

static void LYStoreMatchPoint(CGPoint p) {
    kLYLastMatchPoint = p;
    kLYHasLastMatchPoint = YES;
    // 持久化一份，防止对象重建；同一 helper 进程内用 NSUserDefaults 足够
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:NSStringFromCGPoint(p) forKey:LYCoordKey];
    [ud synchronize];
}

static CGPoint LYReadMatchPoint(BOOL *has) {
    if (kLYHasLastMatchPoint) {
        if (has) *has = YES;
        return kLYLastMatchPoint;
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *s = [ud objectForKey:LYCoordKey];
    if (s.length) {
        if (has) *has = YES;
        return CGPointFromString(s);
    }
    if (has) *has = NO;
    return CGPointZero;
}

// 操作类型（需求二）：0=点一下 1=双击 2=长按 3=不操作
static NSInteger kLYSuccessActionType = 0;
static NSString * const LYActionTypeKey = @"com.zjx.zxtouch.lySuccessActionType";
static void LYStoreActionType(NSInteger t) {
    kLYSuccessActionType = t;
    [[NSUserDefaults standardUserDefaults] setInteger:t forKey:LYActionTypeKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
static NSInteger LYReadActionType(void) {
    NSInteger t = [[NSUserDefaults standardUserDefaults] integerForKey:LYActionTypeKey];
    return t;
}

#pragma mark - 需求一：选择框非等比 + 右下角把手

// 禁用双指缩放的命中判断
static BOOL ly_canBeginPinchAtRootPoint(id self, SEL _cmd, CGPoint p, UIView *root) {
    return NO;
}

// 禁用双指缩放的实际缩放回调
static void ly_hudPinchWithScale(id self, SEL _cmd, CGFloat scale) {
    // no-op
}
static void ly_pinchWithScale(id self, SEL _cmd, CGFloat scale) {
    // no-op
}

// 强制宽高比锁定关闭 → 允许不等比例框选
static BOOL ly_aspectLockEnabled(id self, SEL _cmd) {
    return NO;
}

// 彻底解除等比约束（双保险）
static void ly_applyAspectLock(id self, SEL _cmd, CGRect r, NSInteger edge, CGFloat ratio) {
    // no-op：不施加等比约束
}

#pragma mark - 需求二：找到后的操作（双击/长按/不操作）

// 让"是否含成功点击"的判断兼容三种操作
static BOOL ly_actionHasMatchCenterSuccessTap(id self, SEL _cmd, id action) {
    NSInteger t = LYReadActionType();
    return t != 3; // 只有"不操作"才返回 NO
}

// 模式支持判断：全部放行
static BOOL ly_modeSupportsSuccessTap(id self, SEL _cmd) {
    return YES;
}

// 更新按钮标题：循环显示三种操作
static void ly_updateSuccessTapButton(id self, SEL _cmd) {
    // 先调用原实现刷新基础状态
    SEL orig = NSSelectorFromString(@"ly_updateSuccessTapButton");
    if ([self respondsToSelector:orig]) {
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:
                             [self methodSignatureForSelector:orig]];
        [inv setSelector:orig];
        [inv invokeWithTarget:self];
    }
    // 再覆盖标题
    id btn = nil;
    SEL gb = NSSelectorFromString(@"successTapButton");
    if ([self respondsToSelector:gb]) {
        NSInvocation *gi = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:gb]];
        [gi setSelector:gb];
        [gi invokeWithTarget:self];
        __unsafe_unretained id tmp = nil;
        [gi getReturnValue:&tmp];
        btn = tmp;
    }
    if ([btn isKindOfClass:[UIButton class]]) {
        NSArray *titles = @[@"找到后：点一下", @"找到后：双击", @"找到后：长按", @"找到后：不操作（记录坐标）"];
        NSInteger t = LYReadActionType();
        if (t < 0 || t >= (NSInteger)titles.count) t = 0;
        [(UIButton *)btn setTitle:titles[t] forState:UIControlStateNormal];
    }
}

// 点击按钮时循环切换操作类型
static void ly_performButton(id self, SEL _cmd, id button) {
    // 判断是否成功点击按钮
    id successBtn = nil;
    SEL gb = NSSelectorFromString(@"successTapButton");
    if ([self respondsToSelector:gb]) {
        NSInvocation *gi = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:gb]];
        [gi setSelector:gb];
        [gi invokeWithTarget:self];
        __unsafe_unretained id tmp = nil;
        [gi getReturnValue:&tmp];
        successBtn = tmp;
    }
    if (button == successBtn) {
        NSInteger t = LYReadActionType();
        t = (t + 1) % 4;
        LYStoreActionType(t);
        // 刷新标题
        [self performSelector:NSSelectorFromString(@"updateSuccessTapButton")];
        return; // 不调用原实现，避免原逻辑只做"点一下"
    }
    // 其他按钮走原实现
    SEL orig = NSSelectorFromString(@"ly_performButton");
    if ([self respondsToSelector:orig]) {
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:orig]];
        [inv setSelector:orig];
        __unsafe_unretained id arg = button;
        [inv setArgument:&arg atIndex:2];
        [inv invokeWithTarget:self];
    }
}

// 把操作类型写入动作字典
static void ly_applySemanticFieldsToAction(id self, SEL _cmd, NSMutableDictionary *action) {
    // 先调用原实现
    SEL orig = NSSelectorFromString(@"ly_applySemanticFieldsToAction:");
    if ([self respondsToSelector:orig] && [action isKindOfClass:[NSMutableDictionary class]]) {
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:orig]];
        [inv setSelector:orig];
        __unsafe_unretained id arg = action;
        [inv setArgument:&arg atIndex:2];
        [inv invokeWithTarget:self];
    }
    NSInteger t = LYReadActionType();
    NSString *type = nil;
    if (t == 1) type = @"doubleTap";
    else if (t == 2) type = @"longPress";
    else if (t == 3) type = @"none";
    if (type && [action isKindOfClass:[NSMutableDictionary class]]) {
        action[@"tapTarget"] = type;
        NSMutableArray *success = [NSMutableArray arrayWithArray:action[@"successActions"] ?: @[]];
        [success addObject:type];
        action[@"successActions"] = success;
    }
}

#pragma mark - 需求三：坐标记录与传参

// 选区确认时记录坐标
static void ly_confirmSelection(id self, SEL _cmd) {
    NSInteger t = LYReadActionType();
    if (t == 3) {
        // 不操作 → 取选区中心，换算屏幕坐标后记录
        CGRect selRect = CGRectZero;
        SEL gs = NSSelectorFromString(@"selectionRect");
        if ([self respondsToSelector:gs]) {
            NSInvocation *gi = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:gs]];
            [gi setSelector:gs];
            [gi invokeWithTarget:self];
            [gi getReturnValue:&selRect];
        }
        CGPoint center = CGPointMake(CGRectGetMidX(selRect), CGRectGetMidY(selRect));
        LYStoreMatchPoint(center);
        NSLog(@"[LY] 记录识图坐标: %@", NSStringFromCGPoint(center));
    }
    // 调用原实现
    SEL orig = NSSelectorFromString(@"ly_confirmSelection");
    if ([self respondsToSelector:orig]) {
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:orig]];
        [inv setSelector:orig];
        [inv invokeWithTarget:self];
    }
}

// 点击坐标编辑器构建动作时自动传参
static void ly_buildAction(id self, SEL _cmd) {
    SEL orig = NSSelectorFromString(@"ly_buildAction");
    if ([self respondsToSelector:orig]) {
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:orig]];
        [inv setSelector:orig];
        [inv invokeWithTarget:self];
    }
    BOOL has = NO;
    CGPoint p = LYReadMatchPoint(&has);
    if (!has) return;
    // 若当前点仍是默认值（左上角 0,0），则自动填入上一步坐标
    CGPoint cur = CGPointZero;
    SEL gp = NSSelectorFromString(@"point");
    if ([self respondsToSelector:gp]) {
        NSInvocation *gi = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:gp]];
        [gi setSelector:gp];
        [gi invokeWithTarget:self];
        [gi getReturnValue:&cur];
    }
    if (CGPointEqualToPoint(cur, CGPointZero)) {
        SEL sp = NSSelectorFromString(@"setPoint:");
        if ([self respondsToSelector:sp]) {
            NSInvocation *si = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:sp]];
            [si setSelector:sp];
            [si setArgument:&p atIndex:2];
            [si invokeWithTarget:self];
        }
        NSLog(@"[LY] 自动传入上一步坐标: %@", NSStringFromCGPoint(p));
    }
}

#pragma mark - 需求四：条件内外动作跨层拖动

// 通过 getter 方法读取（优先）或 ivar 兜底
static id LYCall(id obj, NSString *selName) {
    SEL s = NSSelectorFromString(selName);
    if (![obj respondsToSelector:s]) return nil;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[obj methodSignatureForSelector:s]];
    [inv setSelector:s];
    [inv invokeWithTarget:obj];
    __unsafe_unretained id ret = nil;
    [inv getReturnValue:&ret];
    return ret;
}
static NSInteger LYIntCall(id obj, NSString *selName) {
    SEL s = NSSelectorFromString(selName);
    if (![obj respondsToSelector:s]) return NSNotFound;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[obj methodSignatureForSelector:s]];
    [inv setSelector:s];
    [inv invokeWithTarget:obj];
    NSInteger v = NSNotFound;
    [inv getReturnValue:&v];
    return v;
}
static void LYSetInt(id obj, NSString *selName, NSInteger v) {
    SEL s = NSSelectorFromString(selName);
    if (![obj respondsToSelector:s]) return;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[obj methodSignatureForSelector:s]];
    [inv setSelector:s];
    [inv setArgument:&v atIndex:2];
    [inv invokeWithTarget:obj];
}

// 跨层移动：当原生同层移动越界时，把动作搬到父层/子层
static void ly_moveSelectedActionByOffset(id self, SEL _cmd, NSInteger offset) {
    // 全部用已确认存在的 getter 方法：actions / selectedIndex / setSelectedIndex:
    NSMutableArray *actions = LYCall(self, @"actions");
    NSInteger sel = LYIntCall(self, @"selectedIndex");
    NSInteger count = actions ? (NSInteger)actions.count : 0;

    // 情况 A：同层内可移动 → 交给原实现
    NSInteger target = sel + offset;
    if (sel != NSNotFound && count >= 2 && target >= 0 && target < count) {
        SEL orig = NSSelectorFromString(@"ly_moveSelectedActionByOffset:");
        if ([self respondsToSelector:orig]) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:orig]];
            [inv setSelector:orig];
            [inv setArgument:&offset atIndex:2];
            [inv invokeWithTarget:self];
        }
        return;
    }

    // 情况 B：向上越界（条件内 → 条件外/父层）
    if (sel != NSNotFound && target < 0 && actions.count > 0) {
        id action = actions[(NSUInteger)sel];
        SEL pop = NSSelectorFromString(@"popNestLevel");
        if ([self respondsToSelector:pop]) {
            [actions removeObjectAtIndex:(NSUInteger)sel];
            [self performSelector:pop];
            NSMutableArray *parent = LYCall(self, @"actions"); // pop 后 actions 指向父层
            if (parent) {
                // 插入到父层末尾（若需紧跟原条件节点，可在此调整索引）
                [parent addObject:action];
                LYSetInt(self, @"setSelectedIndex:", (NSInteger)(parent.count - 1));
            }
            [self performSelector:NSSelectorFromString(@"reloadActionList")];
            [self performSelector:NSSelectorFromString(@"relayoutActionRows")];
            NSLog(@"[LY] 动作已从子层移到父层");
            return;
        }
    }

    // 情况 C：向下越界（条件外 → 条件内）
    // 只有当当前选中项本身是条件/循环节点时才有子层可进入
    if (sel != NSNotFound && target >= count && sel < count) {
        id node = actions[(NSUInteger)sel];
        NSDictionary *d = [node isKindOfClass:[NSDictionary class]] ? node : nil;
        NSString *childKey = nil, *title = nil;
        if (d[@"thenActions"] || d[@"if"])      { childKey = @"thenActions"; title = @"条件成立"; }
        else if (d[@"elseActions"])             { childKey = @"elseActions"; title = @"条件不成立"; }
        else if (d[@"actions"])                 { childKey = @"actions";     title = @"循环"; }
        if (childKey) {
            SEL enter = NSSelectorFromString(@"enterChildListAtIndex:childKey:title:");
            if ([self respondsToSelector:enter]) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:[self methodSignatureForSelector:enter]];
                [inv setSelector:enter];
                NSInteger idx = sel;
                __unsafe_unretained id k = childKey;
                __unsafe_unretained id t = title;
                [inv setArgument:&idx atIndex:2];
                [inv setArgument:&k atIndex:3];
                [inv setArgument:&t atIndex:4];
                [inv invokeWithTarget:self];
                NSLog(@"[LY] 已进入子层: %@", childKey);
                return;
            }
        }
    }

    // 其余情况静默忽略，保持原行为
}

#pragma mark - 需求五：OCR 结果可见化 + 文本变量传参

// 设计说明（对齐原逻辑）：
//   helper 的执行器本来就有"命名计数器"机制：
//     ZXExecutorSessionCounterSet(NSString *key, long value) / ZXExecutorSessionCounterGet(NSString *key)
//   全局字典位于 0x10011a9a0，按 key 存数字。OCR 识别文本是字符串，塞不进 long，
//   因此这里建立一个平行的文本变量字典，key 命名沿用同一套思路。
//   同时把文本同步到系统剪贴板——灵映原生就有"插入文本 / 从剪贴板粘贴"动作，
//   下一步动作选"粘贴"即可拿到 OCR 内容，这是改动最小、最贴合原逻辑的传参方式。

static NSString * const LYOCRTextVarName  = @"ocr";        // 默认变量名：{ocr}
static NSString * const LYOCRLastVarName  = @"ocr_last";   // 最近一次识别结果
static NSString * const LYOCRLogPath      = @"/var/mobile/Library/Caches/com.zjx.zxtouch.ly_ocr_result.log";

static NSMutableDictionary<NSString *, NSString *> *LYTextVarsStore(void) {
    static NSMutableDictionary<NSString *, NSString *> *store = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        store = [NSMutableDictionary dictionary];
    });
    return store;
}

// 公开给同进程内其他 hook 使用：读取文本变量
static NSString *LYReadTextVar(NSString *name) {
    if (name.length == 0) name = LYOCRTextVarName;
    @synchronized (LYTextVarsStore()) {
        return LYTextVarsStore()[name];
    }
}

// 把任意 OCR 返回值归一化成字符串
// recognize: 实际返回一个 NSMutableString；兼容 NSArray<NSString/NSDictionary> 形式
static NSString *LYNormalizeOCRResult(id result) {
    if ([result isKindOfClass:[NSString class]]) {
        return (NSString *)result;
    }
    if ([result isKindOfClass:[NSArray class]]) {
        NSMutableString *joined = [NSMutableString string];
        for (id item in (NSArray *)result) {
            NSString *piece = nil;
            if ([item isKindOfClass:[NSString class]]) {
                piece = (NSString *)item;
            } else if ([item isKindOfClass:[NSDictionary class]]) {
                id candidate = item[@"text"] ?: item[@"string"] ?: item[@"value"];
                if ([candidate isKindOfClass:[NSString class]]) piece = (NSString *)candidate;
            }
            if (piece.length) {
                if (joined.length) [joined appendString:@"\n"];
                [joined appendString:piece];
            }
        }
        return joined.length ? joined : nil;
    }
    return nil;
}

// 追加写日志：用户可直接用文本编辑器看到识别内容
static void LYAppendOCRLog(NSString *text) {
    if (text.length == 0) return;
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    [fmt setDateFormat:@"yyyy-MM-dd HH:mm:ss"];
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:[NSDate date]], text];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:LYOCRLogPath]) {
        [line writeToFile:LYOCRLogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:LYOCRLogPath];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    }
}

// 同步到剪贴板：供灵映原生"插入文本 / 从剪贴板粘贴"动作直接传参
static void LYCopyTextToPasteboard(NSString *text) {
    if (text.length == 0) return;
    Class pbClass = objc_getClass("UIPasteboard");
    if (![pbClass respondsToSelector:@selector(generalPasteboard)]) return;
    id pb = [pbClass performSelector:@selector(generalPasteboard)];
    if ([pb respondsToSelector:@selector(setString:)]) {
        [pb performSelector:@selector(setString:) withObject:text];
    }
}

// 保存原始 recognize: IMP（用 method_setImplementation 直接替换，避免 swizzle 递归）
typedef id (*LYRecognizeIMP)(id, SEL, NSError **);
static LYRecognizeIMP LYOriginalRecognize = NULL;

static id ly_recognize(id self, SEL _cmd, NSError **error) {
    id result = nil;
    if (LYOriginalRecognize) {
        result = LYOriginalRecognize(self, _cmd, error);
    }

    NSString *text = LYNormalizeOCRResult(result);
    if (text.length) {
        @synchronized (LYTextVarsStore()) {
            LYTextVarsStore()[LYOCRTextVarName] = text;
            LYTextVarsStore()[LYOCRLastVarName] = text;
        }
        LYAppendOCRLog(text);
        LYCopyTextToPasteboard(text);
        NSLog(@"[LY] OCR 结果已捕获 (%lu 字符): %@", (unsigned long)text.length,
              [text substringToIndex:MIN((NSUInteger)80, text.length)]);
    } else if (error && *error) {
        NSString *msg = [NSString stringWithFormat:@"OCR 失败: %@", [*error localizedDescription]];
        LYAppendOCRLog(msg);
    }
    return result;
}

#pragma mark - 注入入口

// 真正安装 hooks。延迟到 helper 启动完成后调用，避免 constructor 阶段
// ObjC 类尚未注册 / class_addMethod 传入 Nil 造成 helper 启动即崩溃
// （表现为“启动触摸服务按钮无反应”）。
static void LYInstallHooks(void) {
    @autoreleasepool {
        // 防御：关键类全部就绪才继续，否则稍后重试（最多重试若干次）
        if (!objc_getClass("ZXHUDRegionPicker") ||
            !objc_getClass("ZXHUDCoordinatePicker") ||
            !objc_getClass("ZXScriptEditorUI") ||
            !objc_getClass("VKOcrManager")) {
            LYStatusLog(@"关键类尚未注册，0.3s 后重试");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ LYInstallHooks(); });
            return;
        }
        LYStatusLog(@"开始安装 hooks");

        // ---- 需求一 ----
        Class region = objc_getClass("ZXHUDRegionPicker");
        class_addMethod(region, NSSelectorFromString(@"ly_canBeginPinchAtRootPoint:inRootView:"),
                        (IMP)ly_canBeginPinchAtRootPoint, "B@:CG");
        LYSwizzle(region,
                  NSSelectorFromString(@"canBeginPinchAtRootPoint:inRootView:"),
                  NSSelectorFromString(@"ly_canBeginPinchAtRootPoint:inRootView:"));

        class_addMethod(region, NSSelectorFromString(@"ly_pinchWithScale:"),
                        (IMP)ly_pinchWithScale, "v@:d");
        LYSwizzle(region, NSSelectorFromString(@"pinchWithScale:"),
                  NSSelectorFromString(@"ly_pinchWithScale:"));

        class_addMethod(region, NSSelectorFromString(@"ly_hudPinchWithScale:"),
                        (IMP)ly_hudPinchWithScale, "v@:d");
        LYSwizzle(region, NSSelectorFromString(@"hudPinchWithScale:"),
                  NSSelectorFromString(@"ly_hudPinchWithScale:"));

        class_addMethod(region, NSSelectorFromString(@"ly_aspectLockEnabled"),
                        (IMP)ly_aspectLockEnabled, "B@:");
        LYSwizzle(region, NSSelectorFromString(@"aspectLockEnabled"),
                  NSSelectorFromString(@"ly_aspectLockEnabled"));

        class_addMethod(region, NSSelectorFromString(@"ly_applyAspectLock:edge:referenceRatio:"),
                        (IMP)ly_applyAspectLock, "v@:Cqd");
        LYSwizzle(region, NSSelectorFromString(@"applyAspectLock:edge:referenceRatio:"),
                  NSSelectorFromString(@"ly_applyAspectLock:edge:referenceRatio:"));

        // ---- 需求二 ----
        class_addMethod(region, NSSelectorFromString(@"ly_actionHasMatchCenterSuccessTap:"),
                        (IMP)ly_actionHasMatchCenterSuccessTap, "B@:@");
        LYSwizzle(region, NSSelectorFromString(@"actionHasMatchCenterSuccessTap:"),
                  NSSelectorFromString(@"ly_actionHasMatchCenterSuccessTap:"));

        class_addMethod(region, NSSelectorFromString(@"ly_modeSupportsSuccessTap"),
                        (IMP)ly_modeSupportsSuccessTap, "B@:");
        LYSwizzle(region, NSSelectorFromString(@"modeSupportsSuccessTap"),
                  NSSelectorFromString(@"ly_modeSupportsSuccessTap"));

        class_addMethod(region, NSSelectorFromString(@"ly_updateSuccessTapButton"),
                        (IMP)ly_updateSuccessTapButton, "v@:");
        LYSwizzle(region, NSSelectorFromString(@"updateSuccessTapButton"),
                  NSSelectorFromString(@"ly_updateSuccessTapButton"));

        class_addMethod(region, NSSelectorFromString(@"ly_performButton:"),
                        (IMP)ly_performButton, "v@:@");
        LYSwizzle(region, NSSelectorFromString(@"performButton:"),
                  NSSelectorFromString(@"ly_performButton:"));

        class_addMethod(region, NSSelectorFromString(@"ly_applySemanticFieldsToAction:"),
                        (IMP)ly_applySemanticFieldsToAction, "v@:@");
        LYSwizzle(region, NSSelectorFromString(@"applySemanticFieldsToAction:"),
                  NSSelectorFromString(@"ly_applySemanticFieldsToAction:"));

        // ---- 需求三 ----
        class_addMethod(region, NSSelectorFromString(@"ly_confirmSelection"),
                        (IMP)ly_confirmSelection, "v@:");
        LYSwizzle(region, NSSelectorFromString(@"confirmSelection"),
                  NSSelectorFromString(@"ly_confirmSelection"));

        Class coord = objc_getClass("ZXHUDCoordinatePicker");
        class_addMethod(coord, NSSelectorFromString(@"ly_buildAction"),
                        (IMP)ly_buildAction, "v@:");
        LYSwizzle(coord, NSSelectorFromString(@"buildAction"),
                  NSSelectorFromString(@"ly_buildAction"));

        // ---- 需求四 ----
        Class editor = objc_getClass("ZXScriptEditorUI");
        class_addMethod(editor, NSSelectorFromString(@"ly_moveSelectedActionByOffset:"),
                        (IMP)ly_moveSelectedActionByOffset, "v@:q");
        LYSwizzle(editor, NSSelectorFromString(@"moveSelectedActionByOffset:"),
                  NSSelectorFromString(@"ly_moveSelectedActionByOffset:"));

        // ---- 需求五：OCR 结果捕获 ----
        Class ocr = objc_getClass("VKOcrManager");
        if (ocr) {
            SEL recognizeSel = NSSelectorFromString(@"recognize:");
            Method rm = class_getInstanceMethod(ocr, recognizeSel);
            if (rm) {
                LYOriginalRecognize = (LYRecognizeIMP)method_getImplementation(rm);
                method_setImplementation(rm, (IMP)ly_recognize);
            }
        }
        LYStatusLog(@"hooks 安装完成");
    }
}

// ============================================================================
// dylib 加载入口 —— 纯 C，零 ObjC / Foundation 调用
// ----------------------------------------------------------------------------
// 关键：helper 是通过 posix_spawn 拉起的辅助进程，不是标准 UIApplication 启动流程。
// dylib 的 constructor 在 dyld 加载期（main 之前）执行，此时若触碰
// @autoreleasepool / Foundation / ObjC 异常 / libdispatch，都可能因 runtime
// 尚未就绪而直接崩溃，表现为「触摸服务按钮毫无反应、App 不崩」。
// weak 加载只救「文件打不开」，救不了「加载成功后 constructor 崩溃」。
//
// 因此 constructor 只做一件事：用最底层的 pthread_create 起一个线程。
// pthread / libSystem 在 dyld 加载期绝对可用。新线程 sleep 1.5 秒后
// （此时 main 已执行、ObjC runtime 完全就绪）再执行 ObjC hook 安装工作。
// ============================================================================

static void *LYDeferredInstallThread(void *ctx) {
    (void)ctx;
    usleep(1500000);  // 1.5s，等 helper 完全启动、ObjC runtime 就绪
    @autoreleasepool {
        LYStatusLog(@"tweak dylib 已加载（pthread 延迟安装）");
        @try {
            LYInstallHooks();
        } @catch (NSException *e) {
            LYStatusLog([NSString stringWithFormat:@"hooks 安装异常（已忽略）: %@", [e reason]]);
        }
    }
    return NULL;
}

__attribute__((constructor)) static void LYInit(void) {
    // 仅调用 libSystem 的纯 C API（pthread_create），不触碰任何 ObjC / Foundation / libdispatch
    pthread_t tid;
    pthread_create(&tid, NULL, LYDeferredInstallThread, NULL);
    pthread_detach(tid);
}

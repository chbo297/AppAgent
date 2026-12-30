#import "AppAgentMethodHook.h"
#import <CoreGraphics/CoreGraphics.h>
#import <float.h>
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>
#if __has_include(<UIKit/UIKit.h>)
#import <UIKit/UIKit.h>
#define APPAGENT_HOOK_HAS_UIKIT 1
#endif

static NSString *const HookAliasPrefix = @"__appagent_orig_";

static BOOL HookFail(NSError **error, NSString *message) {
    if (error) {
        *error = [NSError errorWithDomain:@"AppAgentMethodHook"
                                     code:1
                                 userInfo:@{
                                     NSLocalizedDescriptionKey: message
                                 }];
    }
    return NO;
}

// MARK: - 类型编码与装箱

static const char *SkipQualifiers(const char *type) {
    while (type && *type && strchr("rnNoORV", *type)) {
        type++;
    }
    return type ?: "";
}

static NSUInteger TypeSize(const char *type) {
    NSUInteger size = 0;
    NSGetSizeAndAlignment(type, &size, NULL);
    return size;
}

static NSDictionary *BoxStruct(const void *bytes, const char *type) {
    if (strcmp(type, @encode(CGRect)) == 0) {
        CGRect rect = *(const CGRect *)bytes;
        return @{
            @"x": @(rect.origin.x),
            @"y": @(rect.origin.y),
            @"width": @(rect.size.width),
            @"height": @(rect.size.height)
        };
    }
    if (strcmp(type, @encode(CGPoint)) == 0) {
        CGPoint point = *(const CGPoint *)bytes;
        return @{
            @"x": @(point.x),
            @"y": @(point.y)
        };
    }
    if (strcmp(type, @encode(CGSize)) == 0) {
        CGSize size = *(const CGSize *)bytes;
        return @{
            @"width": @(size.width),
            @"height": @(size.height)
        };
    }
#if APPAGENT_HOOK_HAS_UIKIT
    if (strcmp(type, @encode(UIEdgeInsets)) == 0) {
        UIEdgeInsets insets = *(const UIEdgeInsets *)bytes;
        return @{
            @"top": @(insets.top),
            @"left": @(insets.left),
            @"bottom": @(insets.bottom),
            @"right": @(insets.right)
        };
    }
#endif
    if (strcmp(type, @encode(NSRange)) == 0) {
        NSRange range = *(const NSRange *)bytes;
        return @{
            @"location": @(range.location),
            @"length": @(range.length)
        };
    }
    return nil;
}

/// 按类型编码装箱；不支持的类型返回 nil，由调用方换成 NSNull。
static id BoxValue(const void *bytes, const char *rawType) {
    const char *type = SkipQualifiers(rawType);
    switch (*type) {
        case '@':
        case '#': {
            __unsafe_unretained id object = *(__unsafe_unretained id const *)bytes;
            return object ?: [NSNull null];
        }
        case ':': {
            SEL selector = *(const SEL *)bytes;
            return selector ? NSStringFromSelector(selector) : [NSNull null];
        }
        case 'c': return @(*(const signed char *)bytes);
        case 'C': return @(*(const unsigned char *)bytes);
        case 's': return @(*(const short *)bytes);
        case 'S': return @(*(const unsigned short *)bytes);
        case 'i': return @(*(const int *)bytes);
        case 'I': return @(*(const unsigned int *)bytes);
        case 'l': return @(*(const long *)bytes);
        case 'L': return @(*(const unsigned long *)bytes);
        case 'q': return @(*(const long long *)bytes);
        case 'Q': return @(*(const unsigned long long *)bytes);
        case 'f': return @(*(const float *)bytes);
        case 'd': return @(*(const double *)bytes);
        case 'B': return @(*(const bool *)bytes);
        case '{': return BoxStruct(bytes, type);
        default: return nil;
    }
}
static BOOL NumberField(NSDictionary *dictionary, NSString *key, double *out) {
    id value = dictionary[key];
    if (![value isKindOfClass:[NSNumber class]]) {
        return NO;
    }
    *out = [value doubleValue];
    return isfinite(*out);
}

static NSString *UnboxStruct(id value, const char *type, void *out) {
    if (![value isKindOfClass:[NSDictionary class]]) {
        return @"expects an object with named fields such as x, y, width, height";
    }
    NSDictionary *dictionary = value;
    double a = 0, b = 0, c = 0, d = 0;
    if (strcmp(type, @encode(CGRect)) == 0) {
        if (!NumberField(dictionary, @"x", &a) || !NumberField(dictionary, @"y", &b)
            || !NumberField(dictionary, @"width", &c) || !NumberField(dictionary, @"height", &d)) {
            return @"CGRect needs numeric x, y, width, height";
        }
        *(CGRect *)out = CGRectMake(a, b, c, d);
        return nil;
    }
    if (strcmp(type, @encode(CGPoint)) == 0) {
        if (!NumberField(dictionary, @"x", &a) || !NumberField(dictionary, @"y", &b)) {
            return @"CGPoint needs numeric x, y";
        }
        *(CGPoint *)out = CGPointMake(a, b);
        return nil;
    }
    if (strcmp(type, @encode(CGSize)) == 0) {
        if (!NumberField(dictionary, @"width", &a) || !NumberField(dictionary, @"height", &b)) {
            return @"CGSize needs numeric width, height";
        }
        *(CGSize *)out = CGSizeMake(a, b);
        return nil;
    }
#if APPAGENT_HOOK_HAS_UIKIT
    if (strcmp(type, @encode(UIEdgeInsets)) == 0) {
        if (!NumberField(dictionary, @"top", &a) || !NumberField(dictionary, @"left", &b)
            || !NumberField(dictionary, @"bottom", &c) || !NumberField(dictionary, @"right", &d)) {
            return @"UIEdgeInsets needs numeric top, left, bottom, right";
        }
        *(UIEdgeInsets *)out = UIEdgeInsetsMake(a, b, c, d);
        return nil;
    }
#endif
    if (strcmp(type, @encode(NSRange)) == 0) {
        if (!NumberField(dictionary, @"location", &a) || !NumberField(dictionary, @"length", &b) || a < 0 || b < 0
            || trunc(a) != a || trunc(b) != b || a >= (double)NSUIntegerMax + 1.0 || b >= (double)NSUIntegerMax + 1.0
            || (NSUInteger)b > NSUIntegerMax - (NSUInteger)a) {
            return @"NSRange needs non-negative integers and a representable end";
        }
        *(NSRange *)out = NSMakeRange((NSUInteger)a, (NSUInteger)b);
        return nil;
    }
    return [NSString stringWithFormat:@"unsupported struct type %s", type];
}

static NSString *UnboxNumber(id value, char code, void *out) {
    if (![value isKindOfClass:[NSNumber class]]) {
        return @"expects a number or boolean";
    }
    NSNumber *number = value;
    double raw = number.doubleValue;
    if (!isfinite(raw) || (code == 'f' && fabs(raw) > FLT_MAX)) {
        return @"expects a finite number in range";
    }
    if (code != 'f' && code != 'd' && trunc(raw) != raw) {
        return @"expects an integer";
    }
    switch (code) {
        case 'c': *(signed char *)out = number.charValue; break;
        case 'C': *(unsigned char *)out = number.unsignedCharValue; break;
        case 's': *(short *)out = number.shortValue; break;
        case 'S': *(unsigned short *)out = number.unsignedShortValue; break;
        case 'i': *(int *)out = number.intValue; break;
        case 'I': *(unsigned int *)out = number.unsignedIntValue; break;
        case 'l': *(long *)out = number.longValue; break;
        case 'L': *(unsigned long *)out = number.unsignedLongValue; break;
        case 'q': *(long long *)out = number.longLongValue; break;
        case 'Q': *(unsigned long long *)out = number.unsignedLongLongValue; break;
        case 'f': *(float *)out = number.floatValue; break;
        case 'd': *(double *)out = number.doubleValue; break;
        case 'B': *(bool *)out = number.boolValue; break;
        default: return @"unsupported number type";
    }

    // NSNumber 的窄化转换会截断或回绕，不能把转换后的另一个值传给宿主。
    if (code != 'f' && code != 'd') {
        char type[] = { code, 0 };
        if (![number isEqualToNumber:BoxValue(out, type)]) {
            return @"integer out of range";
        }
    }
    return nil;
}

static BOOL IsKVCRead(NSString *selector) {
    return [selector isEqualToString:@"valueForKey:"] || [selector isEqualToString:@"valueForKeyPath:"]
        || [selector isEqualToString:@"dictionaryWithValuesForKeys:"];
}

static BOOL RestrictedSelectorArgument(NSString *selector);

/// 按类型编码把 value 写进 out；返回失败原因，成功返回 nil。对象只写指针，保活由调用方负责。
static NSString *UnboxValue(id value, const char *type, void *out) {
    BOOL isNull = value == nil || value == [NSNull null];
    switch (*type) {
        case '@': {
            *(__unsafe_unretained id *)out = isNull ? nil : value;
            return nil;
        }
        case '#': {
            Class cls = Nil;
            if ([value isKindOfClass:[NSString class]]) {
                cls = NSClassFromString(value);
            } else if (!isNull && object_isClass(value)) {
                cls = value;
            }
            if (!isNull && !cls) {
                return @"expects a class or class name";
            }
            *(__unsafe_unretained Class *)out = cls;
            return nil;
        }
        case ':': {
            if (![value isKindOfClass:[NSString class]] || ![value length]) {
                return @"expects a non-empty selector string";
            }
            *(SEL *)out = NSSelectorFromString(value);
            return nil;
        }
        case '{':
            return isNull ? @"struct cannot be null" : UnboxStruct(value, type, out);
        default:
            return isNull ? @"primitive cannot be null" : UnboxNumber(value, *type, out);
    }
}

// 在 NSInvocation 分配缓冲区或复制参数前检查整个签名。@? 是 block，不能按普通对象写入。
static BOOL SupportedValueType(const char *rawType) {
    const char *type = SkipQualifiers(rawType);
    if (*type == '@') {
        return type[1] != '?';
    }
    if (*type && strchr("#:cCsSiIlLqQfdB", *type)) {
        return YES;
    }
#if APPAGENT_HOOK_HAS_UIKIT
    if (strcmp(type, @encode(UIEdgeInsets)) == 0) {
        return YES;
    }
#endif
    return strcmp(type, @encode(CGRect)) == 0 || strcmp(type, @encode(CGPoint)) == 0
        || strcmp(type, @encode(CGSize)) == 0 || strcmp(type, @encode(NSRange)) == 0;
}

static BOOL CheckSignature(NSMethodSignature *signature, NSString *selector, NSError **error) {
    if (signature.numberOfArguments < 2 || *SkipQualifiers([signature getArgumentTypeAtIndex:0]) != '@'
        || *SkipQualifiers([signature getArgumentTypeAtIndex:1]) != ':') {
        return HookFail(error, [NSString stringWithFormat:@"%@ has an invalid method signature", selector]);
    }
    const char *result = signature.methodReturnType;
    if (*SkipQualifiers(result) != 'v' && !SupportedValueType(result)) {
        return HookFail(error, [NSString stringWithFormat:@"%@ has unsupported return type %s", selector, result]);
    }
    for (NSUInteger i = 2; i < signature.numberOfArguments; i++) {
        const char *type = [signature getArgumentTypeAtIndex:i];
        if (!SupportedValueType(type)) {
            return HookFail(error, [NSString stringWithFormat:@"%@ argument %lu has unsupported type %s",
                                    selector, (unsigned long)(i - 2), type]);
        }
    }
    return YES;
}

static Class RequiredObjectClass(Class cls, SEL selector);

static BOOL CheckObjectArgument(id target, SEL selector, id value, NSError **error) {
    if (!value || value == [NSNull null]) {
        return YES;
    }
    Class required = RequiredObjectClass(object_getClass(target), selector);
    if (required && ![value isKindOfClass:required]) {
        return HookFail(error, [NSString stringWithFormat:@"%@ expects %@, got %@. Pass the object returned by callClass or newObject.",
                                NSStringFromSelector(selector), NSStringFromClass(required), NSStringFromClass(object_getClass(value))]);
    }
    return YES;
}

// Swift 根类可能响应业务方法，却没有 methodSignatureForSelector:。向它发未知消息会触发
// Swift fatalError，@catch 无法捕获。类方法在元类上查找，实例方法在类上查找。
static NSMethodSignature *TargetSignature(id target, SEL sel) {
    Class cls = object_getClass(target);
    if (!class_getInstanceMethod(cls, @selector(respondsToSelector:)) || ![target respondsToSelector:sel]) {
        return nil;
    }
    Method method = class_getInstanceMethod(cls, sel);
    if (method) {
        const char *types = method_getTypeEncoding(method);
        return types ? [NSMethodSignature signatureWithObjCTypes:types] : nil;
    }

    // 保留动态代理提供的签名，前提是代理确实实现了查询方法。
    if (class_getInstanceMethod(cls, @selector(methodSignatureForSelector:))) {
        return [target methodSignatureForSelector:sel];
    }
    return nil;
}

// performSelector: 系列按对象传参和读取结果。仅校验外层的 SEL 会把内层的整数返回值当指针。
static BOOL CheckIndirectCall(id target, SEL sel, NSArray *args, NSError **error) {
    if (sel == @selector(setValue:forKey:) && args.count == 2) {
        NSString *key = args[1];
        if (![key isKindOfClass:NSString.class] || !key.length) {
            return HookFail(error, @"setValue:forKey: expects a non-empty key");
        }
        NSString *setter = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString],
                            [key substringFromIndex:1]];
        return CheckObjectArgument(target, NSSelectorFromString(setter), args[0], error);
    }
    if (sel != @selector(performSelector:) && sel != @selector(performSelector:withObject:)
        && sel != @selector(performSelector:withObject:withObject:)) {
        return YES;
    }
    NSString *name = args.firstObject;
    if (![name isKindOfClass:NSString.class] || !name.length || RestrictedSelectorArgument(name)) {
        return HookFail(error, @"invalid or restricted method cannot be passed as a selector argument");
    }
    SEL inner = NSSelectorFromString(name);
    NSMethodSignature *signature = TargetSignature(target, inner);
    if (!signature || signature.numberOfArguments != args.count + 1
        || *SkipQualifiers(signature.methodReturnType) != '@' || !SupportedValueType(signature.methodReturnType)) {
        return HookFail(error, [NSString stringWithFormat:@"%@ cannot perform %@ with this signature", NSStringFromSelector(sel), name]);
    }
    for (NSUInteger i = 2; i < signature.numberOfArguments; i++) {
        const char *type = [signature getArgumentTypeAtIndex:i];
        if (*SkipQualifiers(type) != '@' || !SupportedValueType(type)) {
            return HookFail(error, [NSString stringWithFormat:@"%@ requires a non-object argument", name]);
        }
    }
    return args.count == 1 || CheckObjectArgument(target, inner, args[1], error);
}

// MARK: - NSInvocation 读写

static id ArgumentAt(NSInvocation *invocation, NSUInteger index) {
    const char *type = SkipQualifiers([invocation.methodSignature getArgumentTypeAtIndex:index]);
    NSMutableData *buffer = [NSMutableData dataWithLength:MAX(TypeSize(type), sizeof(void *))];
    [invocation getArgument:buffer.mutableBytes atIndex:index];
    return BoxValue(buffer.bytes, type) ?: [NSNull null];
}

static BOOL SetArgumentAt(NSInvocation *invocation, NSUInteger index, id value, NSError **error) {
    const char *type = SkipQualifiers([invocation.methodSignature getArgumentTypeAtIndex:index]);

    if (*type == '@' && index == 2 && !CheckObjectArgument(invocation.target, invocation.selector, value, error)) {
        return NO;
    }

    // 转交 SEL 时无法校验后续实参或接管返回值。普通调用和 hook 改参共用此处。
    if (*type == ':' && [value isKindOfClass:NSString.class] && RestrictedSelectorArgument(value)) {
        return HookFail(error, [NSString stringWithFormat:@"%@ cannot be passed as a selector argument", value]);
    }
    NSMutableData *buffer = [NSMutableData dataWithLength:MAX(TypeSize(type), sizeof(void *))];
    NSString *failure = UnboxValue(value, type, buffer.mutableBytes);
    if (failure) {
        return HookFail(error, [NSString stringWithFormat:@"argument %lu %@", (unsigned long)(index - 2), failure]);
    }
    // 先 retainArguments，之后 setArgument 写进去的对象也会被 invocation 持有。
    [invocation retainArguments];
    [invocation setArgument:buffer.mutableBytes atIndex:index];
    return YES;
}

static id ReturnValueOf(NSInvocation *invocation) {
    NSMethodSignature *signature = invocation.methodSignature;
    const char *type = SkipQualifiers(signature.methodReturnType);
    if (*type == 'v' || signature.methodReturnLength == 0) {
        return [NSNull null];
    }
    NSMutableData *buffer = [NSMutableData dataWithLength:MAX(signature.methodReturnLength, sizeof(void *))];
    [invocation getReturnValue:buffer.mutableBytes];
    return BoxValue(buffer.bytes, type) ?: [NSNull null];
}

static BOOL SetReturnValueOf(NSInvocation *invocation, id value, NSError **error) {
    NSMethodSignature *signature = invocation.methodSignature;
    const char *type = SkipQualifiers(signature.methodReturnType);
    if (*type == 'v') {
        return HookFail(error, @"method returns void");
    }
    NSMutableData *buffer = [NSMutableData dataWithLength:MAX(signature.methodReturnLength, sizeof(void *))];
    NSString *failure = UnboxValue(value, type, buffer.mutableBytes);
    if (failure) {
        return HookFail(error, [NSString stringWithFormat:@"return value %@", failure]);
    }
    if (*type == '@' && value && value != [NSNull null]) {
        // 调用方按 +0 接返回值：放进自动释放池，撑到调用方 retain 之后。
        CFAutorelease(CFBridgingRetain(value));
    }
    [invocation setReturnValue:buffer.mutableBytes];
    return YES;
}

static void ZeroReturnValue(NSInvocation *invocation) {
    NSMethodSignature *signature = invocation.methodSignature;
    if (*SkipQualifiers(signature.methodReturnType) == 'v' || signature.methodReturnLength == 0) {
        return;
    }
    NSMutableData *zero = [NSMutableData dataWithLength:signature.methodReturnLength];
    [invocation setReturnValue:zero.mutableBytes];
}

static void InvokeOriginal(NSInvocation *invocation, SEL alias) {
    SEL selector = invocation.selector;
    invocation.selector = alias;
    @try {
        [invocation invoke];
    } @finally {
        invocation.selector = selector;
    }
}
// MARK: - AppAgentHookInvocation

@interface AppAgentHookInvocation ()

- (instancetype)initWithInvocation:(NSInvocation *)invocation
                             alias:(SEL)alias
                              mode:(AppAgentMethodHookMode)mode
                       returnReady:(BOOL)returnReady NS_DESIGNATED_INITIALIZER;

@end

@implementation AppAgentHookInvocation {
    NSInvocation *_invocation;
    SEL _alias;
    AppAgentMethodHookMode _mode;
    // before 模式里原实现还没跑，返回值缓冲区是未初始化内存，按对象读会崩。
    BOOL _returnReady;
}

- (instancetype)initWithInvocation:(NSInvocation *)invocation
                             alias:(SEL)alias
                              mode:(AppAgentMethodHookMode)mode
                       returnReady:(BOOL)returnReady {
    self = [super init];
    if (self) {
        _invocation = invocation;
        _alias = alias;
        _mode = mode;
        _returnReady = returnReady;
    }
    return self;
}

- (id)target {
    return _invocation.target ?: [NSNull null];
}

- (NSArray *)arguments {
    NSUInteger count = _invocation.methodSignature.numberOfArguments;
    NSMutableArray *arguments = [NSMutableArray arrayWithCapacity:count > 2 ? count - 2 : 0];
    for (NSUInteger index = 2; index < count; index++) {
        [arguments addObject:ArgumentAt(_invocation, index)];
    }
    return arguments;
}

- (id)returnValue {
    return _returnReady ? ReturnValueOf(_invocation) : [NSNull null];
}

- (BOOL)setArgument:(id)value atIndex:(NSUInteger)index error:(NSError **)error {
    NSUInteger count = _invocation.methodSignature.numberOfArguments - 2;
    if (index >= count) {
        return HookFail(error, [NSString stringWithFormat:@"argument index %lu out of range (method takes %lu)",
                                (unsigned long)index, (unsigned long)count]);
    }
    NSString *selector = NSStringFromSelector(_invocation.selector);
    if (index == 0 && IsKVCRead(selector)) {
        NSString *reason = [AppAgentMethodHook invocationRejectionForSelector:selector firstArgument:value];
        if (reason) {
            return HookFail(error, reason);
        }
    }
    return SetArgumentAt(_invocation, index + 2, value, error);
}

- (BOOL)setReturnValue:(id)value error:(NSError **)error {
    if (_mode == AppAgentMethodHookModeBefore) {
        return HookFail(error, @"setReturnValue is not available in before mode");
    }
    if (!SetReturnValueOf(_invocation, value, error)) {
        return NO;
    }
    _returnReady = YES;
    return YES;
}

- (id)invokeOriginalWithError:(NSError **)error {
    if (_mode != AppAgentMethodHookModeInstead) {
        HookFail(error, @"invokeOriginal is only available in instead mode");
        return nil;
    }
    @try {
        InvokeOriginal(_invocation, _alias);
    } @catch (NSException *exception) {
        HookFail(error, exception.reason ?: exception.name);
        return nil;
    }
    _returnReady = YES;
    return ReturnValueOf(_invocation);
}

@end

// MARK: - 注册表

@interface AppAgentHookEntry : NSObject

@property (nonatomic, unsafe_unretained) Class cls;
@property (nonatomic) SEL selector;
@property (nonatomic) SEL alias;
@property (nonatomic) AppAgentMethodHookMode mode;
@property (nonatomic, copy) AppAgentMethodHookHandler handler;
@property (nonatomic) IMP originalIMP;
/// 拦截前 cls 自己没有实现这个方法（继承来的），装的时候补了一份。
@property (nonatomic) BOOL addedMethod;

@end

@implementation AppAgentHookEntry

@end

// 钩子注册表与已替换 forwardInvocation: 的类。锁内只做注册表与 method_setImplementation 这类
// 不会回调宿主代码的操作；查类、查方法（可能触发 +resolveInstanceMethod:）都放在锁外。
static NSRecursiveLock *HookLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSRecursiveLock new];
    });
    return lock;
}

static NSMutableDictionary<NSValue *, NSMutableDictionary<NSString *, AppAgentHookEntry *> *> *HookEntries(void) {
    static NSMutableDictionary *entries;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        entries = [NSMutableDictionary new];
    });
    return entries;
}

/// 类 → 替换前它自己的 forwardInvocation: 实现（继承来的记 NULL）。
static NSMutableDictionary<NSValue *, NSValue *> *SwizzledForwarders(void) {
    static NSMutableDictionary *forwarders;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        forwarders = [NSMutableDictionary new];
    });
    return forwarders;
}

static NSValue *ClassKey(Class cls) {
    return [NSValue valueWithPointer:(__bridge const void *)cls];
}

static Method DirectMethod(Class cls, SEL selector) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (sel_isEqual(method_getName(methods[i]), selector)) {
            found = methods[i];
            break;
        }
    }
    free(methods);
    return found;
}

static BOOL IsSameOrSubclass(Class cls, Class ancestor) {
    for (Class current = cls; current; current = class_getSuperclass(current)) {
        if (current == ancestor) {
            return YES;
        }
    }
    return NO;
}
// MARK: - 转发分发

/// 没有钩子命中时交还给原来的 forwardInvocation:。从接收者的类往上找到第一个被替换过的类，
/// 用它替换前自己的实现；它原本是继承来的就继续往上找。
static IMP FallbackForwarder(Class cls) {
    NSDictionary<NSValue *, NSValue *> *forwarders = SwizzledForwarders();
    BOOL passedSwizzled = NO;
    for (Class current = cls; current; current = class_getSuperclass(current)) {
        NSValue *saved = forwarders[ClassKey(current)];
        if (saved) {
            passedSwizzled = YES;
            IMP previous = (IMP)saved.pointerValue;
            if (previous) {
                return previous;
            }
            continue;
        }
        if (passedSwizzled) {
            Method direct = DirectMethod(current, @selector(forwardInvocation:));
            if (direct) {
                return method_getImplementation(direct);
            }
        }
    }
    return NULL;
}

static void RunHook(AppAgentHookEntry *entry, NSInvocation *invocation) {
    switch (entry.mode) {
        case AppAgentMethodHookModeBefore: {
            entry.handler([[AppAgentHookInvocation alloc] initWithInvocation:invocation
                                                                       alias:entry.alias
                                                                        mode:entry.mode
                                                                 returnReady:NO]);
            InvokeOriginal(invocation, entry.alias);
            break;
        }
        case AppAgentMethodHookModeAfter: {
            InvokeOriginal(invocation, entry.alias);
            entry.handler([[AppAgentHookInvocation alloc] initWithInvocation:invocation
                                                                       alias:entry.alias
                                                                        mode:entry.mode
                                                                 returnReady:YES]);
            break;
        }
        case AppAgentMethodHookModeInstead: {
            // handler 不设返回值时方法返回 0 / nil / 空结构体，而不是未初始化内存。
            ZeroReturnValue(invocation);
            entry.handler([[AppAgentHookInvocation alloc] initWithInvocation:invocation
                                                                       alias:entry.alias
                                                                        mode:entry.mode
                                                                 returnReady:YES]);
            break;
        }
    }
}

static void HookForwardInvocation(__unsafe_unretained id self, SEL _cmd, NSInvocation *invocation) {
    NSString *name = NSStringFromSelector(invocation.selector);
    Class cls = object_getClass(self);
    AppAgentHookEntry *entry = nil;
    IMP fallback = NULL;
    NSRecursiveLock *lock = HookLock();
    [lock lock];
    for (Class current = cls; current && !entry; current = class_getSuperclass(current)) {
        entry = HookEntries()[ClassKey(current)][name];
    }
    if (!entry) {
        fallback = FallbackForwarder(cls);
    }
    [lock unlock];
    if (entry) {
        RunHook(entry, invocation);
        return;
    }
    if (fallback) {
        ((void (*)(id, SEL, NSInvocation *))fallback)(self, _cmd, invocation);
        return;
    }
    [self doesNotRecognizeSelector:invocation.selector];
}

static IMP ForwardingIMP(NSMethodSignature *signature) {
#if defined(__arm64__)
    return (IMP)_objc_msgForward;
#else
    // x86_64 上超过 16 字节的结构体返回走 stret。
    if (*SkipQualifiers(signature.methodReturnType) == '{' && signature.methodReturnLength > 16) {
        return (IMP)_objc_msgForward_stret;
    }
    return (IMP)_objc_msgForward;
#endif
}

static void InstallForwarder(Class cls) {
    NSValue *key = ClassKey(cls);
    if (SwizzledForwarders()[key]) {
        return;
    }
    IMP previous = class_replaceMethod(cls, @selector(forwardInvocation:), (IMP)HookForwardInvocation, "v@:@");
    SwizzledForwarders()[key] = [NSValue valueWithPointer:(const void *)previous];
}

/// ARC 方法家族：去掉前导下划线后以这些词开头，且后面不是小写字母。返回值带所有权，拦截会破坏内存管理。
static NSString *OwnershipFamily(NSString *selector) {
    NSUInteger start = 0;
    while (start < selector.length && [selector characterAtIndex:start] == '_') {
        start++;
    }
    NSString *rest = [selector substringFromIndex:start];
    for (NSString *family in @[@"alloc", @"new", @"copy", @"mutableCopy", @"init"]) {
        if (![rest hasPrefix:family]) {
            continue;
        }
        if (rest.length == family.length) {
            return family;
        }
        unichar next = [rest characterAtIndex:family.length];
        if (next < 'a' || next > 'z') {
            return family;
        }
    }
    return nil;
}

static BOOL InOwnershipFamily(NSString *selector) {
    return OwnershipFamily(selector) != nil;
}

/// 引用计数由 ARC 维护，手动调用只会造成过度释放或泄漏，且野指针崩溃无法用异常捕获。
static BOOL ManagesMemory(NSString *selector) {
    static NSSet<NSString *> *selectors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        selectors = [NSSet setWithArray:@[
            @"dealloc", @".cxx_destruct", @"retain", @"release", @"autorelease", @"retainCount"
        ]];
    });
    return [selectors containsObject:selector];
}

static BOOL RestrictedSelectorArgument(NSString *selector) {
    return ManagesMemory(selector) || InOwnershipFamily(selector) || IsKVCRead(selector);
}

static NSString *HookRejection(NSString *selector) {
    static NSSet<NSString *> *reserved;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        reserved = [NSSet setWithArray:@[
            @"forwardInvocation:", @"methodSignatureForSelector:", @"respondsToSelector:", @"class"
        ]];
    });
    if (ManagesMemory(selector) || [reserved containsObject:selector]) {
        return [NSString stringWithFormat:@"%@ is a runtime method and cannot be hooked", selector];
    }
    if (InOwnershipFamily(selector)) {
        return [NSString stringWithFormat:@"%@ is in the alloc/new/copy/mutableCopy/init family and cannot be hooked", selector];
    }
    return nil;
}
// MARK: - AppAgentMethodHook

@implementation AppAgentMethodHook {
    AppAgentHookEntry *_entry;
}

- (instancetype)initWithEntry:(AppAgentHookEntry *)entry {
    self = [super init];
    if (self) {
        _entry = entry;
    }
    return self;
}

+ (instancetype)hookClassNamed:(NSString *)className
                      selector:(NSString *)selector
                   classMethod:(BOOL)classMethod
                          mode:(AppAgentMethodHookMode)mode
                       handler:(AppAgentMethodHookHandler)handler
                         error:(NSError **)error {
    if (mode != AppAgentMethodHookModeBefore && mode != AppAgentMethodHookModeAfter
        && mode != AppAgentMethodHookModeInstead) {
        HookFail(error, @"unknown hook mode");
        return nil;
    }
    NSString *rejection = HookRejection(selector);
    if (rejection) {
        HookFail(error, rejection);
        return nil;
    }
    Class base = NSClassFromString(className);
    if (!base) {
        HookFail(error, [NSString stringWithFormat:@"class %@ not found", className]);
        return nil;
    }
    Class cls = classMethod ? object_getClass(base) : base;
    SEL sel = NSSelectorFromString(selector);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) {
        HookFail(error, [NSString stringWithFormat:@"%@ has no %@ method %@",
                         className, classMethod ? @"class" : @"instance", selector]);
        return nil;
    }
    const char *types = method_getTypeEncoding(method);
    NSMethodSignature *signature = nil;
    @try {
        signature = [NSMethodSignature signatureWithObjCTypes:types];
    } @catch (NSException *exception) {
        signature = nil;
    }
    if (!signature) {
        HookFail(error, [NSString stringWithFormat:@"%@ has an unsupported signature", selector]);
        return nil;
    }
    if (!CheckSignature(signature, selector, error)) {
        return nil;
    }
    if (!class_getInstanceMethod(cls, @selector(methodSignatureForSelector:))) {
        HookFail(error, [NSString stringWithFormat:@"%@ cannot forward %@ for hooking", className, selector]);
        return nil;
    }
    SEL alias = NSSelectorFromString([HookAliasPrefix stringByAppendingString:selector]);

    NSRecursiveLock *lock = HookLock();
    [lock lock];
    for (NSMutableDictionary<NSString *, AppAgentHookEntry *> *byName in HookEntries().allValues) {
        AppAgentHookEntry *existing = byName[selector];
        if (existing && (IsSameOrSubclass(cls, existing.cls) || IsSameOrSubclass(existing.cls, cls))) {
            [lock unlock];
            HookFail(error, [NSString stringWithFormat:@"%@ is already hooked on %@ in the same class hierarchy",
                             selector, NSStringFromClass(existing.cls)]);
            return nil;
        }
    }
    Method direct = DirectMethod(cls, sel);
    BOOL added = NO;
    if (!direct) {
        class_addMethod(cls, sel, method_getImplementation(method), types);
        direct = DirectMethod(cls, sel);
        added = YES;
    }
    IMP original = direct ? method_getImplementation(direct) : NULL;
    if (!original || original == (IMP)_objc_msgForward) {
        [lock unlock];
        HookFail(error, [NSString stringWithFormat:@"%@ is already forwarded by another hook mechanism", selector]);
        return nil;
    }
    if (!class_addMethod(cls, alias, original, types)) {
        method_setImplementation(DirectMethod(cls, alias), original);
    }
    InstallForwarder(cls);
    method_setImplementation(direct, ForwardingIMP(signature));

    AppAgentHookEntry *entry = [AppAgentHookEntry new];
    entry.cls = cls;
    entry.selector = sel;
    entry.alias = alias;
    entry.mode = mode;
    entry.handler = handler;
    entry.originalIMP = original;
    entry.addedMethod = added;
    NSValue *key = ClassKey(cls);
    if (!HookEntries()[key]) {
        HookEntries()[key] = [NSMutableDictionary new];
    }
    HookEntries()[key][selector] = entry;
    [lock unlock];
    return [[self alloc] initWithEntry:entry];
}

- (void)remove {
    NSRecursiveLock *lock = HookLock();
    [lock lock];
    AppAgentHookEntry *entry = _entry;
    NSMutableDictionary<NSString *, AppAgentHookEntry *> *byName = HookEntries()[ClassKey(entry.cls)];
    NSString *name = NSStringFromSelector(entry.selector);
    if (byName[name] != entry) {
        [lock unlock];
        return;
    }
    [byName removeObjectForKey:name];
    IMP restored = entry.originalIMP;
    if (entry.addedMethod) {
        // 补上去的那份方法删不掉，改回指向父类当前的实现。
        Class superclass = class_getSuperclass(entry.cls);
        Method inherited = superclass ? class_getInstanceMethod(superclass, entry.selector) : NULL;
        if (inherited) {
            restored = method_getImplementation(inherited);
        }
    }
    Method direct = DirectMethod(entry.cls, entry.selector);
    if (direct) {
        method_setImplementation(direct, restored);
    }
    [lock unlock];
}

// Method signatures erase object types to id. Check concrete property types before invoking
// standard setters so a malformed value cannot enter UIKit or partially change the property.
static Class SetterObjectClass(Class cls, NSString *selector) {
    if (![selector hasPrefix:@"set"] || ![selector hasSuffix:@":"] || selector.length < 5) {
        return Nil;
    }
    NSString *stem = [selector substringWithRange:NSMakeRange(3, selector.length - 4)];
    NSString *key = [[[stem substringToIndex:1] lowercaseString] stringByAppendingString:[stem substringFromIndex:1]];
    objc_property_t property = class_getProperty(cls, key.UTF8String);
    if (!property) {
        return Nil;
    }
    char *custom = property_copyAttributeValue(property, "S");
    if (custom) {
        BOOL matches = strcmp(custom, selector.UTF8String) == 0;
        free(custom);
        if (!matches) {
            return Nil;
        }
    }
    char *type = property_copyAttributeValue(property, "T");
    if (!type) {
        return Nil;
    }
    Class expected = Nil;
    if (strncmp(type, "@\"", 2) == 0) {
        char *name = type + 2;
        name[strcspn(name, "<\"")] = '\0';
        expected = objc_lookUpClass(name);
    }
    free(type);
    return expected;
}

// 系统可能没有发布属性元数据。仅按接收者所属的公开 UIKit 接口补足已知类型，
// 不对宿主同名方法或只声明为 id 的参数猜测类型。
static Class RequiredObjectClass(Class cls, SEL selector) {
#if APPAGENT_HOOK_HAS_UIKIT
    if (IsSameOrSubclass(cls, UIView.class)) {
        if (selector == @selector(setBackgroundColor:) || selector == @selector(setTintColor:)) {
            return UIColor.class;
        }
        if (selector == @selector(addSubview:) || selector == @selector(bringSubviewToFront:)
            || selector == @selector(sendSubviewToBack:) || selector == @selector(insertSubview:atIndex:)) {
            return UIView.class;
        }
        if (IsSameOrSubclass(cls, UILabel.class) || IsSameOrSubclass(cls, UITextField.class)
            || IsSameOrSubclass(cls, UITextView.class)) {
            if (selector == @selector(setTextColor:)) {
                return UIColor.class;
            }
            if (selector == @selector(setFont:)) {
                return UIFont.class;
            }
            if (selector == @selector(setText:)) {
                return NSString.class;
            }
            if (selector == @selector(setAttributedText:)) {
                return NSAttributedString.class;
            }
        }
    }
#endif
    return SetterObjectClass(cls, NSStringFromSelector(selector));
}

+ (NSString *)invocationRejectionForSelector:(NSString *)selector firstArgument:(id)firstArgument {
    if (ManagesMemory(selector)) {
        return [NSString stringWithFormat:@"%@ manages object memory and cannot be called", selector];
    }
    NSString *family = OwnershipFamily(selector);
    if ([family isEqualToString:@"alloc"] || [family isEqualToString:@"init"]) {
        return [NSString stringWithFormat:@"%@ is in the %@ family and cannot be called; use newObject", selector, family];
    }
    if (!firstArgument || !IsKVCRead(selector)) {
        return nil;
    }

    // KVC 可能按键名调用方法。先检查整批键，避免前面的 getter 已经执行。
    NSArray *keys;
    if ([selector isEqualToString:@"dictionaryWithValuesForKeys:"]) {
        if (![firstArgument isKindOfClass:NSArray.class]) {
            return @"dictionaryWithValuesForKeys: expects an array of keys";
        }
        keys = firstArgument;
    } else {
        if (![firstArgument isKindOfClass:NSString.class]) {
            return @"KVC expects a string key";
        }
        keys = [selector isEqualToString:@"valueForKeyPath:"]
            ? [firstArgument componentsSeparatedByString:@"."] : @[firstArgument];
    }
    for (id key in keys) {
        if (![key isKindOfClass:NSString.class]) {
            return @"KVC expects a string key";
        }
        NSString *reason = [self invocationRejectionForSelector:key firstArgument:nil];
        if (reason) {
            return [NSString stringWithFormat:@"key %@", reason];
        }
    }
    return nil;
}

+ (BOOL)selectorReturnsRetained:(NSString *)selector {
    NSString *family = OwnershipFamily(selector);
    return [family isEqualToString:@"new"] || [family isEqualToString:@"copy"] || [family isEqualToString:@"mutableCopy"];
}

+ (id)invokeTarget:(id)target selector:(NSString *)selector arguments:(NSArray *)arguments error:(NSError **)error {
    if (!target || target == [NSNull null]) {
        HookFail(error, @"target is null");
        return nil;
    }
    NSString *rejection = [self invocationRejectionForSelector:selector firstArgument:arguments.firstObject];
    if (rejection) {
        HookFail(error, rejection);
        return nil;
    }
    if (!selector.length) {
        HookFail(error, @"selector is empty");
        return nil;
    }
    SEL sel = NSSelectorFromString(selector);
    @try {
        NSMethodSignature *signature = TargetSignature(target, sel);
        if (!signature) {
            HookFail(error, [NSString stringWithFormat:@"%s does not respond to %@", object_getClassName(target), selector]);
            return nil;
        }
        if (!CheckSignature(signature, selector, error)) {
            return nil;
        }
        NSUInteger expected = signature.numberOfArguments - 2;
        if (arguments.count != expected) {
            HookFail(error, [NSString stringWithFormat:@"%@ takes %lu arguments, got %lu",
                             selector, (unsigned long)expected, (unsigned long)arguments.count]);
            return nil;
        }
        if (!CheckIndirectCall(target, sel, arguments, error)) {
            return nil;
        }
        NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
        invocation.target = target;
        invocation.selector = sel;
        for (NSUInteger index = 0; index < expected; index++) {
            if (!SetArgumentAt(invocation, index + 2, arguments[index], error)) {
                return nil;
            }
        }
        [invocation invoke];
        if (*SkipQualifiers(signature.methodReturnType) == '@' && [self selectorReturnsRetained:selector]) {
            // Transfer the original +1 result directly to ARC before boxing nil.
            void *result = NULL;
            [invocation getReturnValue:&result];
            return (__bridge_transfer id)result ?: [NSNull null];
        }
        return ReturnValueOf(invocation);
    } @catch (NSException *exception) {
        HookFail(error, exception.reason ?: exception.name);
        return nil;
    }
}

+ (id)newObjectOfClassNamed:(NSString *)className error:(NSError **)error {
    Class cls = NSClassFromString(className);
    if (!cls) {
        HookFail(error, [NSString stringWithFormat:@"class %@ not found", className]);
        return nil;
    }
    if (!class_getClassMethod(cls, @selector(alloc)) || !class_getInstanceMethod(cls, @selector(init))) {
        HookFail(error, [NSString stringWithFormat:@"%@ does not support alloc/init", className]);
        return nil;
    }
    @try {
        id object = [[cls alloc] init];
        if (!object) {
            HookFail(error, [NSString stringWithFormat:@"[[%@ alloc] init] returned nil", className]);
        }
        return object;
    } @catch (NSException *exception) {
        HookFail(error, exception.reason ?: exception.name);
        return nil;
    }
}

@end

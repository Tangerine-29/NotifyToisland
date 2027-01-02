// N2IRuntimeServer.m — 通过 jinsb bridge 在 SpringBoard 里读取 Objective-C runtime 元数据，并用本地 HTTP 服务提供浏览页面。
// 运行时浏览器（B 方案）：HTTP server 在 App 进程，所有 runtime 查询通过 bridge 在 SpringBoard 执行。
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <unistd.h>
#import <ifaddrs.h>
#import "Bridge.h"
#import <sqlite3.h>
extern void rl_hook_orig(int token, uint8_t *frame, uint8_t *ret);
typedef void (*rl_generic_hook_t)(void *ctx, const char *types, int token, uint8_t *frame, uint8_t *ret);
extern int rl_hook_generic(Class cls, SEL sel, rl_generic_hook_t fn, void *ctx);
extern int rl_parked(void);
extern Class rl_object_getClass(id obj);

static id n2i_json_safe(id v);
static int g_n2i_srv_fd = -1;
static dispatch_source_t g_n2i_srv_src;
static dispatch_queue_t g_n2i_srv_q;
static NSString *g_n2i_srv_classes_json;   // cached /api/classes
static NSMutableDictionary<NSString *, NSData *> *g_n2i_class_cache;
static unsigned short g_n2i_srv_port;

// ---------------- bridge helpers ----------------
// 从 SpringBoard 远端地址读 n 字节到本地（通过 scratch 共享内存）
static void n2i_remote_read(void *dst, uint64_t src, size_t n) {
    if (!n) return;
    size_t off = 0;
    while (off < n) {
        size_t chunk = n - off; if (chunk > 0x8000) chunk = 0x8000;
        uint64_t t; void *l = rl_scratch(chunk, &t);
        if (!l) { memset((char *)dst + off, 0, chunk); off += chunk; continue; }
        rl_c("memcpy", 3, t, src + (uint64_t)off, (uint64_t)chunk);
        memcpy((char *)dst + off, l, chunk);
        off += chunk;
    }
}
static uint64_t n2i_remote_malloc(size_t n) { return rl_c("malloc", 1, (uint64_t)n); }
static void n2i_remote_free(uint64_t p) { if (p) rl_c("free", 1, p); }

static NSArray<NSString *> *n2i_sb_class_names(void) {
    NSMutableArray *out = [NSMutableArray array];
    uint64_t total = rl_c("objc_getClassList", 2, 0ull, 0ull);
    if (!total || total > 1000000) return out;
    uint64_t buf = n2i_remote_malloc((size_t)(total + 8) * sizeof(uint64_t));
    if (!buf) return out;
    uint64_t got = rl_c("objc_getClassList", 2, buf, total);
    if (got > total) got = total;
    // 分块读 class 指针
    const uint64_t chunk = 4096;
    uint64_t *tmp = (uint64_t *)malloc(sizeof(uint64_t) * chunk);
    for (uint64_t i = 0; i < got; i += chunk) {
        uint64_t c = got - i; if (c > chunk) c = chunk;
        n2i_remote_read(tmp, buf + i * 8, (size_t)(c * 8));
        for (uint64_t k = 0; k < c; k++) {
            uint64_t cls = tmp[k]; if (!cls) continue;
            NSString *nm = rl_string(rl_c("class_getName", 1, cls));
            if (nm.length) [out addObject:nm];
        }
    }
    free(tmp);
    n2i_remote_free(buf);
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static NSString *n2i_class_name_of(uint64_t cls) {
    if (!cls) return nil;
    return rl_string(rl_c("class_getName", 1, cls));
}

// 取一个类（或元类）的方法列表：[{ "name":sel, "types":enc }]
static NSArray<NSDictionary *> *n2i_methods(uint64_t target) {
    NSMutableArray *out = [NSMutableArray array];
    if (!target) return out;
    uint64_t cntAddr; uint32_t *cntBuf = (uint32_t *)rl_scratch(16, &cntAddr);
    if (!cntBuf) return out;
    uint64_t list = rl_c("class_copyMethodList", 2, target, cntAddr);
    uint32_t cnt = *cntBuf;
    if (!list || !cnt) return out;
    uint64_t *tmp = (uint64_t *)malloc(sizeof(uint64_t) * cnt);
    n2i_remote_read(tmp, list, (size_t)(cnt * 8));
    for (uint32_t i = 0; i < cnt; i++) {
        uint64_t m = tmp[i]; if (!m) continue;
        uint64_t sel = rl_c("method_getName", 1, m);
        const char *sn = sel ? (const char *)rl_c("sel_getName", 1, sel) : NULL;
        // sel_getName 返回的字符串在 SB 里；用 rl_string 读
        NSString *name = sn ? rl_string((uint64_t)sn) : nil;
        NSString *types = rl_string(rl_c("method_getTypeEncoding", 1, m));
        if (name.length) [out addObject:@{ @"name": name, @"types": types ?: @"" }];
    }
    free(tmp);
    rl_c("free", 1, list);
    return out;
}

// ivars: [{name,type,offset}]
static NSArray<NSDictionary *> *n2i_ivars(uint64_t cls) {
    NSMutableArray *out = [NSMutableArray array];
    uint64_t cntAddr; uint32_t *cntBuf = (uint32_t *)rl_scratch(16, &cntAddr);
    if (!cntBuf) return out;
    uint64_t list = rl_c("class_copyIvarList", 2, cls, cntAddr);
    uint32_t cnt = *cntBuf;
    if (!list || !cnt) return out;
    uint64_t *tmp = (uint64_t *)malloc(sizeof(uint64_t) * cnt);
    n2i_remote_read(tmp, list, (size_t)(cnt * 8));
    for (uint32_t i = 0; i < cnt; i++) {
        uint64_t iv = tmp[i]; if (!iv) continue;
        const char *nm = (const char *)rl_c("ivar_getName", 1, iv);
        const char *ty = (const char *)rl_c("ivar_getTypeEncoding", 1, iv);
        NSString *name = nm ? rl_string((uint64_t)nm) : nil;
        NSString *type = ty ? rl_string((uint64_t)ty) : nil;
        int64_t off = (int64_t)rl_c("ivar_getOffset", 1, iv);
        if (name.length) [out addObject:@{ @"name": name, @"type": type ?: @"", @"offset": @(off) }];
    }
    free(tmp);
    rl_c("free", 1, list);
    return out;
}

// properties: [{name,attrs}]
static NSArray<NSDictionary *> *n2i_properties(uint64_t cls) {
    NSMutableArray *out = [NSMutableArray array];
    uint64_t cntAddr; uint32_t *cntBuf = (uint32_t *)rl_scratch(16, &cntAddr);
    if (!cntBuf) return out;
    uint64_t list = rl_c("class_copyPropertyList", 2, cls, cntAddr);
    uint32_t cnt = *cntBuf;
    if (!list || !cnt) return out;
    uint64_t *tmp = (uint64_t *)malloc(sizeof(uint64_t) * cnt);
    n2i_remote_read(tmp, list, (size_t)(cnt * 8));
    for (uint32_t i = 0; i < cnt; i++) {
        uint64_t p = tmp[i]; if (!p) continue;
        const char *nm = (const char *)rl_c("property_getName", 1, p);
        const char *at = (const char *)rl_c("property_getAttributes", 1, p);
        NSString *name = nm ? rl_string((uint64_t)nm) : nil;
        NSString *attrs = at ? rl_string((uint64_t)at) : nil;
        if (name.length) [out addObject:@{ @"name": name, @"attrs": attrs ?: @"" }];
    }
    free(tmp);
    rl_c("free", 1, list);
    return out;
}

static NSDictionary *n2i_class_detail(NSString *className) {
    uint64_t cls = rl_c("objc_getClass", 1, rl_cstr(className.UTF8String));
    if (!cls) return @{ @"error": @"class not found" };
    uint64_t sup = rl_c("class_getSuperclass", 1, cls);
    uint64_t meta = rl_c("object_getClass", 1, cls);
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"name"] = className;
    d[@"superclass"] = n2i_class_name_of(sup) ?: @"";
    d[@"instanceMethods"] = n2i_methods(cls);
    d[@"classMethods"] = n2i_methods(meta);
    d[@"ivars"] = n2i_ivars(cls);
    d[@"properties"] = n2i_properties(cls);
    d[@"meta"] = n2i_class_name_of(meta) ?: @"";
    return d;
}


// ---------------- images / protocols / symbols  ----------------
static NSArray<NSString *> *n2i_dyld_images(void) {
    NSMutableArray *out = [NSMutableArray array];
    uint32_t n = (uint32_t)rl_c("_dyld_image_count", 0);
    for (uint32_t i = 0; i < n && i < 2000; i++) {
        uint64_t p = rl_c("_dyld_get_image_name", 1, (uint64_t)i);
        NSString *s = p ? rl_string(p) : nil; if (s.length) [out addObject:s];
    }
    return out;
}

static NSArray<NSString *> *n2i_classes_in_image(NSString *image, NSInteger limit) {
    NSMutableArray *out = [NSMutableArray array];
    uint64_t t; uint32_t *cb = rl_scratch(16, &t); if (!cb) return out;
    uint64_t arr = rl_c("objc_copyClassNamesForImage", 2, rl_cstr(image.UTF8String), t);
    uint32_t cnt = *cb;
    if (!arr || !cnt) return out;
    uint64_t *tmp = malloc(sizeof(uint64_t) * cnt);
    n2i_remote_read(tmp, arr, (size_t)cnt * 8);
    for (uint32_t i = 0; i < cnt; i++) {
        if (tmp[i]) { NSString *s = rl_string(tmp[i]); if (s.length) [out addObject:s]; }
        if (limit > 0 && (NSInteger)out.count >= limit) break;
    }
    free(tmp); rl_c("free", 1, arr);
    return out;
}

static NSArray<NSString *> *n2i_protocol_names(void) {
    NSMutableArray *out = [NSMutableArray array];
    uint64_t t; uint32_t *cb = rl_scratch(16, &t); if (!cb) return out;
    uint64_t arr = rl_c("objc_copyProtocolList", 1, t);
    uint32_t cnt = *cb;
    if (!arr || !cnt) return out;
    uint64_t *tmp = malloc(sizeof(uint64_t) * cnt);
    n2i_remote_read(tmp, arr, (size_t)cnt * 8);
    for (uint32_t i = 0; i < cnt; i++) {
        if (!tmp[i]) continue;
        const char *nm = (const char *)rl_c("protocol_getName", 1, tmp[i]);
        NSString *s = nm ? rl_string((uint64_t)nm) : nil; if (s.length) [out addObject:s];
    }
    free(tmp); rl_c("free", 1, arr);
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static NSDictionary *n2i_protocol_detail(NSString *name) {
    uint64_t p = rl_c("objc_getProtocol", 1, rl_cstr(name.UTF8String));
    if (!p) return @{ @"error": @"protocol not found" };
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"name"] = name;
    // adopted
    NSMutableArray *adopted = [NSMutableArray array];
    { uint64_t t; uint32_t *cb = rl_scratch(16, &t);
      uint64_t a = cb ? rl_c("protocol_copyProtocolList", 2, p, t) : 0; uint32_t c = cb ? *cb : 0;
      if (a && c) { uint64_t *tmp = malloc(sizeof(uint64_t) * c); n2i_remote_read(tmp, a, (size_t)c * 8);
        for (uint32_t i = 0; i < c; i++) { const char *nm = (const char *)rl_c("protocol_getName", 1, tmp[i]); NSString *s = nm ? rl_string((uint64_t)nm) : nil; if (s.length) [adopted addObject:s]; }
        free(tmp); rl_c("free", 1, a); } }
    d[@"adopted"] = adopted;
    // properties
    NSMutableArray *props = [NSMutableArray array];
    { uint64_t t; uint32_t *cb = rl_scratch(16, &t);
      uint64_t a = cb ? rl_c("protocol_copyPropertyList", 2, p, t) : 0; uint32_t c = cb ? *cb : 0;
      if (a && c) { uint64_t *tmp = malloc(sizeof(uint64_t) * c); n2i_remote_read(tmp, a, (size_t)c * 8);
        for (uint32_t i = 0; i < c; i++) { const char *nm = (const char *)rl_c("property_getName", 1, tmp[i]); const char *at = (const char *)rl_c("property_getAttributes", 1, tmp[i]);
            NSString *s = nm ? rl_string((uint64_t)nm) : nil; NSString *sa = at ? rl_string((uint64_t)at) : nil;
            if (s.length) [props addObject:@{ @"name": s, @"attrs": sa ?: @"" }]; }
        free(tmp); rl_c("free", 1, a); } }
    d[@"properties"] = props;
    // methods: required/optional x instance/class
    for (int req = 0; req < 2; req++) for (int inst = 0; inst < 2; inst++) {
        NSMutableArray *arrOut = [NSMutableArray array];
        uint64_t t; uint32_t *cb = rl_scratch(16, &t);
        uint64_t a = cb ? rl_c("protocol_copyMethodDescriptionList", 4, p, (uint64_t)req, (uint64_t)inst, t) : 0;
        uint32_t c = cb ? *cb : 0;
        if (a && c) {
            uint64_t *tmp = malloc(sizeof(uint64_t) * c * 2);
            n2i_remote_read(tmp, a, (size_t)c * 16);
            for (uint32_t i = 0; i < c; i++) {
                uint64_t sel = tmp[i * 2], ty = tmp[i * 2 + 1];
                const char *sn = sel ? (const char *)rl_c("sel_getName", 1, sel) : NULL;
                NSString *nm = sn ? rl_string((uint64_t)sn) : nil;
                NSString *ts = ty ? rl_string(ty) : nil;
                if (nm.length) [arrOut addObject:@{ @"name": nm, @"types": ts ?: @"" }];
            }
            free(tmp); rl_c("free", 1, a);
        }
        d[[NSString stringWithFormat:@"%@%@Methods", req ? @"required" : @"optional", inst ? @"Instance" : @"Class"]] = arrOut;
    }
    return d;
}

static NSDictionary *n2i_dladdr_info(uint64_t addr) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"address"] = [NSString stringWithFormat:@"0x%llx", addr];
    uint64_t t; uint64_t *info = rl_scratch(64, &t);
    if (info) {
        memset(info, 0, 64);
        if (rl_c("dladdr", 2, addr, t)) {
            uint64_t fname = info[0], fbase = info[1], sname = info[2], saddr = info[3];
            NSString *fn = fname ? rl_string(fname) : nil; if (fn.length) d[@"image"] = fn;
            uint64_t plain = addr & 0x000000ffffffffffULL;
            if (fbase) { d[@"imageBase"] = [NSString stringWithFormat:@"0x%llx", fbase];
                if (plain >= fbase) d[@"offset"] = [NSString stringWithFormat:@"0x%llx", plain - fbase]; }
            NSString *sn = sname ? rl_string(sname) : nil; if (sn.length) { d[@"symbol"] = sn; d[@"symbolAddress"] = [NSString stringWithFormat:@"0x%llx", saddr]; }
        }
    }
    return d;
}

static NSDictionary *n2i_resolve_impl(NSString *cn, NSString *seln, NSString *kind) {
    uint64_t cls = rl_c("objc_getClass", 1, rl_cstr(cn.UTF8String));
    if (!cls) return @{ @"error": @"class not found" };
    uint64_t target = [kind isEqualToString:@"class"] ? rl_c("object_getClass", 1, cls) : cls;
    uint64_t sel = rl_c("sel_registerName", 1, rl_cstr(seln.UTF8String));
    uint64_t m = rl_c("class_getInstanceMethod", 2, target, sel);
    if (!m) return @{ @"error": @"method not found" };
    uint64_t imp = rl_c("method_getImplementation", 1, m);
    NSMutableDictionary *d = [n2i_dladdr_info(imp) mutableCopy];
    d[@"className"] = cn; d[@"selector"] = seln; d[@"kind"] = kind.length ? kind : @"instance";
    return d;
}

static uint64_t n2i_parse_addr(id v) {
    if ([v isKindOfClass:NSNumber.class]) return [v unsignedLongLongValue];
    if ([v isKindOfClass:NSString.class]) {
        const char *s = [(NSString *)v UTF8String]; if (!s) return 0;
        if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) return strtoull(s + 2, NULL, 16);
        return strtoull(s, NULL, 10);
    }
    return 0;
}

static NSDictionary *n2i_search_methods_global(NSString *q, NSString *clsQ, NSString *kind, NSInteger limit) {
    NSMutableArray *out = [NSMutableArray array];
    NSString *ql = [q lowercaseString];
    NSString *clq = clsQ.length ? [clsQ lowercaseString] : nil;
    if (limit <= 0 || limit > 500) limit = 50;
    for (NSString *cn in n2i_sb_class_names()) {
        if (clq && [cn.lowercaseString rangeOfString:clq].location == NSNotFound) continue;
        uint64_t cls = rl_c("objc_getClass", 1, rl_cstr(cn.UTF8String)); if (!cls) continue;
        for (int side = 0; side < 2; side++) {
            if (side == 0 && [kind isEqualToString:@"class"]) continue;
            if (side == 1 && [kind isEqualToString:@"instance"]) continue;
            uint64_t t; uint32_t *cb = rl_scratch(16, &t); if (!cb) continue;
            uint64_t target = side ? rl_c("object_getClass", 1, cls) : cls;
            uint64_t list = rl_c("class_copyMethodList", 2, target, t);
            uint32_t cnt = *cb;
            if (!list || !cnt) continue;
            uint64_t *tmp = malloc(sizeof(uint64_t) * cnt);
            n2i_remote_read(tmp, list, (size_t)cnt * 8);
            for (uint32_t i = 0; i < cnt; i++) {
                uint64_t m = tmp[i]; if (!m) continue;
                uint64_t sel = rl_c("method_getName", 1, m);
                const char *sn = sel ? (const char *)rl_c("sel_getName", 1, sel) : NULL;
                NSString *nm = sn ? rl_string((uint64_t)sn) : nil;
                if (nm.length && [nm.lowercaseString rangeOfString:ql].location != NSNotFound) {
                    NSString *ts = rl_string(rl_c("method_getTypeEncoding", 1, m));
                    [out addObject:@{ @"class": cn, @"kind": side ? @"class" : @"instance", @"name": nm, @"types": ts ?: @"" }];
                    if ((NSInteger)out.count >= limit) { free(tmp); rl_c("free", 1, list); goto done; }
                }
            }
            free(tmp); rl_c("free", 1, list);
        }
    }
done:
    return @{ @"count": @(out.count), @"methods": out };
}


// ---------------- object registry + UI hierarchy + inspect/invoke ----------------
static NSMutableDictionary<NSString *, NSNumber *> *g_n2i_reg;   // "objN" -> remote pointer
static NSMutableArray<NSString *> *g_n2i_reg_order;

static NSString *n2i_register_obj(uint64_t p) {
    if (!p) return nil;
    if (!g_n2i_reg) { g_n2i_reg = [NSMutableDictionary dictionary]; g_n2i_reg_order = [NSMutableArray array]; }
    for (NSString *k in g_n2i_reg_order) if (g_n2i_reg[k].unsignedLongLongValue == p) return k;
    if (g_n2i_reg_order.count >= 4000) return nil;
    NSString *k = [NSString stringWithFormat:@"obj%lu", (unsigned long)(g_n2i_reg_order.count + 1)];
    g_n2i_reg[k] = @(p); [g_n2i_reg_order addObject:k];
    return k;
}
static uint64_t n2i_obj_for_id(NSString *oid) {
    NSNumber *n = oid.length ? g_n2i_reg[oid] : nil;
    return n ? n.unsignedLongLongValue : 0;
}
static NSString *n2i_desc(uint64_t o) {
    if (!o) return @"";
    uint64_t s = rl_m_retained(o, "description", 0);
    if (!s) return @"";
    uint64_t cs = rl_m(s, "UTF8String", 0);
    NSString *r = cs ? rl_string(cs) : @"";
    rl_release_later(s);
    return r;
}
static NSString *n2i_clsname(uint64_t o) {
    if (!o) return @"";
    uint64_t c = rl_c("object_getClass", 1, o);
    uint64_t nm = c ? rl_c("class_getName", 1, c) : 0;
    return nm ? rl_string(nm) : @"";
}

static NSDictionary *n2i_view_node(uint64_t v, NSInteger depth, NSInteger maxDepth, NSInteger *nodes, NSInteger maxNodes) {
    if (!v || *nodes >= maxNodes) return nil;
    (*nodes)++;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"objectId"] = n2i_register_obj(v) ?: @"";
    d[@"className"] = n2i_clsname(v) ?: @"";
    d[@"description"] = n2i_desc(v) ?: @"";
    if (depth < maxDepth) {
        uint64_t subs = rl_m_retained(v, "subviews", 0);
        if (subs) {
            uint64_t n = rl_m(subs, "count", 0);
            NSMutableArray *ch = [NSMutableArray array];
            for (uint64_t i = 0; i < n && *nodes < maxNodes; i++) {
                uint64_t sv = rl_m_retained(subs, "objectAtIndex:", 1, i);
                if (sv) { NSDictionary *nd = n2i_view_node(sv, depth + 1, maxDepth, nodes, maxNodes); if (nd) [ch addObject:nd]; rl_release_later(sv); }
            }
            rl_release_later(subs);
            if (ch.count) d[@"subviews"] = ch;
        }
    }
    return d;
}

static NSDictionary *n2i_ui_hierarchy(NSInteger maxDepth, NSInteger maxNodes, BOOL includeViews) {
    if (maxDepth <= 0 || maxDepth > 30) maxDepth = 6;
    if (maxNodes <= 0 || maxNodes > 5000) maxNodes = 500;
    NSMutableArray<NSNumber *> *winPtrs = [NSMutableArray array];
    uint64_t app = rl_m_retained(rl_class("UIApplication"), "sharedApplication", 0);
    if (app) {
        uint64_t scenes = rl_m_retained(app, "connectedScenes", 0);
        if (scenes) {
            uint64_t arr = rl_m_retained(scenes, "allObjects", 0);
            uint64_t n = arr ? rl_m(arr, "count", 0) : 0;
            for (uint64_t i = 0; i < n && i < 32; i++) {
                uint64_t sc = rl_m_retained(arr, "objectAtIndex:", 1, i);
                uint64_t wins = sc ? rl_m_retained(sc, "windows", 0) : 0;
                uint64_t wn = wins ? rl_m(wins, "count", 0) : 0;
                for (uint64_t j = 0; j < wn && j < 32; j++) { uint64_t w = rl_m_retained(wins, "objectAtIndex:", 1, j); if (w) [winPtrs addObject:@(w)]; }
                if (wins) rl_release_later(wins);
                if (sc) rl_release_later(sc);
            }
            if (arr) rl_release_later(arr);
            rl_release_later(scenes);
        }
        if (!winPtrs.count) {
            uint64_t wins = rl_m_retained(app, "windows", 0);
            uint64_t wn = wins ? rl_m(wins, "count", 0) : 0;
            for (uint64_t j = 0; j < wn && j < 32; j++) { uint64_t w = rl_m_retained(wins, "objectAtIndex:", 1, j); if (w) [winPtrs addObject:@(w)]; }
            if (wins) rl_release_later(wins);
        }
        rl_release_later(app);
    }
    NSMutableArray *wins = [NSMutableArray array];
    NSInteger nodes = 0;
    for (NSNumber *w in winPtrs) {
        NSDictionary *nd = n2i_view_node(w.unsignedLongLongValue, 0, includeViews ? maxDepth : 0, &nodes, maxNodes);
        if (nd) [wins addObject:nd];
    }
    return @{ @"windowCount": @(wins.count), @"nodeCount": @(nodes), @"windows": wins };
}

static NSDictionary *n2i_inspect_object(NSString *oid, NSString *cn) {
    uint64_t obj = oid.length ? n2i_obj_for_id(oid) : 0;
    uint64_t cls = 0;
    if (!obj && cn.length) cls = rl_c("objc_getClass", 1, rl_cstr(cn.UTF8String));
    if (!obj && !cls) return @{ @"error": @"object not found (pass objectId or className)" };
    if (!cls) cls = rl_c("object_getClass", 1, obj);
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"className"] = n2i_clsname(obj ? obj : cls) ?: @"";
    if (obj) { d[@"objectId"] = oid; d[@"description"] = n2i_desc(obj) ?: @""; }
    d[@"ivars"] = n2i_ivars(cls) ?: @[];
    d[@"properties"] = n2i_properties(cls) ?: @[];
    return d;
}

static NSDictionary *n2i_find_live_objects(NSString *cn, NSInteger limit) {
    if (limit <= 0 || limit > 500) limit = 100;
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *k in g_n2i_reg_order) {
        uint64_t p = g_n2i_reg[k].unsignedLongLongValue;
        NSString *c = n2i_clsname(p);
        if (cn.length && ![c isEqualToString:cn]) continue;
        [out addObject:@{ @"objectId": k, @"className": c ?: @"", @"description": n2i_desc(p) ?: @"" }];
        if ((NSInteger)out.count >= limit) break;
    }
    return @{ @"count": @(out.count), @"objects": out };
}


// 解析 method type encoding，返回每个参数（不含 self/_cmd）的类型字符
static NSArray<NSString *> *n2i_arg_type_chars(NSString *enc) {
    NSMutableArray *out = [NSMutableArray array];
    const char *p = enc.UTF8String; if (!p) return out;
    int idx = 0;   // 0 return, 1 self, 2 sel, 3...
    while (*p) {
        while (*p == 'r' || *p == 'n' || *p == 'N' || *p == 'o' || *p == 'O' || *p == 'R' || *p == 'V' || *p == 'A' || *p == '!') p++;
        char t = *p; if (!t) break;
        // skip type
        if (t == '@' && p[1] == '"') { p += 2; while (*p && *p != '"') p++; if (*p) p++; }
        else if (t == '@' && p[1] == '?') { p += 2; }
        else if (t == '{' || t == '(' || t == '[') {
            char open = t == '{' ? '}' : (t == '(' ? ')' : ']'); int depth = 0;
            while (*p) { if (*p == t) depth++; else if (*p == open) { depth--; if (!depth) { p++; break; } } p++; }
        }
        else if (t == '^') { p++; continue; }   // pointer: the following type is the pointee; treat as pointer
        else p++;
        while (*p >= '0' && *p <= '9') p++;
        if (idx >= 3) [out addObject:[NSString stringWithFormat:@"%c", t]];
        idx++;
    }
    return out;
}

static NSDictionary *n2i_invoke_method(NSDictionary *argsdict) {
    NSString *oid = [argsdict[@"objectId"] isKindOfClass:NSString.class] ? argsdict[@"objectId"] : nil;
    NSString *cn = [argsdict[@"className"] isKindOfClass:NSString.class] ? argsdict[@"className"] : nil;
    NSString *sel = [argsdict[@"selector"] isKindOfClass:NSString.class] ? argsdict[@"selector"] : @"";
    NSArray *argArr = [argsdict[@"arguments"] isKindOfClass:NSArray.class] ? argsdict[@"arguments"] : @[];
    uint64_t recv = oid.length ? n2i_obj_for_id(oid) : 0;
    if (!recv && cn.length) recv = rl_c("objc_getClass", 1, rl_cstr(cn.UTF8String));
    if (!recv) return @{ @"error": @"receiver not found (objectId or className)" };
    if (!sel.length) return @{ @"error": @"missing selector" };
    if (argArr.count > 6) return @{ @"error": @"at most 6 arguments are supported" };
    uint64_t selU = rl_sel(sel.UTF8String);
    uint64_t objCls = rl_c("object_getClass", 1, recv);
    uint64_t m = rl_c("class_getInstanceMethod", 2, objCls, selU);
    if (!m) return @{ @"error": @"method not found on that receiver (className calls class methods, objectId calls instance methods)" };
    NSString *ty = rl_string(rl_c("method_getTypeEncoding", 1, m));
    char rt = ty.length ? ty.UTF8String[0] : '?';

    NSMutableArray *owned = [NSMutableArray array];
    NSArray<NSString *> *argTypes = ty.length ? n2i_arg_type_chars(ty) : @[];
    uint64_t av[6] = {0};
    for (NSUInteger i = 0; i < argArr.count; i++) {
        id a = argArr[i];
        char at = i < argTypes.count ? [argTypes[i] characterAtIndex:0] : '@';
        if (at == '*') {   // C 字符串
            if ([a isKindOfClass:NSString.class]) av[i] = rl_cstr([a UTF8String]);
            else if ([a isKindOfClass:NSNumber.class]) av[i] = [a unsignedLongLongValue];
            continue;
        }
        if ([a isKindOfClass:NSDictionary.class]) {
            if ([a[@"class"] isKindOfClass:NSString.class]) av[i] = rl_c("objc_getClass", 1, rl_cstr([a[@"class"] UTF8String]));
            else if ([a[@"objectId"] isKindOfClass:NSString.class]) av[i] = n2i_obj_for_id(a[@"objectId"]);
            else if ([a[@"selector"] isKindOfClass:NSString.class]) av[i] = rl_sel([a[@"selector"] UTF8String]);
            else if ([a[@"string"] isKindOfClass:NSString.class]) av[i] = rl_export(a[@"string"], owned);
            else if ([a[@"cstring"] isKindOfClass:NSString.class]) av[i] = rl_cstr([a[@"cstring"] UTF8String]);
            else if ([a[@"number"] isKindOfClass:NSNumber.class]) av[i] = [a[@"number"] unsignedLongLongValue];
            continue;
        }
        if (at == '#') { if ([a isKindOfClass:NSString.class]) av[i] = rl_c("objc_getClass", 1, rl_cstr([a UTF8String])); continue; }
        if (at == ':') { if ([a isKindOfClass:NSString.class]) av[i] = rl_sel([a UTF8String]); continue; }
        if (at == '@') {
            if ([a isKindOfClass:NSString.class]) av[i] = rl_export(a, owned);
            else if ([a isKindOfClass:NSNumber.class]) { NSNumber *n = a; if (strcmp([n objCType], "d") == 0 || strcmp([n objCType], "f") == 0) av[i] = rl_export(@([n doubleValue]), owned); else av[i] = rl_export(@([n longLongValue]), owned); }
            else if ([a isKindOfClass:NSNull.class]) av[i] = 0;
            continue;
        }
        // 数值/其它：按整数传
        if ([a isKindOfClass:NSNumber.class]) av[i] = [a unsignedLongLongValue];
        else if ([a isKindOfClass:NSString.class]) av[i] = [a longLongValue];
    }
    uint64_t r = 0;
    const char *s = sel.UTF8String;
    if (rt == '@') {
        switch (argArr.count) {
            case 0: r = rl_m_retained(recv, s, 0); break;
            case 1: r = rl_m_retained(recv, s, 1, av[0]); break;
            case 2: r = rl_m_retained(recv, s, 2, av[0], av[1]); break;
            case 3: r = rl_m_retained(recv, s, 3, av[0], av[1], av[2]); break;
            case 4: r = rl_m_retained(recv, s, 4, av[0], av[1], av[2], av[3]); break;
            case 5: r = rl_m_retained(recv, s, 5, av[0], av[1], av[2], av[3], av[4]); break;
            case 6: r = rl_m_retained(recv, s, 6, av[0], av[1], av[2], av[3], av[4], av[5]); break;
        }
    } else {
        switch (argArr.count) {
            case 0: r = rl_m(recv, s, 0); break;
            case 1: r = rl_m(recv, s, 1, av[0]); break;
            case 2: r = rl_m(recv, s, 2, av[0], av[1]); break;
            case 3: r = rl_m(recv, s, 3, av[0], av[1], av[2]); break;
            case 4: r = rl_m(recv, s, 4, av[0], av[1], av[2], av[3]); break;
            case 5: r = rl_m(recv, s, 5, av[0], av[1], av[2], av[3], av[4]); break;
            case 6: r = rl_m(recv, s, 6, av[0], av[1], av[2], av[3], av[4], av[5]); break;
        }
    }
    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    res[@"returnType"] = ty ?: @"";
    if (rt == '@') {
        res[@"result"] = n2i_desc(r) ?: @"";
        if (r) res[@"objectId"] = n2i_register_obj(r) ?: @"";
        else res[@"result"] = @"(nil)";
    } else if (strchr("qQiIsSCB", rt)) {
        res[@"result"] = @((long long)r);
    } else {
        res[@"resultRaw"] = [NSString stringWithFormat:@"0x%llx", r];
    }
    rl_release_owned(owned);
    return res;
}


// ---------------- method hooks & traces ----------------
typedef struct {
    int used, token, mode, isTrace;      // mode: 0 noop, 1 return_constant, 2 call_original
    char cls[128], sel[256];
    char retType;
    long long calls;
    long long cint; double cdbl;
    char lastReceiver[256];
    // trace events
    int nev; struct { double t; long long a0, a1, a2, a3; } ev[64];
} n2i_hook_t;
static n2i_hook_t g_hk[32];


// generic hook 的 frame 参数是本地值（对象是 RLProxy），转成本地可读对象
static id n2i_localize_obj(id v) {
    if (!v) return nil;
    RLProxy *p = rl_as_proxy(v);
    if (!p) return v;
    int keep = 0; id local = rl_import(p.remote, 0, keep);
    return local ?: v;
}

static void n2i_hk_cb(void *ctx, const char *types, int token, uint8_t *frame, uint8_t *ret) {
    int idx = (int)(intptr_t)ctx; if (idx < 0 || idx >= 32) { rl_hook_orig(token, frame, ret); return; }
    n2i_hook_t *h = &g_hk[idx]; if (!h->used) { rl_hook_orig(token, frame, ret); return; }
    h->calls++;
    if (h->isTrace) {
        if (h->nev < 64) { struct { double t; long long a0, a1, a2, a3; } *e = &h->ev[h->nev++];
            e->t = CFAbsoluteTimeGetCurrent(); e->a0 = (long long)RL_X(frame, 2); e->a1 = (long long)RL_X(frame, 3); e->a2 = (long long)RL_X(frame, 4); e->a3 = (long long)RL_X(frame, 5);
            // first argument that is an object: its description (best effort)
            if (types && types[2] == '@' && RL_X(frame, 2)) { id ao = (__bridge id)(void *)RL_X(frame, 2); NSString *ds = nil; @try { ds = [ao description]; } @catch (id e) { } if (ds.length) snprintf(h->lastReceiver, sizeof h->lastReceiver, "%s", ds.UTF8String); }
        }
        rl_hook_orig(token, frame, ret);
        return;
    }
    if (h->mode == 0) { memset(ret, 0, RL_FRAME); return; }      // noop
    if (h->mode == 1) {                                          // return constant
        memset(ret, 0, RL_FRAME);
        if (h->retType == '@' || h->retType == 'v') return;
        if (h->retType == 'd' || h->retType == 'f') { memcpy(ret + 0x50, &h->cdbl, 8); return; }
        RL_X(ret, 0) = (uint64_t)h->cint; return;
    }
    rl_hook_orig(token, frame, ret);
}

static n2i_hook_t *n2i_hook_slot(int *outIdx) {
    for (int i = 0; i < 32; i++) if (!g_hk[i].used) { memset(&g_hk[i], 0, sizeof g_hk[i]); g_hk[i].used = 1; *outIdx = i; return &g_hk[i]; }
    return NULL;
}

static NSDictionary *n2i_start_hook_trace(NSDictionary *args, int isTrace) {
    NSString *cn = [args[@"className"] isKindOfClass:NSString.class] ? args[@"className"] : @"";
    NSString *sn = [args[@"selector"] isKindOfClass:NSString.class] ? args[@"selector"] : @"";
    if (!cn.length || !sn.length) return @{ @"error": @"className and selector are required" };
    Class cls = rl_getClass(cn.UTF8String);
    if (!cls) return @{ @"error": @"class not found in SpringBoard" };
    SEL sel = NSSelectorFromString(sn);
    int idx = -1; n2i_hook_t *h = n2i_hook_slot(&idx);
    if (!h) return @{ @"error": @"too many hooks (32)" };
    strlcpy(h->cls, cn.UTF8String, sizeof h->cls); strlcpy(h->sel, sn.UTF8String, sizeof h->sel);
    h->isTrace = isTrace;
    // kind: instance / class / auto（先当实例方法，失败再试类方法的元类）
    NSString *kindArg = [args[@"kind"] isKindOfClass:NSString.class] ? args[@"kind"] : @"auto";
    if ([kindArg isEqualToString:@"class"]) cls = rl_object_getClass((id)cls);
    if (isTrace) h->mode = 2;
    else {
        NSString *mode = [args[@"mode"] isKindOfClass:NSString.class] ? args[@"mode"] : @"noop";
        h->mode = [mode isEqualToString:@"noop"] ? 0 : [mode hasPrefix:@"return"] ? 1 : 2;
        id rv = args[@"returnValue"];
        if ([rv isKindOfClass:NSNumber.class]) { h->cint = [rv longLongValue]; h->cdbl = [rv doubleValue]; }
        else if ([rv isKindOfClass:NSString.class]) { h->cdbl = [rv doubleValue]; h->cint = [rv longLongValue]; }
    }
    int token = rl_hook_generic(cls, sel, (rl_generic_hook_t)n2i_hk_cb, (void *)(intptr_t)idx);
    if (token < 0 && [kindArg isEqualToString:@"auto"]) {
        Class metaCls = rl_object_getClass((id)rl_getClass(cn.UTF8String));
        if (metaCls) token = rl_hook_generic(metaCls, sel, (rl_generic_hook_t)n2i_hk_cb, (void *)(intptr_t)idx);
    }
    if (token < 0) { h->used = 0; return @{ @"error": @"hook failed (method not found or hook engine unavailable)" }; }
    h->token = token;
    // return type
    uint64_t rcls = rl_c("objc_getClass", 1, rl_cstr(cn.UTF8String));
    uint64_t m = rl_c("class_getInstanceMethod", 2, rcls, rl_sel(sn.UTF8String));
    NSString *ty = m ? rl_string(rl_c("method_getTypeEncoding", 1, m)) : @"";
    h->retType = ty.length ? [ty characterAtIndex:0] : 'v';
    return @{ @"hookId": [NSString stringWithFormat:@"h%d", idx], @"className": cn, @"selector": sn, @"mode": isTrace ? @"trace" : (h->mode == 0 ? @"noop" : h->mode == 1 ? @"return_constant" : @"call_original"), @"returnType": ty ?: @"" };
}

static NSDictionary *n2i_hook_by_id(NSString *hid, int *idxOut) {
    if (!hid.length) return nil;
    int idx = atoi(hid.UTF8String + (([hid characterAtIndex:0] == 'h' || [hid characterAtIndex:0] == 't') ? 1 : 0));
    if (idx < 0 || idx >= 32 || !g_hk[idx].used) return nil;
    if (idxOut) *idxOut = idx; return @{ @"hookId": hid };
}

static NSDictionary *n2i_hook_list(NSDictionary *args) {
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 0; i < 32; i++) if (g_hk[i].used) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        d[@"hookId"] = [NSString stringWithFormat:@"h%d", i]; d[@"className"] = @(g_hk[i].cls); d[@"selector"] = @(g_hk[i].sel);
        d[@"mode"] = g_hk[i].isTrace ? @"trace" : (g_hk[i].mode == 0 ? @"noop" : g_hk[i].mode == 1 ? @"return_constant" : @"call_original");
        d[@"calls"] = @(g_hk[i].calls);
        if (g_hk[i].isTrace) { d[@"events"] = @(g_hk[i].nev); if (g_hk[i].lastReceiver[0]) d[@"lastArgDescription"] = @(g_hk[i].lastReceiver); }
        [out addObject:d];
    }
    return @{ @"count": @(out.count), @"hooks": out };
}

static NSDictionary *n2i_stop_hook(NSString *hid) {
    int idx = -1; if (!n2i_hook_by_id(hid, &idx)) return @{ @"error": @"hook not found" };
    if (g_hk[idx].isTrace) g_hk[idx].isTrace = 0;
    // 还原：改成 call_original（引擎不再摘链，等价于停用）
    g_hk[idx].mode = 2; return @{ @"ok": @YES, @"hookId": hid, @"note": @"hook is now pass-through (original runs)" };
}

static NSDictionary *n2i_trace_get(NSString *hid) {
    int idx = -1; if (!n2i_hook_by_id(hid, &idx)) return @{ @"error": @"trace not found" };
    n2i_hook_t *h = &g_hk[idx];
    NSMutableArray *ev = [NSMutableArray array];
    for (int i = 0; i < h->nev; i++) [ev addObject:@{ @"t": @(h->ev[i].t), @"a0": [NSString stringWithFormat:@"0x%llx", (unsigned long long)h->ev[i].a0], @"a1": [NSString stringWithFormat:@"0x%llx", (unsigned long long)h->ev[i].a1], @"a2": [NSString stringWithFormat:@"0x%llx", (unsigned long long)h->ev[i].a2], @"a3": [NSString stringWithFormat:@"0x%llx", (unsigned long long)h->ev[i].a3] }];
    return @{ @"traceId": hid, @"className": @(h->cls), @"selector": @(h->sel), @"calls": @(h->calls), @"events": ev, @"lastArgDescription": @(h->lastReceiver) };
}

// ---------------- network recording ----------------
static int g_net_on, g_net_bodies, g_net_headers, g_net_max = 200, g_net_bodylimit = 4096;
static NSMutableArray<NSDictionary *> *g_net_recs;
static NSObject *g_net_lock;
static int g_net_hooked, g_net_inhook;
static NSLock *netlock(void) { static dispatch_once_t once; dispatch_once(&once, ^{ g_net_lock = [NSObject new]; }); return (NSLock *)g_net_lock; }

static NSString *n2i_remote_nsstring(uint64_t obj) {
    if (!obj) return nil;
    uint64_t cs = rl_m(obj, "UTF8String", 0);
    return cs ? rl_string(cs) : nil;
}

static void n2i_net_record(NSDictionary *rec) {
    @synchronized ([NSObject class]) { if (!g_net_recs) g_net_recs = [NSMutableArray array];
        if (g_net_recs.count >= (NSUInteger)g_net_max) [g_net_recs removeObjectAtIndex:0];
        [g_net_recs addObject:rec]; }
}

static void n2i_net_cb(void *ctx, const char *types, int token, uint8_t *frame, uint8_t *ret) {
    if (!g_net_on || g_net_inhook) { rl_hook_orig(token, frame, ret); return; }
    g_net_inhook = 1;
    @try {
        int kind = (int)(intptr_t)ctx;      // 0 = request object, 1 = url object
        id arg = (__bridge id)(void *)RL_X(frame, 2);     // 本地值（对象可能是 RLProxy）
        NSMutableDictionary *rec = [NSMutableDictionary dictionary];
        rec[@"id"] = @(g_net_recs.count + 1);
        rec[@"time"] = @(CFAbsoluteTimeGetCurrent());
        if (kind == 0 && arg) {
            id req = n2i_localize_obj(arg);
            @try {
                id u = [req valueForKey:@"URL"];       // 或 [req URL]
                NSString *us = [u isKindOfClass:NSString.class] ? u : ([u respondsToSelector:@selector(absoluteString)] ? [u absoluteString] : nil);
                rec[@"url"] = us ?: @"";
                id m = [req respondsToSelector:@selector(HTTPMethod)] ? [req HTTPMethod] : nil;
                rec[@"method"] = [m isKindOfClass:NSString.class] ? m : @"";
                if (g_net_headers && [req respondsToSelector:@selector(allHTTPHeaderFields)]) {
                    id h = [req allHTTPHeaderFields];
                    id hl = n2i_localize_obj(h);
                    if ([hl isKindOfClass:NSDictionary.class]) rec[@"headers"] = n2i_json_safe(hl);
                }
                if (g_net_bodies && [req respondsToSelector:@selector(HTTPBody)]) {
                    id b = [req HTTPBody];
                    id bl = n2i_localize_obj(b);
                    if ([bl isKindOfClass:NSData.class]) {
                        rec[@"bodyLength"] = @([(NSData *)bl length]);
                        if ([(NSData *)bl length] > 0 && (NSInteger)[(NSData *)bl length] <= g_net_bodylimit) rec[@"bodyBase64"] = [(NSData *)bl base64EncodedStringWithOptions:0];
                    }
                }
            } @catch (id e) { }
        } else if (kind == 1 && arg) {
            id u = n2i_localize_obj(arg);
            NSString *us = nil;
            @try { us = [u respondsToSelector:@selector(absoluteString)] ? [u absoluteString] : nil; } @catch (id e) { }
            if ([us isKindOfClass:NSString.class]) rec[@"url"] = us; else rec[@"url"] = @"";
        }
        if (rec[@"url"]) {
            @synchronized ([NSObject class]) {
                if (!g_net_recs) g_net_recs = [NSMutableArray array];
                if (g_net_recs.count >= (NSUInteger)g_net_max) [g_net_recs removeObjectAtIndex:0];
                rec[@"id"] = @(g_net_recs.count ? ([g_net_recs.lastObject[@"id"] integerValue] + 1) : 1);
                [g_net_recs addObject:rec];
            }
        }
    } @catch (id e) { }
    g_net_inhook = 0;
    rl_hook_orig(token, frame, ret);
}

static void n2i_net_install(void) {
    if (g_net_hooked) return; g_net_hooked = 1;
    Class cls = rl_getClass("NSURLSession"); if (!cls) return;
    const char *sels[] = { "dataTaskWithRequest:completionHandler:", "dataTaskWithRequest:", "downloadTaskWithRequest:", "downloadTaskWithRequest:completionHandler:", "uploadTaskWithRequest:fromData:", NULL };
    for (int i = 0; sels[i]; i++) rl_hook_generic(cls, NSSelectorFromString(@(sels[i])), (rl_generic_hook_t)n2i_net_cb, (void *)0);
    const char *urlsels[] = { "dataTaskWithURL:completionHandler:", "dataTaskWithURL:", "downloadTaskWithURL:", NULL };
    for (int i = 0; urlsels[i]; i++) rl_hook_generic(cls, NSSelectorFromString(@(urlsels[i])), (rl_generic_hook_t)n2i_net_cb, (void *)1);
}

// ---------------- data / files / defaults ----------------
static id n2i_json_safe(id v) {
    if (!v) return [NSNull null];
    if ([v isKindOfClass:NSString.class] || [v isKindOfClass:NSNumber.class] || [v isKindOfClass:NSNull.class]) return v;
    if ([v isKindOfClass:NSArray.class]) { NSMutableArray *a = [NSMutableArray array]; for (id x in (NSArray *)v) [a addObject:n2i_json_safe(x)]; return a; }
    if ([v isKindOfClass:NSDictionary.class]) { NSMutableDictionary *d = [NSMutableDictionary dictionary]; for (id k in (NSDictionary *)v) d[[k description]] = n2i_json_safe(v[k]); return d; }
    if ([v isKindOfClass:NSData.class]) return [NSString stringWithFormat:@"<data %lu bytes>", (unsigned long)[(NSData *)v length]];
    return [v description] ?: @"";
}

static uint64_t n2i_send_owned(NSString *str, NSMutableArray *owned) { return str.length ? rl_export(str, owned) : 0; }

static NSDictionary *n2i_user_defaults(NSString *query) {
    uint64_t ud = rl_m_retained(rl_class("NSUserDefaults"), "standardUserDefaults", 0);
    uint64_t dict = ud ? rl_m_retained(ud, "dictionaryRepresentation", 0) : 0;
    id local = dict ? rl_import(dict, 0, 0) : nil;
    if (dict) rl_release_later(dict); if (ud) rl_release_later(ud);
    if (![local isKindOfClass:NSDictionary.class]) return @{ @"error": @"could not read SpringBoard defaults" };
    NSString *q = query.length ? [query lowercaseString] : nil;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (id k in [(NSDictionary *)local allKeys]) {
        NSString *ks = [k description];
        if (q.length && [ks.lowercaseString rangeOfString:q].location == NSNotFound) continue;
        out[ks] = n2i_json_safe(local[k]);
        if (out.count >= 500) break;
    }
    return @{ @"count": @(out.count), @"defaults": out };
}

static NSDictionary *n2i_app_paths(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    uint64_t b = rl_m_retained(rl_class("NSBundle"), "mainBundle", 0);
    if (b) {
        const char *keys[] = { "bundlePath", "resourcePath", "executablePath", "bundleIdentifier", NULL };
        for (int i = 0; keys[i]; i++) { uint64_t so = rl_m_retained(b, keys[i], 0); NSString *s = so ? n2i_remote_nsstring(so) : nil; if (so) rl_release_later(so); if (s.length) d[@(keys[i])] = s; }
        rl_release_later(b);
    }
    uint64_t home = rl_c("NSHomeDirectory", 0); if (home) { NSString *s = rl_string(home); if (s.length) d[@"home"] = s; }
    uint64_t tmp = rl_c("NSTemporaryDirectory", 0); if (tmp) { NSString *s = rl_string(tmp); if (s.length) d[@"tmp"] = s; }
    return d;
}

static NSData *n2i_any_file_data(NSString *path);
static NSDictionary *n2i_list_files(NSString *path, NSInteger limit) {
    if (!path.length) return @{ @"error": @"missing path" };
    if (limit <= 0 || limit > 5000) limit = 500;
    NSMutableArray *owned = [NSMutableArray array];
    uint64_t fm = rl_m_retained(rl_class("NSFileManager"), "defaultManager", 0);
    uint64_t arr = fm ? rl_m_retained(fm, "contentsOfDirectoryAtPath:error:", 2, n2i_send_owned(path, owned), 0) : 0;
    id local = arr ? rl_import(arr, 0, 0) : nil; if (arr) rl_release_later(arr); if (fm) rl_release_later(fm); rl_release_owned(owned);
    if (![local isKindOfClass:NSArray.class]) return @{ @"error": @"cannot list directory" };
    NSMutableArray *out = [NSMutableArray array];
    for (id n in (NSArray *)local) { [out addObject:[n description]]; if ((NSInteger)out.count >= limit) break; }
    return @{ @"path": path, @"count": @(out.count), @"files": out };
}

static NSDictionary *n2i_read_file(NSString *path, NSInteger maxBytes) {
    if (!path.length) return @{ @"error": @"missing path" };
    id local = n2i_any_file_data(path);
    if (![local isKindOfClass:NSData.class]) return @{ @"error": @"cannot read file" };
    NSData *d = local; NSInteger total = (NSInteger)d.length;
    if (maxBytes > 0 && d.length > (NSUInteger)maxBytes) d = [d subdataWithRange:NSMakeRange(0, (NSUInteger)maxBytes)];
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    r[@"path"] = path; r[@"size"] = @(total); r[@"returned"] = @(d.length);
    r[@"base64"] = [d base64EncodedStringWithOptions:0];
    NSString *txt = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (txt && d.length && [txt canBeConvertedToEncoding:NSUTF8StringEncoding]) r[@"text"] = txt.length > 20000 ? [txt substringToIndex:20000] : txt;
    return r;
}

static NSDictionary *n2i_read_plist(NSString *path) {
    if (!path.length) return @{ @"error": @"missing path" };
    NSMutableArray *owned = [NSMutableArray array];
    uint64_t ps = n2i_send_owned(path, owned);
    uint64_t obj = rl_m_retained(rl_class("NSDictionary"), "dictionaryWithContentsOfFile:", 1, ps);
    if (!obj) obj = rl_m_retained(rl_class("NSArray"), "arrayWithContentsOfFile:", 1, ps);
    id local = obj ? rl_import(obj, 0, 0) : nil; if (obj) rl_release_later(obj); rl_release_owned(owned);
    if (!local) { local = [NSDictionary dictionaryWithContentsOfFile:path] ?: [NSArray arrayWithContentsOfFile:path]; }
    if (!local) return @{ @"error": @"cannot read plist" };
    return @{ @"path": path, @"value": n2i_json_safe(local) };
}

// ---------------- sqlite (本地 sqlite3，数据可用 SpringBoard 读出后内存反序列化) ----------------
static NSData *n2i_any_file_data(NSString *path) {
    NSMutableArray *owned = [NSMutableArray array];
    uint64_t fm = rl_m_retained(rl_class("NSFileManager"), "defaultManager", 0);
    uint64_t d = fm ? rl_m_retained(fm, "contentsAtPath:", 1, n2i_send_owned(path, owned)) : 0;
    rl_release_owned(owned);
    NSData *result = nil;
    if (d) {
        uint64_t n = rl_m(d, "length", 0);
        if (n == 0) result = [NSData data];
        else if (n <= 0x40000) { id w = rl_import(d, 0, 0); if ([w isKindOfClass:NSData.class] && !rl_as_proxy(w)) result = w; }
        else {
            // 大文件：分块 subdataWithRange:（NSRange 走 x2/x3 两个寄存器）
            NSMutableData *out = [NSMutableData dataWithCapacity:(NSUInteger)n];
            uint64_t off = 0; BOOL ok = YES;
            while (off < n) {
                uint64_t len = n - off; if (len > 0x30000) len = 0x30000;
                uint64_t sub = rl_m_retained(d, "subdataWithRange:", 2, off, len);
                id c = sub ? rl_import(sub, 0, 0) : nil;
                if (sub) rl_release_later(sub);
                if (![c isKindOfClass:NSData.class] || rl_as_proxy(c) || [(NSData *)c length] != len) { ok = NO; break; }
                [out appendData:c]; off += len;
            }
            if (ok && out.length == n) result = out;
        }
        rl_release_later(d);
    }
    if (fm) rl_release_later(fm);
    if (!result) result = [NSData dataWithContentsOfFile:path];
    return result;
}

// 先把数据（可能由 SpringBoard 读出）落盘到本 App 的临时文件，再用只读方式打开，避免 sqlite3_deserialize 在设备库上崩溃
static sqlite3 *n2i_sqlite_open_path(NSString *path, NSString **tmpOut) {
    if (!path.length) return NULL;
    NSData *d = n2i_any_file_data(path); if (!d.length) { NSLog(@"[N2I] sqlite: no data for %@", path); return NULL; }
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"n2i-%@.sqlite", NSUUID.UUID.UUIDString]];
    if (![d writeToFile:tmp atomically:YES]) { NSLog(@"[N2I] sqlite: write failed %@", tmp); return NULL; }
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(tmp.UTF8String, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc != SQLITE_OK) { NSLog(@"[N2I] sqlite: open rc=%d msg=%s path=%@ len=%lu", rc, db ? sqlite3_errmsg(db) : "?", tmp, (unsigned long)d.length); if (db) sqlite3_close(db); [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil]; return NULL; }
    NSLog(@"[N2I] sqlite: opened %@ (%lu bytes) -> %@", path, (unsigned long)d.length, tmp);
    if (tmpOut) *tmpOut = tmp;
    return db;
}
static void n2i_sqlite_close(sqlite3 *db, NSString *tmp) { if (db) sqlite3_close(db); if (tmp) [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil]; }

static NSDictionary *n2i_sqlite_schema(NSString *path) {
    NSString *tmp = nil; sqlite3 *db = n2i_sqlite_open_path(path, &tmp);
    if (!db) return @{ @"error": @"cannot open sqlite file" };
    NSMutableArray *items = [NSMutableArray array];
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, "SELECT type, name, sql FROM sqlite_master ORDER BY type, name LIMIT 500", -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            NSMutableDictionary *o = [NSMutableDictionary dictionary];
            const char *ty = (const char *)sqlite3_column_text(st, 0), *nm = (const char *)sqlite3_column_text(st, 1), *sq = (const char *)sqlite3_column_text(st, 2);
            o[@"type"] = ty ? @(ty) : @""; o[@"name"] = nm ? @(nm) : @""; o[@"sql"] = sq ? @(sq) : @"";
            [items addObject:o];
        }
        sqlite3_finalize(st);
    }
    n2i_sqlite_close(db, tmp);
    return @{ @"path": path, @"count": @(items.count), @"schema": items };
}

static NSDictionary *n2i_sqlite_query(NSString *path, NSString *sql, NSInteger limit) {
    if (!sql.length) return @{ @"error": @"missing sql" };
    NSString *up = [[sql stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] uppercaseString];
    if (!([up hasPrefix:@"SELECT"] || [up hasPrefix:@"WITH"] || [up hasPrefix:@"PRAGMA"] || [up hasPrefix:@"EXPLAIN"])) return @{ @"error": @"only read-only statements (SELECT/WITH/PRAGMA/EXPLAIN) are allowed" };
    if (limit <= 0 || limit > 2000) limit = 200;
    NSString *tmp = nil; sqlite3 *db = n2i_sqlite_open_path(path, &tmp);
    if (!db) return @{ @"error": @"cannot open sqlite file" };
    NSMutableArray *rows = [NSMutableArray array]; NSMutableArray *cols = [NSMutableArray array];
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &st, NULL) == SQLITE_OK) {
        int nc = sqlite3_column_count(st);
        for (int i = 0; i < nc; i++) { const char *n = sqlite3_column_name(st, i); [cols addObject:n ? @(n) : @""]; }
        while (sqlite3_step(st) == SQLITE_ROW && (NSInteger)rows.count < limit) {
            NSMutableDictionary *row = [NSMutableDictionary dictionary];
            for (int i = 0; i < nc; i++) {
                const unsigned char *t = sqlite3_column_text(st, i);
                row[cols[i]] = t ? @((const char *)t) : [NSNull null];
            }
            [rows addObject:row];
        }
        sqlite3_finalize(st);
    } else { NSString *e = @(sqlite3_errmsg(db)); n2i_sqlite_close(db, tmp); return @{ @"error": e ?: @"sql error" }; }
    n2i_sqlite_close(db, tmp);
    return @{ @"columns": cols, @"rowCount": @(rows.count), @"rows": rows };
}

// ---------------- table views ----------------
static NSDictionary *n2i_visible_table_rows(NSInteger limit) {
    if (limit <= 0 || limit > 200) limit = 50;
    NSMutableArray *out = [NSMutableArray array];
    NSArray *keys = [g_n2i_reg_order copy] ?: @[];
    for (NSString *k in keys) {
        uint64_t p = g_n2i_reg[k].unsignedLongLongValue; if (!p) continue;
        NSString *cn = n2i_clsname(p);
        if ([cn rangeOfString:@"UITableView"].location == NSNotFound) continue;
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        d[@"objectId"] = k; d[@"className"] = cn; d[@"description"] = n2i_desc(p);
        uint64_t secs = rl_m(p, "numberOfSections", 0);
        d[@"sections"] = @(secs);
        uint64_t vis = rl_m_retained(p, "indexPathsForVisibleRows", 0);
        NSMutableArray *visRows = [NSMutableArray array];
        if (vis) { uint64_t n = rl_m(vis, "count", 0);
            for (uint64_t i = 0; i < n && i < 64; i++) { uint64_t ip = rl_m_retained(vis, "objectAtIndex:", 1, i); if (ip) { NSString *s = n2i_desc(ip); if (s.length) [visRows addObject:s]; rl_release_later(ip); } } rl_release_later(vis); }
        d[@"visibleRows"] = visRows;
        uint64_t dl = rl_m_retained(p, "delegate", 0), ds = rl_m_retained(p, "dataSource", 0);
        if (dl) { d[@"delegate"] = n2i_clsname(dl) ?: @""; rl_release_later(dl); }
        if (ds) { d[@"dataSource"] = n2i_clsname(ds) ?: @""; rl_release_later(ds); }
        [out addObject:d];
        if ((NSInteger)out.count >= limit) break;
    }
    if (!out.count) return @{ @"count": @0, @"tableViews": @[], @"note": @"no UITableView found in the object registry yet — call get_ui_hierarchy first" };
    return @{ @"count": @(out.count), @"tableViews": out };
}

static NSDictionary *n2i_select_table_row(NSString *oid, NSInteger section, NSInteger row) {
    uint64_t tv = oid.length ? n2i_obj_for_id(oid) : 0;
    if (!tv) return @{ @"error": @"tableViewObjectId not found" };
    uint64_t ip = rl_m_retained(rl_class("NSIndexPath"), "indexPathForRow:inSection:", 2, (uint64_t)row, (uint64_t)section);
    if (!ip) return @{ @"error": @"could not make NSIndexPath" };
    rl_m(tv, "selectRowAtIndexPath:animated:scrollPosition:", 3, ip, 1ull, 0ull);
    uint64_t dl = rl_m_retained(tv, "delegate", 0);
    if (dl) rl_m(dl, "tableView:didSelectRowAtIndexPath:", 2, tv, ip);
    if (dl) rl_release_later(dl); rl_release_later(ip);
    return @{ @"ok": @YES, @"tableViewObjectId": oid, @"section": @(section), @"row": @(row) };
}

// ---------------- HTTP ----------------
static NSData *n2i_json(id obj) {
    return [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil] ?: [NSData data];
}

static NSString *const kN2IWebPage =
@"<!DOCTYPE html><html lang=\"zh\"><head><meta charset=\"utf-8\">"
"<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
"<title>SpringBoard Runtime</title>"
"<style>body{font-family:-apple-system,Menlo,monospace;background:#111;color:#eee;margin:0;padding:12px}"
"h1{font-size:16px;margin:0 0 8px}#q{width:100%;box-sizing:border-box;padding:8px;font-size:15px;border-radius:8px;border:1px solid #444;background:#222;color:#eee}"
"ul{list-style:none;padding:0;margin:8px 0}li{padding:4px 2px;border-bottom:1px solid #222;cursor:pointer;color:#9cf}"
"li:hover{background:#1a1a1a}#det{white-space:pre-wrap;font-size:12px;color:#cfc;background:#1a1a1a;padding:8px;border-radius:8px;min-height:40px}"
".m{color:#8f8}.t{color:#888;font-size:11px}</style></head><body>"
"<h1>SpringBoard Objective-C Runtime</h1>"
"<input id=\"q\" placeholder=\"搜索 class...\">"
"<div id=\"status\" class=\"t\"></div><ul id=\"list\"></ul><pre id=\"det\"></pre>"
"<script>"
"let all=[],shown=[];"
"function esc(s){return s.replace(/[<>&]/g,c=>({'<':'&lt;','>':'&gt;','&':'&amp;'}[c]))}"
"function render(){let q=document.getElementById('q').value.toLowerCase();"
"shown=all.filter(x=>x.toLowerCase().includes(q)).slice(0,300);"
"document.getElementById('status').textContent=all.length+' classes, showing '+shown.length;"
"document.getElementById('list').innerHTML=shown.map(n=>'<li data-n=\"'+esc(n)+'\">'+esc(n)+'</li>').join('');}"
"document.getElementById('q').oninput=render;"
"document.getElementById('list').onclick=e=>{let n=e.target.dataset.n;if(!n)return;"
"document.getElementById('det').textContent='loading '+n+' ...';"
"fetch('/api/class?name='+encodeURIComponent(n)).then(r=>r.json()).then(d=>{"
"let s='class '+d.name+(d.superclass?' : '+d.superclass:'')+'\\n';"
"s+='\\n== instance methods ==\\n'+d.instanceMethods.map(m=>'  - '+m.name+'  '+m.types).join('\\n')+'\\n';"
"s+='\\n== class methods ==\\n'+d.classMethods.map(m=>'  + '+m.name+'  '+m.types).join('\\n')+'\\n';"
"s+='\\n== ivars ==\\n'+d.ivars.map(i=>'  '+i.type+' '+i.name+' @'+i.offset).join('\\n')+'\\n';"
"s+='\\n== properties ==\\n'+d.properties.map(p=>'  '+p.name+'  '+p.attrs).join('\\n');"
"document.getElementById('det').textContent=s;});};"
"fetch('/api/classes').then(r=>r.json()).then(d=>{all=d.classes||[];render();});"
"</script></body></html>";


// ---------------- MCP (Streamable HTTP, /mcp) ----------------
static NSArray<NSDictionary *> *n2i_mcp_tools(void) {
    return @[
        @{ @"name": @"runtime_health", @"title": @"Runtime health", @"description": @"SpringBoard runtime info and number of loaded Objective-C classes.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{} } },
        @{ @"name": @"list_runtime_classes", @"title": @"List classes", @"description": @"List or search loaded Objective-C class names in SpringBoard.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"query": @{ @"type": @"string" }, @"limit": @{ @"type": @"integer", @"minimum": @1, @"maximum": @5000 } } } },
        @{ @"name": @"get_runtime_class", @"title": @"Get class metadata", @"description": @"Superclass, instance/class methods, ivars and properties of a class.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"className": @{ @"type": @"string" } }, @"required": @[ @"className" ] } },
        @{ @"name": @"search_class_methods", @"title": @"Search class methods", @"description": @"Search instance/class methods of one class by substring.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"className": @{ @"type": @"string" }, @"query": @{ @"type": @"string" }, @"kind": @{ @"type": @"string", @"enum": @[ @"any", @"instance", @"class" ] } }, @"required": @[ @"className", @"query" ] } },
        @{ @"name": @"generate_class_header", @"title": @"Generate class header", @"description": @"Generate an Objective-C interface text from runtime metadata.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"className": @{ @"type": @"string" } }, @"required": @[ @"className" ] } },
        @{ @"name": @"get_class_metadata", @"title": @"Get class metadata", @"description": @"Alias of get_runtime_class: ivars, properties, superclass, methods.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"className": @{ @"type": @"string" } }, @"required": @[ @"className" ] } },
        @{ @"name": @"search_runtime_methods_global", @"title": @"Search all runtime methods", @"description": @"Search selectors across all loaded classes (slow over the bridge; use query/classQuery to narrow).",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"query": @{ @"type": @"string" }, @"classQuery": @{ @"type": @"string" }, @"kind": @{ @"type": @"string", @"enum": @[ @"any", @"instance", @"class" ] }, @"limit": @{ @"type": @"integer", @"minimum": @1, @"maximum": @500 } }, @"required": @[ @"query" ] } },
        @{ @"name": @"list_loaded_images", @"title": @"List loaded images", @"description": @"List loaded Mach-O images (paths) in SpringBoard.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"query": @{ @"type": @"string" }, @"limit": @{ @"type": @"integer", @"minimum": @1, @"maximum": @2000 } } } },
        @{ @"name": @"list_classes_in_image", @"title": @"List classes in image", @"description": @"List Objective-C classes belonging to a loaded image path.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"image": @{ @"type": @"string" }, @"limit": @{ @"type": @"integer", @"minimum": @1, @"maximum": @5000 } }, @"required": @[ @"image" ] } },
        @{ @"name": @"list_runtime_protocols", @"title": @"List protocols", @"description": @"List or search registered Objective-C protocols.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"query": @{ @"type": @"string" }, @"limit": @{ @"type": @"integer", @"minimum": @1, @"maximum": @5000 } } } },
        @{ @"name": @"get_runtime_protocol", @"title": @"Get protocol", @"description": @"Get adopted protocols, properties and required/optional methods of a protocol.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"protocolName": @{ @"type": @"string" } }, @"required": @[ @"protocolName" ] } },
        @{ @"name": @"symbolicate_address", @"title": @"Symbolicate address", @"description": @"Resolve an address (hex string or number) to image, offset and symbol via dladdr in SpringBoard.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"address": @{ @"type": @[ @"string", @"integer" ] } }, @"required": @[ @"address" ] } },
        @{ @"name": @"resolve_method_implementation", @"title": @"Resolve method implementation", @"description": @"Read the current IMP of a method and symbolicate it.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"className": @{ @"type": @"string" }, @"selector": @{ @"type": @"string" }, @"kind": @{ @"type": @"string", @"enum": @[ @"instance", @"class" ] } }, @"required": @[ @"className", @"selector" ] } },
        @{ @"name": @"get_ui_hierarchy", @"title": @"Get UI hierarchy", @"description": @"Capture SpringBoard's windows / scenes view hierarchy and register returned object IDs.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"maxDepth": @{ @"type": @"integer", @"minimum": @1, @"maximum": @30 }, @"maxNodes": @{ @"type": @"integer", @"minimum": @1, @"maximum": @5000 }, @"includeViews": @{ @"type": @"boolean" } } } },
        @{ @"name": @"inspect_object", @"title": @"Inspect object", @"description": @"Inspect a registered live object (objectId) or a class (className) and its ivars.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"objectId": @{ @"type": @"string" }, @"className": @{ @"type": @"string" } } } },
        @{ @"name": @"find_live_objects", @"title": @"Find discovered live objects", @"description": @"Find weakly-held live objects previously discovered through UI inspection or method results.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"className": @{ @"type": @"string" }, @"limit": @{ @"type": @"integer", @"minimum": @1, @"maximum": @500 } } } },
        @{ @"name": @"invoke_method", @"title": @"Invoke Objective-C method", @"description": @"DANGEROUS: Invoke a class or registered object method (up to 6 integer/pointer/string arguments).",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"className": @{ @"type": @"string" }, @"objectId": @{ @"type": @"string" }, @"selector": @{ @"type": @"string" }, @"arguments": @{ @"type": @"array", @"items": @{} } }, @"required": @[ @"selector" ] } },
        @{ @"name": @"start_method_hook", @"title": @"Start method hook", @"description": @"DANGEROUS: Hook a class or instance method at runtime. mode: noop | return_constant | call_original.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"className": @{ @"type": @"string" }, @"selector": @{ @"type": @"string" }, @"mode": @{ @"type": @"string", @"enum": @[ @"noop", @"return_constant", @"call_original" ] }, @"returnValue": @{} }, @"required": @[ @"className", @"selector", @"mode" ] } },
        @{ @"name": @"list_method_hooks", @"title": @"List method hooks", @"description": @"List running runtime hooks with call counts and modes.", @"inputSchema": @{ @"type": @"object", @"properties": @{} } },
        @{ @"name": @"stop_method_hook", @"title": @"Stop method hook", @"description": @"DANGEROUS: Stop one runtime hook (turns it into pass-through).",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"hookId": @{ @"type": @"string" } }, @"required": @[ @"hookId" ] } },
        @{ @"name": @"stop_all_method_hooks", @"title": @"Stop all method hooks", @"description": @"DANGEROUS: Stop every runtime hook.", @"inputSchema": @{ @"type": @"object", @"properties": @{} } },
        @{ @"name": @"start_method_trace", @"title": @"Start method trace", @"description": @"DANGEROUS: Trace a method (records calls and up to 64 argument snapshots), original still runs.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"className": @{ @"type": @"string" }, @"selector": @{ @"type": @"string" } }, @"required": @[ @"className", @"selector" ] } },
        @{ @"name": @"get_method_trace", @"title": @"Get method trace", @"description": @"Read call count and retained trace events.", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"traceId": @{ @"type": @"string" } }, @"required": @[ @"traceId" ] } },
        @{ @"name": @"stop_method_trace", @"title": @"Stop method trace", @"description": @"DANGEROUS: Stop tracing a method.", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"traceId": @{ @"type": @"string" } }, @"required": @[ @"traceId" ] } },
        @{ @"name": @"start_network_recording", @"title": @"Start network recording", @"description": @"Install NSURLSession observation hooks and start recording request summaries.",
           @"inputSchema": @{ @"type": @"object", @"properties": @{ @"maxRecords": @{ @"type": @"integer" }, @"captureBodies": @{ @"type": @"boolean" }, @"bodyLimit": @{ @"type": @"integer" }, @"captureHeaders": @{ @"type": @"boolean" } } } },
        @{ @"name": @"stop_network_recording", @"title": @"Stop network recording", @"description": @"Stop recording network events.", @"inputSchema": @{ @"type": @"object", @"properties": @{} } },
        @{ @"name": @"list_network_requests", @"title": @"List network requests", @"description": @"List captured request summaries.", @"inputSchema": @{ @"type": @"object", @"properties": @{} } },
        @{ @"name": @"get_network_request", @"title": @"Get network request", @"description": @"Get one captured request by id.", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"id": @{ @"type": @"integer" } }, @"required": @[ @"id" ] } },
        @{ @"name": @"clear_network_requests", @"title": @"Clear network requests", @"description": @"Clear captured requests.", @"inputSchema": @{ @"type": @"object", @"properties": @{} } },
        @{ @"name": @"get_user_defaults", @"title": @"Get user defaults", @"description": @"Read SpringBoard's standard NSUserDefaults dictionary (optionally filtered).", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"query": @{ @"type": @"string" } } } },
        @{ @"name": @"get_app_paths", @"title": @"Get app paths", @"description": @"Main bundle / home / tmp paths of SpringBoard.", @"inputSchema": @{ @"type": @"object", @"properties": @{} } },
        @{ @"name": @"list_app_files", @"title": @"List app files", @"description": @"List a directory (via SpringBoard's NSFileManager).", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"path": @{ @"type": @"string" }, @"limit": @{ @"type": @"integer" } }, @"required": @[ @"path" ] } },
        @{ @"name": @"read_app_file", @"title": @"Read app file", @"description": @"Read a file as base64 (and text when UTF-8).", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"path": @{ @"type": @"string" }, @"maxBytes": @{ @"type": @"integer" } }, @"required": @[ @"path" ] } },
        @{ @"name": @"read_plist", @"title": @"Read plist", @"description": @"Read a plist file as JSON.", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"path": @{ @"type": @"string" } }, @"required": @[ @"path" ] } },
        @{ @"name": @"inspect_sqlite_schema", @"title": @"Inspect sqlite schema", @"description": @"List tables/indexes/views of an sqlite file.", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"path": @{ @"type": @"string" } }, @"required": @[ @"path" ] } },
        @{ @"name": @"query_sqlite_readonly", @"title": @"Query sqlite (read-only)", @"description": @"Run a read-only SQL statement (SELECT/WITH/PRAGMA/EXPLAIN) against an sqlite file.", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"path": @{ @"type": @"string" }, @"sql": @{ @"type": @"string" }, @"limit": @{ @"type": @"integer" } }, @"required": @[ @"path", @"sql" ] } },
        @{ @"name": @"get_visible_table_rows", @"title": @"Get visible table rows", @"description": @"Discover live UITableView instances (from the object registry) and their visible rows.", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"limit": @{ @"type": @"integer" } } } },
        @{ @"name": @"select_table_row", @"title": @"Select table row", @"description": @"DANGEROUS: Select a row of a live table view and call the delegate's didSelect.", @"inputSchema": @{ @"type": @"object", @"properties": @{ @"tableViewObjectId": @{ @"type": @"string" }, @"section": @{ @"type": @"integer" }, @"row": @{ @"type": @"integer" } }, @"required": @[ @"tableViewObjectId", @"section", @"row" ] } },
    ];
}

static NSString *n2i_header_for_class(NSDictionary *d) {
    if (!d || d[@"error"]) return @"";
    NSMutableString *h = [NSMutableString stringWithFormat:@"@interface %@", d[@"name"]];
    if ([d[@"superclass"] length]) [h appendFormat:@" : %@", d[@"superclass"]];
    [h appendString:@"\n"];
    for (NSDictionary *i in d[@"ivars"]) [h appendFormat:@"// ivar @%lld: %@ %@\n", [i[@"offset"] longLongValue], i[@"type"], i[@"name"]];
    for (NSDictionary *p in d[@"properties"]) [h appendFormat:@"@property /* %@ */ id %@;\n", p[@"attrs"], p[@"name"]];
    for (NSDictionary *m in d[@"instanceMethods"]) [h appendFormat:@"- %@\n", m[@"name"]];
    for (NSDictionary *m in d[@"classMethods"]) [h appendFormat:@"+ %@\n", m[@"name"]];
    [h appendString:@"@end\n"];
    return h;
}

static NSDictionary *n2i_mcp_call(NSString *name, NSDictionary *args) {
    if ([name isEqualToString:@"runtime_health"]) {
        return @{ @"ok": @YES, @"server": @"NotifyToisland RuntimeBrowser", @"target": @"SpringBoard", @"classes": @(n2i_sb_class_names().count) };
    }
    if ([name isEqualToString:@"list_runtime_classes"]) {
        NSString *q = [args[@"query"] isKindOfClass:NSString.class] ? [(NSString *)args[@"query"] lowercaseString] : nil;
        NSInteger limit = [args[@"limit"] respondsToSelector:@selector(integerValue)] ? [args[@"limit"] integerValue] : 200;
        if (limit <= 0 || limit > 5000) limit = 200;
        NSMutableArray *out = [NSMutableArray array];
        for (NSString *n in n2i_sb_class_names()) {
            if (q.length && [n.lowercaseString rangeOfString:q].location == NSNotFound) continue;
            [out addObject:n]; if ((NSInteger)out.count >= limit) break;
        }
        return @{ @"count": @(out.count), @"classes": out };
    }
    if ([name isEqualToString:@"get_runtime_class"] || [name isEqualToString:@"generate_class_header"]) {
        NSString *cls = [args[@"className"] isKindOfClass:NSString.class] ? args[@"className"] : @"";
        if (!cls.length) return @{ @"error": @"missing className" };
        NSDictionary *d = n2i_class_detail(cls);
        if ([name isEqualToString:@"generate_class_header"]) return @{ @"header": n2i_header_for_class(d) };
        return d ?: @{ @"error": @"no result" };
    }
    if ([name isEqualToString:@"search_class_methods"]) {
        NSString *cls = [args[@"className"] isKindOfClass:NSString.class] ? args[@"className"] : @"";
        NSString *q = [args[@"query"] isKindOfClass:NSString.class] ? [(NSString *)args[@"query"] lowercaseString] : @"";
        NSString *kind = [args[@"kind"] isKindOfClass:NSString.class] ? args[@"kind"] : @"any";
        if (!cls.length || !q.length) return @{ @"error": @"className and query are required" };
        NSDictionary *d = n2i_class_detail(cls);
        if (d[@"error"]) return d;
        NSMutableArray *out = [NSMutableArray array];
        if (![kind isEqualToString:@"class"]) {
            for (NSDictionary *m in d[@"instanceMethods"]) {
                NSString *mn = [m[@"name"] isKindOfClass:NSString.class] ? m[@"name"] : nil;
                if (mn.length && [mn.lowercaseString rangeOfString:q].location != NSNotFound)
                    [out addObject:@{ @"kind": @"instance", @"name": mn, @"types": m[@"types"] ?: @"" }];
            }
        }
        if (![kind isEqualToString:@"instance"]) {
            for (NSDictionary *m in d[@"classMethods"]) {
                NSString *mn = [m[@"name"] isKindOfClass:NSString.class] ? m[@"name"] : nil;
                if (mn.length && [mn.lowercaseString rangeOfString:q].location != NSNotFound)
                    [out addObject:@{ @"kind": @"class", @"name": mn, @"types": m[@"types"] ?: @"" }];
            }
        }
        return @{ @"count": @(out.count), @"methods": out };
    }
    if ([name isEqualToString:@"get_class_metadata"]) {
        NSString *cls = [args[@"className"] isKindOfClass:NSString.class] ? args[@"className"] : @"";
        return cls.length ? n2i_class_detail(cls) : @{ @"error": @"missing className" };
    }
    if ([name isEqualToString:@"list_loaded_images"]) {
        NSString *q = [args[@"query"] isKindOfClass:NSString.class] ? [(NSString *)args[@"query"] lowercaseString] : nil;
        NSInteger limit = [args[@"limit"] respondsToSelector:@selector(integerValue)] ? [args[@"limit"] integerValue] : 200;
        if (limit <= 0 || limit > 2000) limit = 200;
        NSMutableArray *out = [NSMutableArray array];
        for (NSString *im in n2i_dyld_images()) {
            if (q.length && [im.lowercaseString rangeOfString:q].location == NSNotFound) continue;
            [out addObject:im]; if ((NSInteger)out.count >= limit) break;
        }
        return @{ @"count": @(out.count), @"images": out };
    }
    if ([name isEqualToString:@"list_classes_in_image"]) {
        NSString *im = [args[@"image"] isKindOfClass:NSString.class] ? args[@"image"] : @"";
        NSInteger limit = [args[@"limit"] respondsToSelector:@selector(integerValue)] ? [args[@"limit"] integerValue] : 0;
        if (!im.length) return @{ @"error": @"missing image" };
        NSArray *c = n2i_classes_in_image(im, limit);
        return @{ @"count": @(c.count), @"classes": c };
    }
    if ([name isEqualToString:@"list_runtime_protocols"]) {
        NSString *q = [args[@"query"] isKindOfClass:NSString.class] ? [(NSString *)args[@"query"] lowercaseString] : nil;
        NSInteger limit = [args[@"limit"] respondsToSelector:@selector(integerValue)] ? [args[@"limit"] integerValue] : 500;
        NSMutableArray *out = [NSMutableArray array];
        for (NSString *pn in n2i_protocol_names()) {
            if (q.length && [pn.lowercaseString rangeOfString:q].location == NSNotFound) continue;
            [out addObject:pn]; if ((NSInteger)out.count >= limit) break;
        }
        return @{ @"count": @(out.count), @"protocols": out };
    }
    if ([name isEqualToString:@"get_runtime_protocol"]) {
        NSString *pn = [args[@"protocolName"] isKindOfClass:NSString.class] ? args[@"protocolName"] : @"";
        return pn.length ? n2i_protocol_detail(pn) : @{ @"error": @"missing protocolName" };
    }
    if ([name isEqualToString:@"symbolicate_address"]) {
        uint64_t a = n2i_parse_addr(args[@"address"]);
        return a ? n2i_dladdr_info(a) : @{ @"error": @"missing address" };
    }
    if ([name isEqualToString:@"resolve_method_implementation"]) {
        NSString *cn = [args[@"className"] isKindOfClass:NSString.class] ? args[@"className"] : @"";
        NSString *sn = [args[@"selector"] isKindOfClass:NSString.class] ? args[@"selector"] : @"";
        NSString *kd = [args[@"kind"] isKindOfClass:NSString.class] ? args[@"kind"] : @"instance";
        if (!cn.length || !sn.length) return @{ @"error": @"className and selector are required" };
        return n2i_resolve_impl(cn, sn, kd);
    }
    if ([name isEqualToString:@"search_runtime_methods_global"]) {
        NSString *q = [args[@"query"] isKindOfClass:NSString.class] ? args[@"query"] : @"";
        if (!q.length) return @{ @"error": @"missing query" };
        NSString *cq = [args[@"classQuery"] isKindOfClass:NSString.class] ? args[@"classQuery"] : nil;
        NSString *kd = [args[@"kind"] isKindOfClass:NSString.class] ? args[@"kind"] : @"any";
        NSInteger limit = [args[@"limit"] respondsToSelector:@selector(integerValue)] ? [args[@"limit"] integerValue] : 50;
        return n2i_search_methods_global(q, cq, kd, limit);
    }
    if ([name isEqualToString:@"get_ui_hierarchy"]) {
        NSInteger md = [args[@"maxDepth"] respondsToSelector:@selector(integerValue)] ? [args[@"maxDepth"] integerValue] : 6;
        NSInteger mn = [args[@"maxNodes"] respondsToSelector:@selector(integerValue)] ? [args[@"maxNodes"] integerValue] : 500;
        BOOL iv = args[@"includeViews"] ? [args[@"includeViews"] boolValue] : YES;
        return n2i_ui_hierarchy(md, mn, iv);
    }
    if ([name isEqualToString:@"inspect_object"]) {
        NSString *oid = [args[@"objectId"] isKindOfClass:NSString.class] ? args[@"objectId"] : nil;
        NSString *cn = [args[@"className"] isKindOfClass:NSString.class] ? args[@"className"] : nil;
        return n2i_inspect_object(oid, cn);
    }
    if ([name isEqualToString:@"find_live_objects"]) {
        NSString *cn = [args[@"className"] isKindOfClass:NSString.class] ? args[@"className"] : nil;
        NSInteger limit = [args[@"limit"] respondsToSelector:@selector(integerValue)] ? [args[@"limit"] integerValue] : 100;
        return n2i_find_live_objects(cn, limit);
    }
    if ([name isEqualToString:@"invoke_method"]) {
        return n2i_invoke_method(args);
    }
    if ([name isEqualToString:@"start_method_hook"]) return n2i_start_hook_trace(args, 0);
    if ([name isEqualToString:@"start_method_trace"]) return n2i_start_hook_trace(args, 1);
    if ([name isEqualToString:@"list_method_hooks"]) return n2i_hook_list(args);
    if ([name isEqualToString:@"stop_method_hook"] || [name isEqualToString:@"stop_method_trace"]) {
        NSString *hid = [args[@"hookId"] isKindOfClass:NSString.class] ? args[@"hookId"] : ([args[@"traceId"] isKindOfClass:NSString.class] ? args[@"traceId"] : @"");
        return n2i_stop_hook(hid);
    }
    if ([name isEqualToString:@"stop_all_method_hooks"]) {
        int n = 0; for (int i = 0; i < 32; i++) if (g_hk[i].used) { g_hk[i].isTrace = 0; g_hk[i].mode = 2; n++; }
        return @{ @"ok": @YES, @"stopped": @(n) };
    }
    if ([name isEqualToString:@"get_method_trace"]) {
        NSString *tid = [args[@"traceId"] isKindOfClass:NSString.class] ? args[@"traceId"] : @"";
        return n2i_trace_get(tid);
    }
    if ([name isEqualToString:@"start_network_recording"]) {
        if ([args[@"maxRecords"] respondsToSelector:@selector(integerValue)] && [args[@"maxRecords"] integerValue] > 0) g_net_max = (int)[args[@"maxRecords"] integerValue];
        if (g_net_max > 1000) g_net_max = 1000;
        g_net_bodies = args[@"captureBodies"] ? [args[@"captureBodies"] boolValue] : NO;
        g_net_headers = args[@"captureHeaders"] ? [args[@"captureHeaders"] boolValue] : YES;
        if ([args[@"bodyLimit"] respondsToSelector:@selector(integerValue)] && [args[@"bodyLimit"] integerValue] > 0) g_net_bodylimit = (int)[args[@"bodyLimit"] integerValue];
        if (g_net_bodylimit > 65536) g_net_bodylimit = 65536;
        n2i_net_install(); g_net_on = 1;
        return @{ @"ok": @YES, @"recording": @YES, @"maxRecords": @(g_net_max), @"captureBodies": @(g_net_bodies), @"captureHeaders": @(g_net_headers) };
    }
    if ([name isEqualToString:@"stop_network_recording"]) { g_net_on = 0; return @{ @"ok": @YES, @"recording": @NO }; }
    if ([name isEqualToString:@"list_network_requests"]) {
        NSArray *copy = nil; @synchronized ([NSObject class]) { copy = [g_net_recs copy] ?: @[]; }
        return @{ @"count": @(copy.count), @"requests": copy };
    }
    if ([name isEqualToString:@"get_network_request"]) {
        NSInteger rid = [args[@"id"] respondsToSelector:@selector(integerValue)] ? [args[@"id"] integerValue] : 0;
        NSDictionary *found = nil; @synchronized ([NSObject class]) { for (NSDictionary *r in g_net_recs) if ([r[@"id"] integerValue] == rid) { found = r; break; } }
        return found ?: @{ @"error": @"request not found" };
    }
    if ([name isEqualToString:@"clear_network_requests"]) { @synchronized ([NSObject class]) { [g_net_recs removeAllObjects]; } return @{ @"ok": @YES }; }
    if ([name isEqualToString:@"get_user_defaults"]) {
        return n2i_user_defaults([args[@"query"] isKindOfClass:NSString.class] ? args[@"query"] : nil);
    }
    if ([name isEqualToString:@"get_app_paths"]) return n2i_app_paths();
    if ([name isEqualToString:@"list_app_files"]) {
        NSInteger limit = [args[@"limit"] respondsToSelector:@selector(integerValue)] ? [args[@"limit"] integerValue] : 500;
        return n2i_list_files([args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : @"", limit);
    }
    if ([name isEqualToString:@"read_app_file"]) {
        NSInteger mb = [args[@"maxBytes"] respondsToSelector:@selector(integerValue)] ? [args[@"maxBytes"] integerValue] : 262144;
        return n2i_read_file([args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : @"", mb);
    }
    if ([name isEqualToString:@"read_plist"]) return n2i_read_plist([args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : @"");
    if ([name isEqualToString:@"inspect_sqlite_schema"]) return n2i_sqlite_schema([args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : @"");
    if ([name isEqualToString:@"query_sqlite_readonly"]) {
        NSInteger limit = [args[@"limit"] respondsToSelector:@selector(integerValue)] ? [args[@"limit"] integerValue] : 200;
        return n2i_sqlite_query([args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : @"", [args[@"sql"] isKindOfClass:NSString.class] ? args[@"sql"] : @"", limit);
    }
    if ([name isEqualToString:@"get_visible_table_rows"]) {
        NSInteger limit = [args[@"limit"] respondsToSelector:@selector(integerValue)] ? [args[@"limit"] integerValue] : 50;
        return n2i_visible_table_rows(limit);
    }
    if ([name isEqualToString:@"select_table_row"]) {
        NSString *oid = [args[@"tableViewObjectId"] isKindOfClass:NSString.class] ? args[@"tableViewObjectId"] : @"";
        NSInteger sec = [args[@"section"] respondsToSelector:@selector(integerValue)] ? [args[@"section"] integerValue] : 0;
        NSInteger row = [args[@"row"] respondsToSelector:@selector(integerValue)] ? [args[@"row"] integerValue] : 0;
        return n2i_select_table_row(oid, sec, row);
    }
    return @{ @"error": [NSString stringWithFormat:@"unknown tool: %@", name] };
}

static NSData *n2i_mcp_response(id rid, id result) {
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    r[@"jsonrpc"] = @"2.0";
    if (rid) r[@"id"] = rid;
    if (result) r[@"result"] = result;
    return n2i_json(r);
}

// returns nil for notifications (202, no body)
static NSData *n2i_mcp_handle(NSData *bodyData) {
    id req = nil;
    if (bodyData.length) req = [NSJSONSerialization JSONObjectWithData:bodyData options:0 error:nil];
    if (![req isKindOfClass:NSDictionary.class]) return n2i_json(@{ @"jsonrpc": @"2.0", @"error": @{ @"code": @-32700, @"message": @"parse error" } });
    id rid = req[@"id"]; NSString *method = [req[@"method"] isKindOfClass:NSString.class] ? req[@"method"] : @"";
    NSDictionary *params = [req[@"params"] isKindOfClass:NSDictionary.class] ? req[@"params"] : @{};
    if ([method hasPrefix:@"notifications/"]) return [NSData data];   // notification: 202 empty
    if ([method isEqualToString:@"initialize"]) {
        return n2i_mcp_response(rid, @{ @"protocolVersion": @"2025-03-26", @"capabilities": @{ @"tools": @{} },
            @"serverInfo": @{ @"name": @"NotifyToisland RuntimeBrowser", @"version": @"1.0" } });
    }
    if ([method isEqualToString:@"ping"]) return n2i_mcp_response(rid, @{});
    if ([method isEqualToString:@"tools/list"]) return n2i_mcp_response(rid, @{ @"tools": n2i_mcp_tools() });
    if ([method isEqualToString:@"tools/call"]) {
        NSString *tn = [params[@"name"] isKindOfClass:NSString.class] ? params[@"name"] : @"";
        NSDictionary *args = [params[@"arguments"] isKindOfClass:NSDictionary.class] ? params[@"arguments"] : @{};
        NSDictionary *res = n2i_mcp_call(tn, args);
        NSString *text = [[NSString alloc] initWithData:n2i_json(res ?: @{}) encoding:NSUTF8StringEncoding] ?: @"{}";
        return n2i_mcp_response(rid, @{ @"content": @[ @{ @"type": @"text", @"text": text } ], @"isError": @([res[@"error"] boolValue]) });
    }
    NSMutableDictionary *e = [NSMutableDictionary dictionaryWithDictionary:@{ @"jsonrpc": @"2.0", @"error": @{ @"code": @-32601, @"message": @"method not found" } }];
    if (rid) e[@"id"] = rid;
    return n2i_json(e);
}

static void n2i_srv_handle(int fd) {
    char buf[8192]; size_t used = 0;
    while (used < sizeof buf - 1) {
        ssize_t r = recv(fd, buf + used, sizeof buf - 1 - used, 0);
        if (r <= 0) break;
        used += (size_t)r; buf[used] = 0;
        if (strstr(buf, "\r\n\r\n")) break;
    }
    char method[16] = {0}, path[1024] = {0};
    { // 手动解析 "GET /path HTTP/1.1"（不引 sscanf）
        char *p1 = buf; char *sp1 = strchr(p1, ' ');
        if (sp1) { size_t m = (size_t)(sp1 - p1); if (m > 15) m = 15; memcpy(method, p1, m);
            char *p2 = sp1 + 1; char *sp2 = strchr(p2, ' ');
            size_t n = sp2 ? (size_t)(sp2 - p2) : strlen(p2);
            if (n > 1023) n = 1023; memcpy(path, p2, n);
        }
    }
    // 读 POST 体（Content-Length）
    NSMutableData *reqBody = [NSMutableData data];
    {
        char *cl = NULL; const char *h = strstr(buf, "\r\n\r\n");
        // 简单找 Content-Length
        char lc[8192]; size_t ll = (size_t)(h ? (h - buf) : (ssize_t)used); if (ll >= sizeof lc) ll = sizeof lc - 1;
        memcpy(lc, buf, ll); lc[ll] = 0;
        const char *p = strcasestr(lc, "content-length:");
        if (p) cl = (char *)p + 15; long want = cl ? atol(cl) : 0; if (want > 4 * 1024 * 1024) want = 4 * 1024 * 1024;
        size_t have = h ? used - (size_t)((h + 4) - buf) : 0;
        if (h && have) [reqBody appendBytes:h + 4 length:have];
        while ((long)reqBody.length < want) { char tmp[4096]; ssize_t r = recv(fd, tmp, sizeof tmp, 0); if (r <= 0) break; [reqBody appendBytes:tmp length:(NSUInteger)r]; }
        if (!h && reqBody.length == 0) { } // no body
    }
    char *qs = strchr(path, '?');
    char query[1024] = {0};
    if (qs) { size_t ql = strlen(qs + 1); if (ql > sizeof(query) - 1) ql = sizeof(query) - 1; memcpy(query, qs + 1, ql); query[ql] = 0; *qs = 0; }

    NSData *body = nil; const char *ctype = "application/json"; int status = 200;
    if (strcmp(path, "/mcp") == 0) {
        NSData *r = n2i_mcp_handle(reqBody);
        body = r; if (r.length == 0) { status = 202; }
    } else if (strcmp(path, "/") == 0) {
        body = [kN2IWebPage dataUsingEncoding:NSUTF8StringEncoding];
        ctype = "text/html; charset=utf-8";
    } else if (strcmp(path, "/api/classes") == 0) {
        if (!g_n2i_srv_classes_json) {
            NSArray *names = n2i_sb_class_names();
            NSData *j = n2i_json(@{ @"count": @(names.count), @"classes": names });
            if (j) g_n2i_srv_classes_json = [[NSString alloc] initWithData:j encoding:NSUTF8StringEncoding];
        }
        body = [g_n2i_srv_classes_json dataUsingEncoding:NSUTF8StringEncoding];
    } else if (strcmp(path, "/api/class") == 0) {
        NSString *name = nil; char *p = strstr(query, "name=");
        if (p) { p += 5; char *amp = strchr(p, '&'); if (amp) *amp = 0;
            // URL decode（简单处理 %XX）
            char dec[512]; size_t k = 0;
            for (char *s = p; *s && k < sizeof dec - 1; s++) {
                if (*s == '%' && s[1] && s[2]) { int hv = 0; for (int j = 1; j <= 2; j++) { char c = s[j]; int d = (c >= '0' && c <= '9') ? c - '0' : (c >= 'a' && c <= 'f') ? c - 'a' + 10 : (c >= 'A' && c <= 'F') ? c - 'A' + 10 : 0; hv = hv * 16 + d; } dec[k++] = (char)hv; s += 2; }
                else dec[k++] = *s;
            }
            dec[k] = 0; name = [NSString stringWithUTF8String:dec];
        }
        if (name.length) {
            if (!g_n2i_class_cache) g_n2i_class_cache = [NSMutableDictionary dictionary];
            NSData *cached = g_n2i_class_cache[name];
            if (!cached) { cached = n2i_json(n2i_class_detail(name)); if (cached) g_n2i_class_cache[name] = cached; }
            body = cached;
        } else body = n2i_json(@{ @"error": @"missing name" });
    } else {
        body = n2i_json(@{ @"error": @"not found" });
    }
    if (!body) body = [NSData data];
    char hdr[512];
    int hn = snprintf(hdr, sizeof hdr, "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %lu\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", status, status == 202 ? "Accepted" : "OK", ctype, (unsigned long)body.length);
    send(fd, hdr, (size_t)hn, 0);
    const uint8_t *b = body.bytes; size_t left = body.length;
    while (left > 0) { ssize_t s = send(fd, b, left, 0); if (s <= 0) break; b += s; left -= (size_t)s; }
    close(fd);
}

// ---------------- lifecycle ----------------
BOOL N2IRuntimeServerIsRunning(void) { return g_n2i_srv_fd >= 0; }
unsigned short N2IRuntimeServerPort(void) { return g_n2i_srv_port; }

void N2IRuntimeServerStop(void) {
    if (g_n2i_srv_src) { dispatch_source_cancel(g_n2i_srv_src); g_n2i_srv_src = nil; }
    if (g_n2i_srv_fd >= 0) { close(g_n2i_srv_fd); g_n2i_srv_fd = -1; }
    g_n2i_srv_port = 0; g_n2i_srv_classes_json = nil; g_n2i_class_cache = nil;
}

int N2IRuntimeServerStart(unsigned short port) {
    if (g_n2i_srv_fd >= 0) return 0;
    int fd = socket(AF_INET, SOCK_STREAM, 0); if (fd < 0) return -1;
    int one = 1; setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a = {0}; a.sin_len = sizeof a; a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_ANY); a.sin_port = htons(port);
    if (bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 8)) { close(fd); return -2; }
    g_n2i_srv_fd = fd; g_n2i_srv_port = port;
    g_n2i_srv_q = dispatch_queue_create("n2i.rtserver", NULL);
    g_n2i_srv_src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, g_n2i_srv_q);
    dispatch_source_set_event_handler(g_n2i_srv_src, ^{
        int c = accept(fd, NULL, NULL);
        if (c >= 0) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ n2i_srv_handle(c); });
    });
    dispatch_resume(g_n2i_srv_src);
    return 0;
}

NSString *N2IRuntimeServerLocalIP(void) {
    struct ifaddrs *ifa; if (getifaddrs(&ifa) != 0) return nil;
    NSString *ip = nil;
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        if (strcmp(p->ifa_name, "en0") != 0 && strcmp(p->ifa_name, "pdp_ip0") != 0) continue;
        struct sockaddr_in *in = (struct sockaddr_in *)p->ifa_addr; unsigned char *b = (unsigned char *)&in->sin_addr.s_addr;
        char s[32]; snprintf(s, sizeof s, "%u.%u.%u.%u", b[0], b[1], b[2], b[3]);
        ip = [NSString stringWithUTF8String:s]; if (strcmp(p->ifa_name, "en0")==0) break;
    }
    freeifaddrs(ifa);
    return ip;
}

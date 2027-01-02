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
            if (fbase) { d[@"imageBase"] = [NSString stringWithFormat:@"0x%llx", fbase];
                if (addr >= fbase) d[@"offset"] = [NSString stringWithFormat:@"0x%llx", addr - fbase]; }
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

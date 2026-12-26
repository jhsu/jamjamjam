// A Model Context Protocol server for agents on this Mac: one HTTP address that answers
// JSON with JSON. Nothing here touches the session. Tool calls go to `jam_tool` in audio.m.
#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <fcntl.h>
#import <stdatomic.h>
#import <sys/socket.h>

extern NSArray *jam_tools(void);
extern NSString *jam_tool_guide(void);
// Runs a tool and returns what to tell the agent, or nil if there is no such tool.
extern NSString *jam_tool(NSString *name, NSDictionary *arguments, BOOL *failed);

enum { PORT = 20270, MOST_BYTES = 1 << 20, MOST_CLIENTS = 16 };
// From here on every request stands alone. Before it, `initialize` comes first.
static NSString *const modern = @"2026-07-28";
static NSString *const metaVersion = @"io.modelcontextprotocol/protocolVersion";
static NSString *const metaCapabilities = @"io.modelcontextprotocol/clientCapabilities";
static NSArray *older(void) { return @[@"2025-11-25", @"2025-06-18", @"2025-03-26", @"2024-11-05"]; }

static dispatch_source_t door;
static atomic_int clients;

static uint16_t port(void) {
    int other = [NSProcessInfo.processInfo.environment[@"JAM_PORT"] intValue];
    return other > 0 && other < 65536 ? other : PORT;
}
NSString *jam_address(void) { return [NSString stringWithFormat:@"http://127.0.0.1:%d/mcp", port()]; }

// --- HTTP ---

static void sendAll(int to, NSData *data) {
    const uint8_t *bytes = data.bytes;
    for (size_t left = data.length; left;) {
        ssize_t n = send(to, bytes, left, 0);
        if (n <= 0) return;
        bytes += n;
        left -= n;
    }
}
static void answer(int to, int status, NSDictionary *body) {
    NSDictionary *words = @{@200:@"OK", @202:@"Accepted", @400:@"Bad Request", @403:@"Forbidden", @404:@"Not Found",
        @405:@"Method Not Allowed", @411:@"Length Required", @413:@"Content Too Large", @415:@"Unsupported Media Type"};
    NSData *json = body ? [NSJSONSerialization dataWithJSONObject:body options:NSJSONWritingWithoutEscapingSlashes error:nil] : NSData.data;
    NSMutableString *head = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %@\r\nContent-Length: %lu\r\nConnection: close\r\n", status, words[@(status)], json.length];
    if (body) [head appendString:@"Content-Type: application/json\r\n"];
    if (status == 405) [head appendString:@"Allow: POST\r\n"];
    [head appendString:@"\r\n"];
    NSMutableData *all = [[head dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [all appendData:json];
    sendAll(to, all);
}
// Whether a Host or Origin names this Mac. Web pages elsewhere must not reach the session.
static BOOL isLocal(NSString *url) {
    NSString *host = [NSURLComponents componentsWithString:url].host.lowercaseString;
    return [host isEqual:@"127.0.0.1"] || [host isEqual:@"localhost"];
}

// --- MCP ---

static NSDictionary *problem(id number, int code, NSString *message, NSDictionary *data) {
    NSMutableDictionary *error = [@{@"code":@(code), @"message":message} mutableCopy];
    if (data) error[@"data"] = data;
    return @{@"jsonrpc":@"2.0", @"id":number ?: NSNull.null, @"error":error};
}
static NSDictionary *ident(void) { return @{@"name":@"jamjamjam", @"version":@"0.1.0"}; }

static void reply(int to, NSDictionary *headers, NSDictionary *message) {
    NSString *method = message[@"method"];
    id number = message[@"id"];
    if (![message isKindOfClass:NSDictionary.class] || ![method isKindOfClass:NSString.class]) {
        answer(to, 400, problem(nil, -32600, @"Send one JSON-RPC request.", nil));
        return;
    }
    // A notification. None of them need anything doing.
    if (!number) { answer(to, 202, nil); return; }

    NSDictionary *params = [message[@"params"] isKindOfClass:NSDictionary.class] ? message[@"params"] : @{};
    NSDictionary *meta = [params[@"_meta"] isKindOfClass:NSDictionary.class] ? params[@"_meta"] : @{};
    NSString *said = headers[@"mcp-protocol-version"], *version = meta[metaVersion];
    BOOL alone = version != nil || [said isEqual:modern];
    if (alone) {
        NSString *wrong = nil;
        if (![said isEqual:version]) wrong = @"MCP-Protocol-Version does not match the request.";
        else if (![headers[@"mcp-method"] isEqual:method]) wrong = @"Mcp-Method does not match the request.";
        else if ([method isEqual:@"tools/call"] && ![headers[@"mcp-name"] isEqual:params[@"name"]]) wrong = @"Mcp-Name does not match the request.";
        if (wrong) { answer(to, 400, problem(number, -32020, wrong, nil)); return; }
        if (![version isEqual:modern]) {
            answer(to, 400, problem(number, -32022, @"Unsupported protocol version",
                @{@"supported":[@[modern] arrayByAddingObjectsFromArray:older()], @"requested":version}));
            return;
        }
        if (!meta[metaCapabilities]) { answer(to, 400, problem(number, -32602, @"clientCapabilities is missing from _meta.", nil)); return; }
    }

    NSDictionary *result = nil;
    if ([method isEqual:@"tools/list"]) {
        result = @{@"tools":jam_tools()};
        if (alone) result = @{@"tools":jam_tools(), @"ttlMs":@3600000, @"cacheScope":@"public"};
    } else if ([method isEqual:@"tools/call"]) {
        NSString *name = params[@"name"];
        id arguments = params[@"arguments"] ?: @{};
        BOOL failed = NO;
        NSString *text = nil;
        if ([name isKindOfClass:NSString.class] && [arguments isKindOfClass:NSDictionary.class]) text = jam_tool(name, arguments, &failed);
        if (!text) { answer(to, alone ? 400 : 200, problem(number, -32602, @"Unknown tool, or arguments that are not an object.", nil)); return; }
        result = @{@"content":@[@{@"type":@"text", @"text":text}], @"isError":@(failed)};
    } else if (alone && [method isEqual:@"server/discover"]) {
        result = @{@"supportedVersions":@[modern], @"capabilities":@{@"tools":@{}}, @"instructions":jam_tool_guide(),
            @"ttlMs":@3600000, @"cacheScope":@"public"};
    } else if (!alone && [method isEqual:@"initialize"]) {
        NSString *asked = params[@"protocolVersion"];
        result = @{@"protocolVersion":[older() containsObject:asked ?: @""] ? asked : older()[0],
            @"capabilities":@{@"tools":@{}}, @"serverInfo":ident(), @"instructions":jam_tool_guide()};
    } else if (!alone && [method isEqual:@"ping"]) {
        result = @{};
    } else {
        answer(to, alone ? 404 : 200, problem(number, -32601, @"Method not found", nil));
        return;
    }
    if (alone) {
        NSMutableDictionary *whole = [result mutableCopy];
        whole[@"resultType"] = @"complete";
        whole[@"_meta"] = @{@"io.modelcontextprotocol/serverInfo":ident()};
        result = whole;
    }
    answer(to, 200, @{@"jsonrpc":@"2.0", @"id":number, @"result":result});
}

// Read one request and answer it.
static void serve(int from) {
    NSMutableData *all = [NSMutableData new];
    NSData *gap = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange split = {NSNotFound, 0};
    uint8_t part[16384];
    NSUInteger want = NSUIntegerMax;
    NSMutableDictionary *headers = [NSMutableDictionary new];
    while (all.length < want) {
        ssize_t n = recv(from, part, sizeof part, 0);
        if (n <= 0) return;
        [all appendBytes:part length:n];
        if (split.location != NSNotFound) continue;
        split = [all rangeOfData:gap options:0 range:NSMakeRange(0, all.length)];
        if (split.location == NSNotFound) {
            if (all.length > 32768) { answer(from, 413, nil); return; }
            continue;
        }
        NSString *text = [[NSString alloc] initWithData:[all subdataWithRange:NSMakeRange(0, split.location)] encoding:NSUTF8StringEncoding];
        NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\r\n"];
        for (NSString *line in lines) {
            NSRange colon = [line rangeOfString:@":"];
            if (line == lines[0] || colon.location == NSNotFound) continue;
            headers[[line substringToIndex:colon.location].lowercaseString] =
                [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        }
        NSArray<NSString *> *first = [lines[0] componentsSeparatedByString:@" "];
        NSString *origin = headers[@"origin"];
        if (!isLocal([@"http://" stringByAppendingString:headers[@"host"] ?: @""]) || (origin && !isLocal(origin))) { answer(from, 403, nil); return; }
        if (first.count < 2 || ![[first[1] componentsSeparatedByString:@"?"][0] isEqual:@"/mcp"]) { answer(from, 404, nil); return; }
        if (![first[0] isEqual:@"POST"]) { answer(from, 405, nil); return; }
        if (![[headers[@"content-type"] lowercaseString] hasPrefix:@"application/json"]) { answer(from, 415, nil); return; }
        long long length = headers[@"content-length"] ? [headers[@"content-length"] longLongValue] : -1;
        if (length < 0) { answer(from, 411, nil); return; }
        if (length > MOST_BYTES) { answer(from, 413, nil); return; }
        want = NSMaxRange(split) + length;
    }
    NSData *body = [all subdataWithRange:NSMakeRange(NSMaxRange(split), want - NSMaxRange(split))];
    id message = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    if (!message) answer(from, 400, problem(nil, -32700, @"That is not JSON.", nil));
    else if (![message isKindOfClass:NSDictionary.class]) answer(from, 400, problem(nil, -32600, @"Send one JSON-RPC request.", nil));
    else reply(from, headers, message);
}

BOOL jam_serving(void) { return door != nil; }
void jam_serve_stop(void) {
    if (door) dispatch_source_cancel(door);
    door = nil;
}
// Start answering, on this Mac only. Fails if something else has the port.
BOOL jam_serve(void) {
    if (door) return YES;
    int ear = socket(AF_INET, SOCK_STREAM, 0), yes = 1;
    if (ear < 0) return NO;
    setsockopt(ear, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);
    struct sockaddr_in where = {.sin_family = AF_INET, .sin_port = htons(port()), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (bind(ear, (struct sockaddr *)&where, sizeof where) || listen(ear, 16)) { close(ear); return NO; }
    fcntl(ear, F_SETFL, O_NONBLOCK);
    dispatch_queue_t work = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    door = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, ear, 0, work);
    dispatch_source_set_event_handler(door, ^{
        int one = accept(ear, NULL, NULL), on = 1;
        if (one < 0) return;
        if (atomic_fetch_add(&clients, 1) >= MOST_CLIENTS) { atomic_fetch_sub(&clients, 1); close(one); return; }
        struct timeval patience = {.tv_sec = 10};
        fcntl(one, F_SETFL, 0);
        setsockopt(one, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
        setsockopt(one, SOL_SOCKET, SO_RCVTIMEO, &patience, sizeof patience);
        setsockopt(one, SOL_SOCKET, SO_SNDTIMEO, &patience, sizeof patience);
        dispatch_async(work, ^{
            @autoreleasepool { serve(one); }
            shutdown(one, SHUT_WR);
            // Closing on unread bytes would throw the answer away with them.
            struct timeval brief = {.tv_sec = 1};
            setsockopt(one, SOL_SOCKET, SO_RCVTIMEO, &brief, sizeof brief);
            uint8_t rest[4096];
            for (int i=0; i<512 && recv(one, rest, sizeof rest, 0) > 0; i++) {}
            close(one);
            atomic_fetch_sub(&clients, 1);
        });
    });
    dispatch_source_set_cancel_handler(door, ^{ close(ear); });
    dispatch_resume(door);
    return YES;
}

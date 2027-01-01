// appclient: test client that links the real NaruEngine module, runs an NSApplication run loop
// and drives the clipboard exactly like the Swift session layer does
// (Sources/NaruSession/SessionWindowController.swift, "MARK: - clipboard"):
//   * every session remembers lastChangeCount = pasteboard.changeCount when it is created;
//   * windowDidBecomeKey: notifyClipboard() (lastChangeCount = changeCount; clipboardChanged())
//     and startClipboardPoll(): Timer.scheduledTimer(0.4 s, tolerance 0.1, default run loop
//     mode) that calls clipboardChanged() when changeCount != lastChangeCount;
//   * windowDidResignKey: the poll timer is invalidated.
// Only one session is "key" at a time ("key X" makes X key and resigns the previous one).
// No real windows: the key-window transitions are replayed, so the user's focus is untouched.
//
// It also measures UI stalls like the session window would feel them:
//   * a CADisplayLink of the main screen in the common run loop modes (MetalDesktopView's
//     link is added to .main forMode: .common): the gap between ticks = frames not drawn;
//   * a 10 ms timer in the default mode: the gap = time the main thread did not run
//     default-mode work (input dispatch, timers).
//
// stdin commands (one per line):
//   new <name> <port> [freerdp-arg ...]   connect <name>   disconnect <name>   free <name>
//   key <name>   resign                   stall-reset      stall [label]
//   sleep <ms>   quit
// stdout: "A <event>" lines.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "NaruRDP.h"

#define A(...) do { printf("A " __VA_ARGS__); printf("\n"); fflush(stdout); } while (0)

@interface Sess : NSObject
@property(nonatomic, copy) NSString* name;
@property(nonatomic) naru_session* handle;
@property(nonatomic, strong) NSArray<NSString*>* args;
@property(nonatomic) NSInteger lastChangeCount;
@property(nonatomic, strong) NSTimer* clipboardTimer;
@property(atomic) int state;
@end
@implementation Sess
@end

static NSMutableDictionary<NSString*, Sess*>* g_sessions;
static Sess* g_key = nil;
static NSPasteboard* g_pb = nil;

// ---- stall meter -------------------------------------------------------------------------
static double g_lastTick, g_maxTickGap, g_lastBeat, g_maxBeatGap, g_lastEvt, g_maxEvtGap;
static long g_ticks;
@interface Meter : NSObject
@end
@implementation Meter
- (void)tick:(CADisplayLink*)l
{
	(void)l;
	double t = CACurrentMediaTime();
	if (g_lastTick > 0 && t - g_lastTick > g_maxTickGap)
		g_maxTickGap = t - g_lastTick;
	g_lastTick = t;
	g_ticks++;
}
@end
static void stall_reset(void)
{
	g_maxTickGap = g_maxBeatGap = 0;
	g_ticks = 0;
	g_lastTick = 0;
	g_lastBeat = g_lastEvt = CACurrentMediaTime();
	g_maxEvtGap = 0;
}

// ---- session callbacks (protocol thread) -------------------------------------------------
static void state_cb(void* user, naru_state st, const naru_disconnect_info* info)
{
	Sess* s = (__bridge Sess*)user;
	s.state = st;
	A("STATE %s %d %s", s.name.UTF8String, st, info && info->error_name ? info->error_name : "");
}
static naru_cert_decision cert_cb(void* u, const naru_certificate* c)
{
	(void)u;
	(void)c;
	return NARU_CERT_TRUST_ONCE;
}
static bool auth_cb(void* u, naru_credentials* c)
{
	(void)u;
	(void)c;
	return true;
}

// ---- SessionWindowController replica ------------------------------------------------------
static void notifyClipboard(Sess* s)
{
	s.lastChangeCount = g_pb.changeCount;
	if (s.handle)
		naru_clipboard_local_changed(s.handle);
}
static void startClipboardPoll(Sess* s)
{
	[s.clipboardTimer invalidate];
	__weak Sess* weak = s;
	s.clipboardTimer = [NSTimer scheduledTimerWithTimeInterval:0.4
	                                                   repeats:YES
	                                                     block:^(NSTimer* t) {
		                                                     (void)t;
		                                                     Sess* me = weak;
		                                                     if (!me)
			                                                     return;
		                                                     NSInteger count = g_pb.changeCount;
		                                                     if (count != me.lastChangeCount)
		                                                     {
			                                                     me.lastChangeCount = count;
			                                                     if (me.handle)
				                                                     naru_clipboard_local_changed(
				                                                         me.handle);
			                                                     A("POLL %s %ld", me.name.UTF8String,
			                                                       (long)count);
		                                                     }
	                                                     }];
	s.clipboardTimer.tolerance = 0.1;
}
static void windowDidResignKey(Sess* s)
{
	[s.clipboardTimer invalidate];
	s.clipboardTimer = nil;
}
static void windowDidBecomeKey(Sess* s)
{
	notifyClipboard(s);
	startClipboardPoll(s);
}

static void do_connect(Sess* s)
{
	if (s.handle)
		return;
	naru_callbacks cb = { 0 };
	cb.user = (__bridge void*)s;
	cb.state_changed = state_cb;
	cb.verify_certificate = cert_cb;
	cb.authenticate = auth_cb;
	naru_session* h = naru_session_new(&cb);
	const char* argv[32];
	int n = 0;
	for (NSString* a in s.args)
		if (n < 32)
			argv[n++] = a.UTF8String;
	char err[256] = { 0 };
	if (!naru_session_apply_args(h, n, argv, err, sizeof err))
		A("ARGS-FAIL %s %s", s.name.UTF8String, err);
	naru_session_set_credentials(h, "clip", "", "clip");
	naru_session_set_display(h, 800, 600, 100, 100);
	s.handle = h;
	if (!naru_session_connect(h))
		A("CONNECT-FAIL %s", s.name.UTF8String);
}

static void do_free(Sess* s)
{
	if (!s.handle)
		return;
	windowDidResignKey(s);
	if (g_key == s)
		g_key = nil;
	naru_session* h = s.handle;
	s.handle = NULL;
	double t0 = CACurrentMediaTime();
	naru_session_free(h); // main thread, like the app
	A("FREED %s %.0fms", s.name.UTF8String, (CACurrentMediaTime() - t0) * 1000);
}

static void command(char* line)
{
	char* argv[32];
	int argc = 0;
	for (char* t = strtok(line, " "); t && argc < 32; t = strtok(NULL, " "))
		argv[argc++] = t;
	if (!argc)
		return;
	const char* c = argv[0];
	Sess* s = argc > 1 ? g_sessions[@(argv[1])] : nil;
	if (!strcmp(c, "new") && argc >= 3)
	{
		Sess* n = [Sess new];
		n.name = @(argv[1]);
		NSMutableArray* a = [NSMutableArray array];
		[a addObject:[NSString stringWithFormat:@"/v:127.0.0.1:%s", argv[2]]];
		[a addObject:@"/cert:ignore"];
		[a addObject:@"/sec:tls"];
		if (argc == 3)
			[a addObject:@"+clipboard"];
		for (int i = 3; i < argc; i++)
			[a addObject:@(argv[i])];
		n.args = a;
		n.lastChangeCount = g_pb.changeCount; // `private var lastChangeCount = ...changeCount`
		g_sessions[n.name] = n;
	}
	else if (!strcmp(c, "connect") && s)
		do_connect(s);
	else if (!strcmp(c, "disconnect") && s && s.handle)
		naru_session_disconnect(s.handle);
	else if (!strcmp(c, "free") && s)
		do_free(s);
	else if (!strcmp(c, "key") && s)
	{
		if (g_key && g_key != s)
			windowDidResignKey(g_key);
		g_key = s;
		windowDidBecomeKey(s);
	}
	else if (!strcmp(c, "resign"))
	{
		if (g_key)
			windowDidResignKey(g_key);
		g_key = nil;
	}
	else if (!strcmp(c, "stall-reset"))
		stall_reset();
	else if (!strcmp(c, "stall"))
	{
		double t = CACurrentMediaTime();
		double beat = MAX(g_maxBeatGap, t - g_lastBeat);
		double evt = MAX(g_maxEvtGap, t - g_lastEvt);
		A("STALL %s draw=%.0fms events=%.0fms defaultmode=%.0fms (displaylink ticks %ld)",
		  argc > 1 ? argv[1] : "-", g_maxTickGap * 1000, evt * 1000, beat * 1000, g_ticks);
	}
	else if (!strcmp(c, "quit"))
	{
		for (Sess* x in g_sessions.allValues)
			do_free(x);
		A("QUIT");
		exit(0);
	}
	else
		A("UNKNOWN %s", c);
}

int main(int argc, char** argv)
{
	(void)argc;
	(void)argv;
	@autoreleasepool
	{
		[NSApplication sharedApplication];
		g_sessions = [NSMutableDictionary dictionary];
		const char* name = getenv("NARU_CLIP_PASTEBOARD");
		g_pb = (name && *name) ? [NSPasteboard pasteboardWithName:@(name)] : [NSPasteboard generalPasteboard];

		Meter* m = [Meter new];
		CADisplayLink* dl = [NSScreen.mainScreen displayLinkWithTarget:m selector:@selector(tick:)];
		[dl addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
		[NSTimer scheduledTimerWithTimeInterval:0.01
		                                repeats:YES
		                                  block:^(NSTimer* t) {
			                                  (void)t;
			                                  double n = CACurrentMediaTime();
			                                  if (n - g_lastBeat > g_maxBeatGap)
				                                  g_maxBeatGap = n - g_lastBeat;
			                                  g_lastBeat = n;
		                                  }];
		stall_reset();
		// input latency probe: an application-defined event every 10 ms, timed when AppKit
		// dequeues it (what a key press in the session window would experience)
		[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskApplicationDefined
		                                      handler:^NSEvent*(NSEvent* e) {
			                                      double n = CACurrentMediaTime();
			                                      if (n - g_lastEvt > g_maxEvtGap)
				                                      g_maxEvtGap = n - g_lastEvt;
			                                      g_lastEvt = n;
			                                      return nil;
		                                      }];
		dispatch_async(dispatch_get_global_queue(0, 0), ^{
			for (;;)
			{
				NSEvent* e = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:7 data1:0 data2:0];
				[NSApp postEvent:e atStart:NO];
				usleep(10000);
			}
		});

		dispatch_async(dispatch_get_global_queue(0, 0), ^{
			char line[1024];
			while (fgets(line, sizeof line, stdin))
			{
				line[strcspn(line, "\r\n")] = 0;
				if (!strncmp(line, "sleep ", 6))
				{
					usleep((useconds_t)atoi(line + 6) * 1000);
					continue;
				}
				char* cmd = strdup(line);
				dispatch_async(dispatch_get_main_queue(), ^{
					command(cmd);
					free(cmd);
				});
			}
			dispatch_async(dispatch_get_main_queue(), ^{
				char q[] = "quit";
				command(q);
			});
		});
		A("READY %d", getpid());
		[NSApp run];
	}
	return 0;
}

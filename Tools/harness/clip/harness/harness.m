// Loopback driver for the Naru clipboard bridge. Connects a naru_session to clip-server,
// runs the main run loop (like the app), polls the pasteboard changeCount every 0.2 s and
// calls naru_clipboard_local_changed (like the Swift session layer).
// stdin commands: connect | disconnect | free | cycle N | quit
// Output lines: "H <event>".
#import <AppKit/AppKit.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "NaruRDP.h"

static naru_session* g_s = NULL;
static const char* g_host = "127.0.0.1";
static const char* g_port = "34000";
static const char* g_extra = NULL; // extra arg, e.g. "+clipboard:direction-to:local"
static volatile int g_state = 0;

#define H(...) do { printf("H " __VA_ARGS__); printf("\n"); fflush(stdout); } while (0)

static void state_cb(void* user, naru_state st, const naru_disconnect_info* info)
{
	(void)user;
	g_state = st;
	if (info)
		H("STATE %d err=%s", st, info->error_name ? info->error_name : "-");
	else
		H("STATE %d", st);
}
static naru_cert_decision cert_cb(void* u, const naru_certificate* c) { (void)u; (void)c; return NARU_CERT_TRUST_ONCE; }
static bool auth_cb(void* u, naru_credentials* c) { (void)u; (void)c; return true; }

static void do_connect(void)
{
	if (g_s)
		return;
	naru_callbacks cb = { 0 };
	cb.state_changed = state_cb;
	cb.verify_certificate = cert_cb;
	cb.authenticate = auth_cb;
	g_s = naru_session_new(&cb);
	char v[128];
	snprintf(v, sizeof v, "/v:%s:%s", g_host, g_port);
	const char* args[8];
	int n = 0;
	args[n++] = v;
	args[n++] = "/cert:ignore";
	args[n++] = "/sec:tls";
	args[n++] = g_extra ? g_extra : "+clipboard";
	char err[256] = { 0 };
	if (!naru_session_apply_args(g_s, n, args, err, sizeof err))
		H("ARGS-FAIL %s", err);
	naru_session_set_credentials(g_s, "clip", "", "clip");
	naru_session_set_display(g_s, 800, 600, 100, 100);
	if (!naru_session_connect(g_s))
		H("CONNECT-FAIL");
}

static void do_free(void)
{
	if (!g_s)
		return;
	naru_session* s = g_s;
	g_s = NULL;
	naru_session_free(s); // main thread, like the app
	H("FREED");
}

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		if (argc > 1)
			g_port = argv[1];
		if (argc > 2)
			g_extra = argv[2];
		[NSApplication sharedApplication];
		const char* name = getenv("NARU_CLIP_PASTEBOARD");
		NSPasteboard* pb = (name && *name) ? [NSPasteboard pasteboardWithName:@(name)]
		                                   : [NSPasteboard generalPasteboard];
		__block NSInteger last = pb.changeCount;
		NSTimer* t = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(NSTimer* timer) {
			(void)timer;
			NSInteger cc = pb.changeCount;
			if (cc != last)
			{
				last = cc;
				H("LOCAL-CHANGE %ld", (long)cc);
				if (g_s)
					naru_clipboard_local_changed(g_s);
			}
		}];
		[[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];

		dispatch_async(dispatch_get_global_queue(0, 0), ^{
			char line[512];
			while (fgets(line, sizeof line, stdin))
			{
				line[strcspn(line, "\r\n")] = 0;
				char* cmd = strdup(line);
				dispatch_sync(dispatch_get_main_queue(), ^{
					if (!strcmp(cmd, "connect"))
						do_connect();
					else if (!strcmp(cmd, "disconnect"))
					{
						if (g_s)
							naru_session_disconnect(g_s);
					}
					else if (!strcmp(cmd, "free"))
						do_free();
					else if (!strcmp(cmd, "notify"))
					{
						if (g_s)
							naru_clipboard_local_changed(g_s);
					}
					else if (!strcmp(cmd, "quit"))
					{
						do_free();
						H("QUIT");
						exit(0);
					}
					else if (cmd[0])
						H("UNKNOWN %s", cmd);
				});
				// cycle N: connect, wait for connected, free immediately (stress attach/detach)
				if (!strncmp(cmd, "cycle ", 6))
				{
					int n = atoi(cmd + 6);
					for (int i = 0; i < n; i++)
					{
						dispatch_sync(dispatch_get_main_queue(), ^{ do_connect(); });
						for (int w = 0; w < 100 && g_state != NARU_STATE_CONNECTED; w++)
							usleep(50000);
						usleep((useconds_t)(arc4random_uniform(400) * 1000));
						dispatch_sync(dispatch_get_main_queue(), ^{ do_free(); });
						H("CYCLE %d", i + 1);
					}
				}
				free(cmd);
			}
			dispatch_async(dispatch_get_main_queue(), ^{
				do_free();
				exit(0);
			});
		});
		[NSApp run];
	}
	return 0;
}

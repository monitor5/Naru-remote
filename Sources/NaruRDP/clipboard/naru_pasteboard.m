/*
 * AppKit half of the clipboard bridge (ARC). See naru_pasteboard.h.
 *
 * Threads: snapshot / read may run on any thread (NSPasteboard is safe to read off the main
 * thread). Every pasteboard write and every provider bookkeeping change happens on the main
 * queue. Blocks that run later always hold a core reference (naru_clip_retain), and the core
 * owns this object, so `self` stays valid inside them.
 *
 * Waiting promises. AppKit calls a lazy provider on the main thread, in the default run loop
 * mode, whenever another application pastes. While the core waits for the server it pumps the
 * main run loop through naru_pb_main_pump() in kWaitMode, a private mode that is made one of
 * the common modes: the session's CADisplayLink (common modes) keeps drawing, the main queue
 * keeps running, but default-mode work (timers, the next paste request) waits. Our own
 * pasteboard writes that arrive on the main queue during such a wait are deferred until it
 * returned (run_idle), so the pasteboard is never rewritten from inside a provider.
 */
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "naru_pasteboard.h"

static NSPasteboardType const kTransientType = @"org.nspasteboard.TransientType";
static NSPasteboardType const kConcealedType = @"org.nspasteboard.ConcealedType";
static NSString* const kWaitMode = @"com.naru.clipboard.wait";

/* ---- prefetch policy -------------------------------------------------------------- *
 * Remote text (CF_UNICODETEXT, then HTML/RTF if the text was small and fast, see
 * naru_clipboard.c) is fetched eagerly when a server format list arrives while Naru is the
 * active application or was until kPrefetchGraceMs ago, and again for the current offer when
 * Naru resigns active (the user is about to paste elsewhere). A format list that arrives
 * while the user works in another Mac app (remote programs changing the clipboard on their
 * own) stays lazy, like images and files always are. The environment variable
 * NARU_CLIP_PREFETCH=always|never overrides this (tests). */
static const uint64_t kPrefetchGraceMs = 5000;

enum
{
	PREFETCH_AUTO = 0,
	PREFETCH_ALWAYS = 1,
	PREFETCH_NEVER = 2
};
static int g_prefetch_mode = PREFETCH_AUTO; /* set once */
static _Atomic bool g_app_active = false;
static _Atomic uint64_t g_resigned_ms = 0;

static int g_pump_depth = 0; /* main thread only */

/* One NSPasteboard instance per name is shared by the whole process, and it is not safe to
 * use from two threads at once (two sessions' workers crashed in -[NSPasteboard
 * _updateTypeCacheIfNeeded]). Every access of this file holds g_pb_mutex: workers block on
 * it, the main thread only try-locks (run_idle retries). AppKit's own servicing of our
 * promises on the main thread is outside our control. */
static pthread_mutex_t g_pb_mutex = PTHREAD_MUTEX_INITIALIZER;

static uint64_t ms_now(void)
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ull;
}

/* Runs `b` on the main queue, but never inside a waiting promise (it would rewrite the
 * pasteboard from within a provider): then it is retried a little later. */
static void run_idle(dispatch_block_t b)
{
	if (g_pump_depth > 0 || pthread_mutex_trylock(&g_pb_mutex) != 0)
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC),
		               dispatch_get_main_queue(), ^{
			               run_idle(b);
		               });
	else
	{
		b();
		pthread_mutex_unlock(&g_pb_mutex);
	}
}

static void on_main_idle(dispatch_block_t b)
{
	dispatch_async(dispatch_get_main_queue(), ^{
		run_idle(b);
	});
}

bool naru_pb_main_pump(unsigned slice_ms, bool events)
{
	if (!pthread_main_np() || g_pump_depth > 0)
		return false;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		CFRunLoopAddCommonMode(CFRunLoopGetMain(), (__bridge CFStringRef)kWaitMode);
	});
	g_pump_depth++;
	@autoreleasepool
	{
		const NSTimeInterval slice = slice_ms / 1000.0;
		if (events && NSApp)
		{
			/* Dequeue and dispatch like a modal loop: keeps the app responsive (no
			 * beachball) during long image waits. A paste re-entering us from here finds
			 * g_pump_depth > 0 and answers from the cache only. */
			NSEvent* e = [NSApp nextEventMatchingMask:NSEventMaskAny
			                                untilDate:[NSDate dateWithTimeIntervalSinceNow:slice]
			                                   inMode:kWaitMode
			                                  dequeue:YES];
			if (e)
				[NSApp sendEvent:e];
		}
		else
			CFRunLoopRunInMode((__bridge CFStringRef)kWaitMode, slice, true);
	}
	g_pump_depth--;
	return true;
}

bool naru_pb_prefetch_wanted(void)
{
	switch (g_prefetch_mode)
	{
		case PREFETCH_ALWAYS:
			return true;
		case PREFETCH_NEVER:
			return false;
		default:
			if (atomic_load(&g_app_active))
				return true;
			{
				const uint64_t r = atomic_load(&g_resigned_ms);
				return r && ms_now() - r < kPrefetchGraceMs;
			}
	}
}

/* One lazy offer of server data. NSPasteboardItem does not retain its data provider, so
 * NaruPasteboard keeps the current one alive until it is replaced or the pasteboard says it
 * is finished with it. */
@class NaruPasteboard;

@interface NaruClipProvider : NSObject <NSPasteboardItemDataProvider>
- (instancetype)initWithCore:(naru_clipboard*)core generation:(uint64_t)gen;
@property(nonatomic, readonly) uint64_t generation;
@property(nonatomic, readonly) naru_clipboard* core;
@property(nonatomic) uint32_t kinds; /* NARU_KIND_* offered */
@property(atomic, weak) NaruPasteboard* owner;
@end

@interface NaruPasteboard : NSObject
@property(nonatomic, strong) NSPasteboard* pasteboard;
@property(nonatomic, assign) naru_clipboard* core; /* owner, not retained */
@property(nonatomic, assign) naru_pb* pbc;          /* the C struct around this object */
@property(nonatomic, strong) NaruClipProvider* provider; /* main thread only */
@property(nonatomic, assign) BOOL general;
@end

struct naru_pb
{
	void* obj;                 /* NaruPasteboard, CFBridgingRetain'ed */
	_Atomic long owned_change; /* changeCount right after our last write, -1 = none */
	bool general;
};

static NaruPasteboard* pb_obj(const naru_pb* pb)
{
	return (__bridge NaruPasteboard*)pb->obj;
}

/* The provider of the newest offer written by any session (main thread only): when Naru
 * resigns active, its text is prefetched if the pasteboard still holds it. */
static __weak NaruClipProvider* g_current_provider = nil;

static void policy_setup(void)
{
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		const char* env = getenv("NARU_CLIP_PREFETCH");
		if (env && !strcmp(env, "always"))
			g_prefetch_mode = PREFETCH_ALWAYS;
		else if (env && !strcmp(env, "never"))
			g_prefetch_mode = PREFETCH_NEVER;
		dispatch_async(dispatch_get_main_queue(), ^{
			atomic_store(&g_app_active, NSApp ? (bool)NSApp.isActive : false);
			NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
			NSOperationQueue* mq = [NSOperationQueue mainQueue];
			[nc addObserverForName:NSApplicationDidBecomeActiveNotification
			                object:nil
			                 queue:mq
			            usingBlock:^(NSNotification* n) {
				            (void)n;
				            atomic_store(&g_app_active, true);
			            }];
			[nc addObserverForName:NSApplicationDidResignActiveNotification
			                object:nil
			                 queue:mq
			            usingBlock:^(NSNotification* n) {
				            (void)n;
				            atomic_store(&g_app_active, false);
				            atomic_store(&g_resigned_ms, ms_now());
				            NaruClipProvider* p = g_current_provider;
				            NaruPasteboard* o = p.owner;
				            if (p && o && o.pbc && pthread_mutex_trylock(&g_pb_mutex) == 0)
				            {
					            const bool mine =
					                o.pasteboard.changeCount == atomic_load(&o.pbc->owned_change);
					            pthread_mutex_unlock(&g_pb_mutex);
					            if (mine)
						            naru_clip_prefetch(p.core, p.generation);
				            }
			            }];
		});
	});
}

/* ---------------------------------------------------------------------------------- */

@implementation NaruClipProvider

- (instancetype)initWithCore:(naru_clipboard*)core generation:(uint64_t)gen
{
	if ((self = [super init]))
	{
		naru_clip_retain(core);
		_core = core;
		_generation = gen;
	}
	return self;
}

- (void)dealloc
{
	if (_core)
		naru_clip_release(_core);
}

- (void)pasteboard:(NSPasteboard*)pasteboard
                  item:(NSPasteboardItem*)item
    provideDataForType:(NSPasteboardType)type
{
	/* Our own worker reading the pasteboard for the server: never ask the server for the
	 * data it just gave us. */
	if (naru_clip_is_reading_thread(_core))
		return;

	naru_pb_type want;
	if ([type isEqualToString:NSPasteboardTypeString])
		want = NARU_PBT_STRING;
	else if ([type isEqualToString:NSPasteboardTypeHTML])
		want = NARU_PBT_HTML;
	else if ([type isEqualToString:NSPasteboardTypeRTF])
		want = NARU_PBT_RTF;
	else if ([type isEqualToString:NSPasteboardTypePNG])
		want = NARU_PBT_PNG;
	else if ([type isEqualToString:NSPasteboardTypeTIFF])
		want = NARU_PBT_TIFF;
	else
		return;

	size_t len = 0;
	bool pending = false;
	uint8_t* bytes = naru_clip_provide(_core, _generation, want, &len, &pending);
	if (!bytes)
	{
		/* AppKit remembers that this item had no data for the type and never asks again.
		 * The answer is still on its way into the cache: put a fresh promise of the same
		 * server data on the pasteboard (after this callback), so the next paste gets it. */
		NaruPasteboard* o = self.owner;
		if (pending && o && o.pbc && self.kinds &&
		    pasteboard.changeCount == atomic_load(&o.pbc->owned_change))
			naru_pb_offer(o.pbc, self.kinds, _generation);
		return;
	}
	NSData* data = [NSData dataWithBytesNoCopy:bytes length:len freeWhenDone:YES];
	if (want == NARU_PBT_STRING)
	{
		NSString* s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
		if (s)
			[item setString:s forType:type];
	}
	else
		[item setData:data forType:type];
}

- (void)pasteboardFinishedWithDataProvider:(NSPasteboard*)pasteboard
{
	(void)pasteboard;
	NaruClipProvider* me = self;
	dispatch_async(dispatch_get_main_queue(), ^{
		NaruPasteboard* owner = me.owner;
		if (owner && owner.provider == me)
			owner.provider = nil;
	});
}

@end

/* ---------------------------------------------------------------------------------- */

@implementation NaruPasteboard
@end

/* ---------------------------------------------------------------------------------- */

naru_pb* naru_pb_create(naru_clipboard* core)
{
	@autoreleasepool
	{
		naru_pb* pb = calloc(1, sizeof(*pb));
		if (!pb)
			return NULL;
		NaruPasteboard* obj = [NaruPasteboard new];
		obj.core = core;
		obj.pbc = pb;
		policy_setup();
		const char* name = getenv("NARU_CLIP_PASTEBOARD");
		if (name && name[0])
			obj.pasteboard = [NSPasteboard pasteboardWithName:@(name)];
		else
			obj.pasteboard = [NSPasteboard generalPasteboard];
		obj.general = (obj.pasteboard == [NSPasteboard generalPasteboard]);
		if (!obj.pasteboard)
		{
			free(pb);
			return NULL;
		}
		pb->general = obj.general;
		atomic_store(&pb->owned_change, -1);
		pb->obj = (void*)CFBridgingRetain(obj);
		return pb;
	}
}

void naru_pb_destroy(naru_pb* pb)
{
	if (!pb)
		return;
	if (pb->obj)
	{
		NaruPasteboard* obj = (NaruPasteboard*)CFBridgingRelease(pb->obj);
		/* The provider holds a core reference, so it is gone by now (dropped in detach). */
		obj.core = NULL;
		obj.pbc = NULL;
		obj = nil;
	}
	free(pb);
}

bool naru_pb_is_general(const naru_pb* pb)
{
	return pb && pb->general;
}

static bool is_image_type(NSPasteboardType t)
{
	if ([t isEqualToString:NSPasteboardTypePNG] || [t isEqualToString:NSPasteboardTypeTIFF])
		return true;
	UTType* ut = [UTType typeWithIdentifier:t];
	return ut && [ut conformsToType:UTTypeImage];
}

void naru_pb_snapshot(naru_pb* pb, naru_pb_snap* snap)
{
	memset(snap, 0, sizeof(*snap));
	snap->change = -1;
	if (!pb)
		return;
	pthread_mutex_lock(&g_pb_mutex);
	@autoreleasepool
	{
		NSPasteboard* p = pb_obj(pb).pasteboard;
		/* changeCount first: if the contents change while we look at the types, the next
		 * notify sees a different count and announces again. */
		snap->change = p.changeCount;
		snap->owned = (snap->change == atomic_load(&pb->owned_change));
		NSArray<NSPasteboardType>* types = p.types;
		for (NSPasteboardType t in types)
		{
			if ([t isEqualToString:kTransientType])
				snap->transient = true;
			else if ([t isEqualToString:kConcealedType])
				snap->concealed = true;
			else if ([t isEqualToString:NSPasteboardTypeFileURL])
				snap->kinds |= NARU_KIND_FILES;
			else if ([t isEqualToString:NSPasteboardTypeString])
				snap->kinds |= NARU_KIND_TEXT;
			else if ([t isEqualToString:NSPasteboardTypeHTML])
				snap->kinds |= NARU_KIND_HTML;
			else if ([t isEqualToString:NSPasteboardTypeRTF])
				snap->kinds |= NARU_KIND_RTF;
			else if (!(snap->kinds & NARU_KIND_IMAGE) && is_image_type(t))
				snap->kinds |= NARU_KIND_IMAGE;
		}
	}
	pthread_mutex_unlock(&g_pb_mutex);
}

static uint8_t* copy_bytes(const void* src, size_t n, size_t* len)
{
	uint8_t* out = malloc(n ? n : 1);
	if (!out)
		return NULL;
	if (n)
		memcpy(out, src, n);
	*len = n;
	return out;
}

static uint8_t* read_uri_list(NSPasteboard* p, size_t max_bytes, size_t* len)
{
	NSArray<NSURL*>* urls =
	    [p readObjectsForClasses:@[ [NSURL class] ]
	                     options:@{ NSPasteboardURLReadingFileURLsOnlyKey : @YES }];
	if (urls.count == 0)
		return NULL;
	static const char hex[] = "0123456789ABCDEF";
	NSMutableData* list = [NSMutableData data];
	for (NSURL* u in urls)
	{
		/* Finder puts file reference URLs (file:///.file/id=...) on the pasteboard */
		NSURL* path = u.filePathURL;
		const char* fs = path.fileSystemRepresentation;
		if (!fs || !fs[0])
			continue;
		/* NSURL hands out decomposed (NFD) names, but WinPR finds files by comparing
		 * readdir() names byte for byte: use the name as stored on disk. */
		char real[PATH_MAX];
		if (!realpath(fs, real))
			continue;
		size_t n = strlen(real);
		while (n > 1 && real[n - 1] == '/')
			real[--n] = 0;
		[list appendBytes:"file://" length:7];
		for (const unsigned char* p = (const unsigned char*)real; *p; p++)
		{
			const unsigned char ch = *p;
			if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') ||
			    strchr("/-._~", ch))
				[list appendBytes:p length:1];
			else
			{
				const char esc[3] = { '%', hex[ch >> 4], hex[ch & 15] };
				[list appendBytes:esc length:3];
			}
		}
		[list appendBytes:"\r\n" length:2];
	}
	if (!list.length || list.length > max_bytes)
		return NULL;
	return copy_bytes(list.bytes, list.length, len);
}

static uint8_t* pb_read_locked(naru_pb* pb, uint32_t kind, size_t max_bytes, size_t* len);

uint8_t* naru_pb_read(naru_pb* pb, uint32_t kind, size_t max_bytes, size_t* len)
{
	*len = 0;
	if (!pb)
		return NULL;
	pthread_mutex_lock(&g_pb_mutex);
	uint8_t* out = pb_read_locked(pb, kind, max_bytes, len);
	pthread_mutex_unlock(&g_pb_mutex);
	return out;
}

static uint8_t* pb_read_locked(naru_pb* pb, uint32_t kind, size_t max_bytes, size_t* len)
{
	@autoreleasepool
	{
		NSPasteboard* p = pb_obj(pb).pasteboard;
		NSData* d = nil;
		switch (kind)
		{
			case NARU_KIND_TEXT:
			{
				NSString* s = [p stringForType:NSPasteboardTypeString];
				d = [s dataUsingEncoding:NSUTF8StringEncoding];
				break;
			}
			case NARU_KIND_HTML:
			{
				d = [p dataForType:NSPasteboardTypeHTML];
				const uint8_t* b = d.bytes;
				if (d.length >= 2 && ((b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF)))
				{
					/* some applications write UTF-16 with a BOM: CF_HTML needs UTF-8 */
					NSString* s = [[NSString alloc] initWithData:d encoding:NSUnicodeStringEncoding];
					d = [s dataUsingEncoding:NSUTF8StringEncoding];
				}
				if (!d)
				{
					NSString* s = [p stringForType:NSPasteboardTypeHTML];
					d = [s dataUsingEncoding:NSUTF8StringEncoding];
				}
				break;
			}
			case NARU_KIND_RTF:
				d = [p dataForType:NSPasteboardTypeRTF];
				break;
			case NARU_KIND_IMAGE:
			{
				NSArray<NSPasteboardType>* types = p.types;
				NSPasteboardType pick = nil;
				if ([types containsObject:NSPasteboardTypePNG])
					pick = NSPasteboardTypePNG;
				else if ([types containsObject:NSPasteboardTypeTIFF])
					pick = NSPasteboardTypeTIFF;
				else
				{
					for (NSPasteboardType t in types)
					{
						if (is_image_type(t))
						{
							pick = t;
							break;
						}
					}
				}
				if (pick)
					d = [p dataForType:pick];
				break;
			}
			case NARU_KIND_FILES:
				return read_uri_list(p, max_bytes, len);
			default:
				break;
		}
		if (!d || d.length > max_bytes)
			return NULL;
		return copy_bytes(d.bytes, d.length, len);
	}
}

void naru_pb_offer(naru_pb* pb, uint32_t kinds, uint64_t gen)
{
	if (!pb || !kinds)
		return;
	NaruPasteboard* obj = pb_obj(pb);
	naru_clipboard* core = obj.core;
	naru_clip_retain(core);
	on_main_idle(^{
		@autoreleasepool
		{
			if (naru_clip_offer_wanted(core, gen))
			{
				NSMutableArray<NSPasteboardType>* types = [NSMutableArray array];
				if (kinds & NARU_KIND_TEXT)
					[types addObject:NSPasteboardTypeString];
				if (kinds & NARU_KIND_HTML)
					[types addObject:NSPasteboardTypeHTML];
				if (kinds & NARU_KIND_RTF)
					[types addObject:NSPasteboardTypeRTF];
				if (kinds & NARU_KIND_IMAGE)
				{
					[types addObject:NSPasteboardTypePNG];
					[types addObject:NSPasteboardTypeTIFF];
				}
				NaruClipProvider* provider = [[NaruClipProvider alloc] initWithCore:core
				                                                         generation:gen];
				provider.owner = obj;
				provider.kinds = kinds;
				NSPasteboardItem* item = [NSPasteboardItem new];
				if (types.count && [item setDataProvider:provider forTypes:types])
				{
					NSPasteboard* p = obj.pasteboard;
					/* Universal Clipboard would otherwise fetch everything right away */
					[p prepareForNewContentsWithOptions:NSPasteboardContentsCurrentHostOnly];
					obj.provider = provider;
					if ([p writeObjects:@[ item ]])
					{
						atomic_store(&pb->owned_change, p.changeCount);
						g_current_provider = provider;
					}
					else
						obj.provider = nil;
				}
			}
		}
		naru_clip_release(core);
	});
}

/* Main thread. `reoffer`: only if the pasteboard still shows this pb's previous file offer.
 * Consumes one core reference. */
static void offer_files_attempt(naru_pb* pb, naru_clipboard* core, uint64_t gen, bool reoffer,
                                unsigned tries)
{
	@autoreleasepool
	{
		NaruPasteboard* obj = pb_obj(pb);
		NSPasteboard* general = [NSPasteboard generalPasteboard];
		const bool still = !reoffer || general.changeCount == atomic_load(&pb->owned_change);
		if (still && naru_clip_offer_wanted(core, gen))
		{
			switch (naru_clip_offer_files_main(core, gen))
			{
				case NARU_OFFER_DONE:
					obj.provider = nil; /* the helper replaced the pasteboard */
					atomic_store(&pb->owned_change, general.changeCount);
					break;
				case NARU_OFFER_BUSY:
					if (tries < 600) /* ~30 s: another session's teardown waits for a download */
					{
						dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC),
						               dispatch_get_main_queue(), ^{
							               run_idle(^{
								               offer_files_attempt(pb, core, gen, reoffer,
								                                   tries + 1);
							               });
						               });
						return; /* the reference goes with the retry */
					}
					break;
				case NARU_OFFER_FAILED:
					break;
			}
		}
	}
	naru_clip_release(core);
}

static void queue_offer_files(naru_pb* pb, uint64_t gen, bool reoffer)
{
	if (!pb)
		return;
	NaruPasteboard* obj = pb_obj(pb);
	if (!obj.general)
		return; /* FreeRDP's file helper always writes the general pasteboard */
	naru_clipboard* core = obj.core;
	naru_clip_retain(core);
	on_main_idle(^{
		offer_files_attempt(pb, core, gen, reoffer, 0);
	});
}

void naru_pb_offer_files(naru_pb* pb, uint64_t gen)
{
	queue_offer_files(pb, gen, false);
}

void naru_pb_reoffer_files(naru_pb* pb, uint64_t gen)
{
	queue_offer_files(pb, gen, true);
}

void naru_pb_detach(naru_pb* pb)
{
	if (!pb)
		return;
	NaruPasteboard* obj = pb_obj(pb);
	naru_clipboard* core = obj.core;
	naru_clip_retain(core);
	on_main_idle(^{
		@autoreleasepool
		{
			NSPasteboard* p = obj.pasteboard;
			const long owned = atomic_exchange(&pb->owned_change, -1);
			/* A dead promise would paste nothing: clear it if it is still ours. Files
			 * offered by FreeRDP's helper live on the general pasteboard. */
			if (owned >= 0 && p.changeCount == owned)
				[p clearContents];
			obj.provider = nil; /* breaks provider -> core -> pb */
		}
		naru_clip_release(core);
	});
}

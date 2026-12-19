// pbtool <pasteboard-name> <op> [file]
//   types | write-text <file> | write-html <file> | write-rtf <file> | write-png <file>
//   | write-tiff <file> | write-transient-text <file> | write-files <path>... | read-text <out>
//   | read-html <out> | read-rtf <out> | read-png <out> | read-tiff <out> | read-files
//   | count | clear
// A separate process, so promised data is fulfilled through pasteboardd like a real paste.
#import <AppKit/AppKit.h>
#include <stdio.h>

static int writeData(NSPasteboard* pb, NSData* d, NSPasteboardType t)
{
	if (!d) { fprintf(stderr, "cannot read input\n"); return 2; }
	[pb clearContents];
	return [pb setData:d forType:t] ? 0 : 1;
}

static int readType(NSPasteboard* pb, NSPasteboardType t, const char* out)
{
	NSDate* t0 = [NSDate date];
	NSData* d = [pb dataForType:t];
	double ms = -[t0 timeIntervalSinceNow] * 1000;
	if (!d) { printf("READ %s none %.0fms\n", t.UTF8String, ms); return 1; }
	[d writeToFile:@(out) atomically:NO];
	printf("READ %s %lu bytes %.0fms\n", t.UTF8String, (unsigned long)d.length, ms);
	return 0;
}

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		if (argc < 3) return 2;
		NSPasteboard* pb = strcmp(argv[1], "general") ? [NSPasteboard pasteboardWithName:@(argv[1])]
		                                              : [NSPasteboard generalPasteboard];
		const char* op = argv[2];
		NSData* in = argc > 3 ? [NSData dataWithContentsOfFile:@(argv[3])] : nil;
		if (!strcmp(op, "types")) {
			for (NSPasteboardType t in pb.types) printf("%s\n", t.UTF8String);
			return 0;
		}
		if (!strcmp(op, "save")) { // save <dir>: every item / type as a file
			NSString* dir = @(argv[3]);
			[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
			NSUInteger i = 0, nt = 0;
			for (NSPasteboardItem* it in pb.pasteboardItems) {
				NSString* idir = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%lu", (unsigned long)i++]];
				[[NSFileManager defaultManager] createDirectoryAtPath:idir withIntermediateDirectories:YES attributes:nil error:nil];
				NSUInteger k = 0;
				for (NSPasteboardType t in it.types) {
					NSData* d = [it dataForType:t];
					if (!d) continue;
					NSString* base = [idir stringByAppendingPathComponent:[NSString stringWithFormat:@"%lu", (unsigned long)k++]];
					[d writeToFile:[base stringByAppendingString:@".data"] atomically:NO];
					[t writeToFile:[base stringByAppendingString:@".type"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
					nt++;
				}
			}
			printf("saved %lu items, %lu types\n", (unsigned long)i, (unsigned long)nt);
			return 0;
		}
		if (!strcmp(op, "restore")) {
			NSString* dir = @(argv[3]);
			NSMutableArray* items = [NSMutableArray array];
			for (NSUInteger i = 0;; i++) {
				NSString* idir = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%lu", (unsigned long)i]];
				if (![[NSFileManager defaultManager] fileExistsAtPath:idir]) break;
				NSPasteboardItem* it = [NSPasteboardItem new];
				for (NSUInteger k = 0;; k++) {
					NSString* base = [idir stringByAppendingPathComponent:[NSString stringWithFormat:@"%lu", (unsigned long)k]];
					NSString* t = [NSString stringWithContentsOfFile:[base stringByAppendingString:@".type"] encoding:NSUTF8StringEncoding error:nil];
					if (!t) break;
					[it setData:[NSData dataWithContentsOfFile:[base stringByAppendingString:@".data"]] forType:t];
				}
				[items addObject:it];
			}
			[pb clearContents];
			if (items.count) [pb writeObjects:items];
			printf("restored %lu items\n", (unsigned long)items.count);
			return 0;
		}
		if (!strcmp(op, "coord-read")) { // coord-read <path> <out>: read like Finder (file coordination)
			NSError* err = nil;
			__block NSData* d = nil;
			NSDate* t0 = [NSDate date];
			[[[NSFileCoordinator alloc] initWithFilePresenter:nil] coordinateReadingItemAtURL:[NSURL fileURLWithPath:@(argv[3])] options:0 error:&err byAccessor:^(NSURL* u) { d = [NSData dataWithContentsOfURL:u]; }];
			printf("COORD %s %lu bytes %.0fms %s\n", argv[3], (unsigned long)d.length, -[t0 timeIntervalSinceNow]*1000, err ? err.description.UTF8String : "");
			if (d) [d writeToFile:@(argv[4]) atomically:NO];
			return d ? 0 : 1;
		}
		if (!strcmp(op, "count")) { printf("%ld\n", (long)pb.changeCount); return 0; }
		if (!strcmp(op, "clear")) { [pb clearContents]; return 0; }
		if (!strcmp(op, "write-text")) {
			NSString* s = [[NSString alloc] initWithData:in encoding:NSUTF8StringEncoding];
			[pb clearContents];
			return [pb setString:s forType:NSPasteboardTypeString] ? 0 : 1;
		}
		if (!strcmp(op, "write-transient-text")) {
			NSString* s = [[NSString alloc] initWithData:in encoding:NSUTF8StringEncoding];
			[pb clearContents];
			[pb setString:s forType:NSPasteboardTypeString];
			[pb setData:[NSData data] forType:@"org.nspasteboard.TransientType"];
			return 0;
		}
		if (!strcmp(op, "write-concealed-text")) { // like a password manager
			NSString* s = [[NSString alloc] initWithData:in encoding:NSUTF8StringEncoding];
			[pb clearContents];
			[pb setString:s forType:NSPasteboardTypeString];
			[pb setData:[NSData data] forType:@"org.nspasteboard.ConcealedType"];
			return 0;
		}
		if (!strcmp(op, "read-attributed")) { // like an NSTextView paste: rich types first
			NSDate* t0 = [NSDate date];
			NSArray* objs = [pb readObjectsForClasses:@[ NSAttributedString.class, NSString.class ] options:nil];
			double ms = -[t0 timeIntervalSinceNow] * 1000;
			id o = objs.firstObject;
			NSString* s = [o isKindOfClass:NSAttributedString.class] ? [o string] : o;
			if (!s) { printf("READ attributed none %.0fms\n", ms); return 1; }
			if (argc > 3) [[s dataUsingEncoding:NSUTF8StringEncoding] writeToFile:@(argv[3]) atomically:NO];
			printf("READ attributed %s %lu chars %.0fms\n", [o isKindOfClass:NSAttributedString.class] ? "rich" : "plain", (unsigned long)s.length, ms);
			return 0;
		}
		if (!strcmp(op, "write-html")) {
			NSString* s = [[NSString alloc] initWithData:in encoding:NSUTF8StringEncoding];
			[pb clearContents];
			[pb setString:s forType:NSPasteboardTypeHTML];
			[pb setString:@"plain fallback" forType:NSPasteboardTypeString];
			return 0;
		}
		if (!strcmp(op, "write-html-data")) return writeData(pb, in, NSPasteboardTypeHTML);
		if (!strcmp(op, "write-rtf")) return writeData(pb, in, NSPasteboardTypeRTF);
		if (!strcmp(op, "write-png")) return writeData(pb, in, NSPasteboardTypePNG);
		if (!strcmp(op, "write-tiff")) return writeData(pb, in, NSPasteboardTypeTIFF);
		if (!strcmp(op, "write-files")) {
			NSMutableArray* urls = [NSMutableArray array];
			for (int i = 3; i < argc; i++) [urls addObject:[NSURL fileURLWithPath:@(argv[i])]];
			[pb clearContents];
			return [pb writeObjects:urls] ? 0 : 1;
		}
		if (!strcmp(op, "read-text")) {
			NSDate* t0 = [NSDate date];
			NSString* s = [pb stringForType:NSPasteboardTypeString];
			double ms = -[t0 timeIntervalSinceNow] * 1000;
			if (!s) { printf("READ text none %.0fms\n", ms); return 1; }
			[[s dataUsingEncoding:NSUTF8StringEncoding] writeToFile:@(argv[3]) atomically:NO];
			printf("READ text %lu chars %.0fms\n", (unsigned long)s.length, ms);
			return 0;
		}
		if (!strcmp(op, "read-html")) return readType(pb, NSPasteboardTypeHTML, argv[3]);
		if (!strcmp(op, "read-rtf")) return readType(pb, NSPasteboardTypeRTF, argv[3]);
		if (!strcmp(op, "read-png")) return readType(pb, NSPasteboardTypePNG, argv[3]);
		if (!strcmp(op, "read-tiff")) return readType(pb, NSPasteboardTypeTIFF, argv[3]);
		if (!strcmp(op, "read-files")) {
			NSArray* urls = [pb readObjectsForClasses:@[ NSURL.class ] options:nil];
			for (NSURL* u in urls) printf("%s\n", u.path.UTF8String);
			return urls.count ? 0 : 1;
		}
		return 2;
	}
}

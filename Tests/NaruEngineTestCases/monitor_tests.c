/* Unit tests for the pure part of Sources/NaruEngine/graphics/naru_monitors.c: validation, truncation to
 * the server's limits, and the acceptance verdict (multimon.md §6 "Fallback (decision)").
 * Run by Tests/NaruEngineTests (swift test --filter NaruEngineTests).
 */
#include "NaruRDP.h"
#include "NaruEngineTestCases.h"

/* exported by naru_monitors.c without a header */
uint32_t naru_monitors_fit(const naru_monitor* in, uint32_t n, uint32_t max_monitors,
                           uint64_t area_budget, naru_monitor* out);

#include <stdio.h>

static int failures = 0, checks = 0;
#define CHECK(cond, ...)                                                                      \
	do                                                                                        \
	{                                                                                         \
		checks++;                                                                             \
		if (!(cond))                                                                          \
		{                                                                                     \
			failures++;                                                                       \
			printf("FAIL %s:%d: ", __FILE__, __LINE__);                                        \
			printf(__VA_ARGS__);                                                              \
			printf("\n");                                                                     \
		}                                                                                     \
	} while (0)

static naru_monitor M(int32_t l, int32_t t, uint32_t w, uint32_t h, bool primary, uint32_t ds)
{
	naru_monitor m = { 0 };
	m.left = l;
	m.top = t;
	m.width = w;
	m.height = h;
	m.flags = primary ? NARU_MONITOR_PRIMARY : 0;
	m.desktop_scale = ds;
	m.device_scale = ds >= 200 ? 180 : 100;
	return m;
}

static void test_validate(void)
{
	/* the real 3-display arrangement from multimon.md §3: built-in 2x primary, two 4K above */
	naru_monitor real3[] = { M(0, 0, 4112, 2582, true, 200), M(0, -2160, 3840, 2160, false, 200),
		                     M(3840, -2160, 3840, 2160, false, 200) };
	CHECK(naru_monitors_validate(real3, 3) == NARU_LAYOUT_OK, "real 3");
	/* mixed scale, monitor left of the primary (negative x), different heights */
	naru_monitor mixed[] = { M(0, 0, 3024, 1964, true, 200), M(-1920, 0, 1920, 1080, false, 100) };
	CHECK(naru_monitors_validate(mixed, 2) == NARU_LAYOUT_OK, "mixed");
	CHECK(naru_monitors_validate(NULL, 2) == NARU_LAYOUT_INVALID_ARGS, "null");
	CHECK(naru_monitors_validate(mixed, 0) == NARU_LAYOUT_INVALID_ARGS, "zero");
	CHECK(naru_monitors_validate(mixed, 17) == NARU_LAYOUT_INVALID_ARGS, "17");
	naru_monitor two_prim[] = { M(0, 0, 1920, 1080, true, 100), M(1920, 0, 1920, 1080, true, 100) };
	CHECK(naru_monitors_validate(two_prim, 2) == NARU_LAYOUT_NO_PRIMARY, "two primaries");
	naru_monitor no_prim[] = { M(0, 0, 1920, 1080, false, 100), M(1920, 0, 1920, 1080, false, 100) };
	CHECK(naru_monitors_validate(no_prim, 2) == NARU_LAYOUT_NO_PRIMARY, "no primary");
	naru_monitor off[] = { M(10, 0, 1920, 1080, true, 100) };
	CHECK(naru_monitors_validate(off, 1) == NARU_LAYOUT_PRIMARY_NOT_ORIGIN, "primary off origin");
	naru_monitor odd[] = { M(0, 0, 1921, 1080, true, 100) };
	CHECK(naru_monitors_validate(odd, 1) == NARU_LAYOUT_BAD_SIZE, "odd width");
	naru_monitor small[] = { M(0, 0, 198, 1080, true, 100) };
	CHECK(naru_monitors_validate(small, 1) == NARU_LAYOUT_BAD_SIZE, "small");
	naru_monitor big[] = { M(0, 0, 8194, 1080, true, 100) };
	CHECK(naru_monitors_validate(big, 1) == NARU_LAYOUT_BAD_SIZE, "big");
	naru_monitor edge[] = { M(0, 0, 8192, 8192, true, 100) };
	CHECK(naru_monitors_validate(edge, 1) == NARU_LAYOUT_OK, "8192 ok");
	naru_monitor ovl[] = { M(0, 0, 1920, 1080, true, 100), M(1900, 0, 1920, 1080, false, 100) };
	CHECK(naru_monitors_validate(ovl, 2) == NARU_LAYOUT_OVERLAP, "overlap");
	naru_monitor gap[] = { M(0, 0, 1920, 1080, true, 100), M(1922, 0, 1920, 1080, false, 100) };
	CHECK(naru_monitors_validate(gap, 2) == NARU_LAYOUT_GAP, "gap");
	naru_monitor corner[] = { M(0, 0, 1920, 1080, true, 100), M(1920, 1080, 1920, 1080, false, 100) };
	CHECK(naru_monitors_validate(corner, 2) == NARU_LAYOUT_GAP, "corner only is not touching");
	/* two groups: A-B touch, C touches neither */
	naru_monitor groups[] = { M(0, 0, 1000, 1000, true, 100), M(1000, 0, 1000, 1000, false, 100),
		                      M(5000, 0, 1000, 1000, false, 100), M(6000, 0, 1000, 1000, false, 100) };
	CHECK(naru_monitors_validate(groups, 4) == NARU_LAYOUT_GAP, "two groups");
	naru_monitor scale[] = { M(0, 0, 1920, 1080, true, 100) };
	scale[0].device_scale = 150;
	CHECK(naru_monitors_validate(scale, 1) == NARU_LAYOUT_BAD_SCALE, "device scale");
	scale[0].device_scale = 100;
	scale[0].desktop_scale = 99;
	CHECK(naru_monitors_validate(scale, 1) == NARU_LAYOUT_BAD_SCALE, "desktop scale");
	naru_monitor orient[] = { M(0, 0, 1920, 1080, true, 100) };
	orient[0].orientation = 45;
	CHECK(naru_monitors_validate(orient, 1) == NARU_LAYOUT_INVALID_ARGS, "orientation");
	/* 5 x 8192 in a row = 40960 > 32766 */
	naru_monitor row[5];
	for (int i = 0; i < 5; i++)
		row[i] = M(i * 8192, 0, 8192, 1000, i == 0, 100);
	CHECK(naru_monitors_validate(row, 5) == NARU_LAYOUT_TOO_LARGE, "too large");
	/* 16 monitors in a 4x4 grid of 1920x1080 */
	naru_monitor grid[16];
	for (int i = 0; i < 16; i++)
		grid[i] = M((i % 4) * 1920, (i / 4) * 1080, 1920, 1080, i == 0, 100);
	CHECK(naru_monitors_validate(grid, 16) == NARU_LAYOUT_OK, "grid 16");
}

static void test_fit(void)
{
	naru_monitor out[NARU_MAX_MONITORS];
	/* primary in the middle, one left, one right; max 2 keeps primary + first touching */
	naru_monitor three[] = { M(0, 0, 1920, 1080, true, 100), M(-1280, 0, 1280, 1024, false, 100),
		                     M(1920, 0, 1600, 900, false, 100) };
	uint32_t k = naru_monitors_fit(three, 3, 2, 0, out);
	CHECK(k == 2 && (out[0].flags & NARU_MONITOR_PRIMARY) && out[1].left == -1280, "fit 2 of 3");
	k = naru_monitors_fit(three, 3, 16, 0, out);
	CHECK(k == 3, "fit all");
	k = naru_monitors_fit(three, 3, 1, 0, out);
	CHECK(k == 1 && out[0].width == 1920, "fit 1");
	/* chain P - A - B where B touches only A, listed B first: max 3 still gets both */
	naru_monitor chain[] = { M(0, 0, 1000, 1000, true, 100), M(2000, 0, 1000, 1000, false, 100),
		                     M(1000, 0, 1000, 1000, false, 100) };
	k = naru_monitors_fit(chain, 3, 3, 0, out);
	CHECK(k == 3, "chain order");
	/* chain with max 2: B (not touching P) must not be taken before A */
	k = naru_monitors_fit(chain, 3, 2, 0, out);
	CHECK(k == 2 && out[1].left == 1000, "chain max 2 keeps contiguity");
	/* area budget: 2 * 1920*1080 allowed */
	k = naru_monitors_fit(three, 3, 16, 2ull * 1920 * 1080, out);
	CHECK(k == 2, "area budget");
	CHECK(naru_monitors_validate(out, k) == NARU_LAYOUT_OK, "fit result valid");
}

static void test_evaluate(void)
{
	naru_monitor req[] = { M(0, 0, 1920, 1080, true, 100), M(-1280, 0, 1280, 1024, false, 100) };
	/* union 3200 x 1080 */
	CHECK(naru_monitors_evaluate(req, 2, 3200, 1080, NULL, 0) == NARU_VERDICT_HONOURED,
	      "union, no list");
	naru_monitor rep[] = { M(1280, 0, 1920, 1080, true, 0), M(0, 0, 1280, 1024, false, 0) };
	CHECK(naru_monitors_evaluate(req, 2, 3200, 1080, rep, 2) == NARU_VERDICT_HONOURED,
	      "union, list of 2 (any base)");
	naru_monitor span[] = { M(0, 0, 3200, 1080, true, 0) };
	CHECK(naru_monitors_evaluate(req, 2, 3200, 1080, span, 1) == NARU_VERDICT_MISMATCH,
	      "one spanned monitor");
	/* the FreeRDP shadow server: primary size only */
	CHECK(naru_monitors_evaluate(req, 2, 1920, 1080, NULL, 0) == NARU_VERDICT_SINGLE, "primary");
	CHECK(naru_monitors_evaluate(req, 2, 1280, 1024, NULL, 0) == NARU_VERDICT_SINGLE,
	      "a secondary's size");
	CHECK(naru_monitors_evaluate(req, 2, 1600, 900, NULL, 0) == NARU_VERDICT_MISMATCH,
	      "unrelated size (e.g. the shared surface)");
	CHECK(naru_monitors_evaluate(req, 2, 0, 0, NULL, 0) == NARU_VERDICT_PENDING, "no desktop");
	CHECK(naru_monitors_evaluate(NULL, 0, 1920, 1080, NULL, 0) == NARU_VERDICT_PENDING,
	      "nothing requested");
	naru_monitor one[] = { M(0, 0, 2560, 1600, true, 100) };
	CHECK(naru_monitors_evaluate(one, 1, 2560, 1600, NULL, 0) == NARU_VERDICT_HONOURED,
	      "single honoured");
	CHECK(naru_monitors_evaluate(one, 1, 1920, 1080, NULL, 0) == NARU_VERDICT_MISMATCH,
	      "single not honoured");
	/* the server echoes the client's 2-monitor list but keeps 1920x1080 (multimon.md §6):
	 * the list is not passed because its union does not match the desktop */
	CHECK(naru_monitors_evaluate(req, 2, 1920, 1080, NULL, 0) == NARU_VERDICT_SINGLE,
	      "echo ignored");
	/* 3 requested, server list of 2 with matching union: mismatch */
	naru_monitor req3[] = { M(0, 0, 1000, 1000, true, 100), M(1000, 0, 1000, 1000, false, 100),
		                    M(0, 1000, 2000, 1000, false, 100) };
	naru_monitor rep2[] = { M(0, 0, 2000, 1000, true, 0), M(0, 1000, 2000, 1000, false, 0) };
	CHECK(naru_monitors_evaluate(req3, 3, 2000, 2000, rep2, 2) == NARU_VERDICT_MISMATCH,
	      "count differs");
}

int naru_test_monitors(int* out_checks)
{
	failures = 0; checks = 0;
	test_validate();
	test_fit();
	test_evaluate();
	printf("%d checks, %d failures\n", checks, failures);
	*out_checks = checks;
	return failures;
}

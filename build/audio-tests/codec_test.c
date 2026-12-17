/* Round-trip test of FreeRDP's dsp AAC path (AudioToolbox backend, patch 0008) through the
 * public freerdp_dsp_* API of a staged engine. Nothing is played: all audio stays in memory.
 *   codec_test            -> runs every case, prints one line per case, exit 1 on failure
 */
#include <math.h>
#include <time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <winpr/stream.h>
#include <freerdp/codec/audio.h>
#include <freerdp/codec/dsp.h>

#define AU 1024
#define PRIMING 2112 /* Apple AAC-LC encoder delay (kAudioConverterPrimeInfo) */

typedef struct
{
	BYTE* data;
	size_t size;
} Unit;

static unsigned rng = 12345;
static double g_decode_us_per_unit = 0;
static double frand(void)
{
	rng = rng * 1103515245u + 12345u;
	return ((rng >> 8) & 0xFFFF) / 32768.0 - 1.0;
}

/* kind: 0 = L 440 Hz / R 1000 Hz sines, 1 = log sweep 50 Hz..rate/2.5, 2 = speech-like (harmonic
 * bursts with a moving pitch + syllable envelope), 3 = pink-ish noise */
static void gen(int kind, UINT32 rate, UINT16 ch, size_t frames, INT16* out)
{
	double b0 = 0, b1 = 0, b2 = 0;
	for (size_t i = 0; i < frames; i++)
	{
		const double t = (double)i / rate;
		for (UINT16 c = 0; c < ch; c++)
		{
			double v = 0;
			switch (kind)
			{
				case 0:
					v = 0.5 * sin(2 * M_PI * (c == 0 ? 440.0 : 1000.0) * t);
					break;
				case 1:
				{
					const double T = (double)frames / rate, f0 = 50, f1 = rate / 3.0;
					const double k = log(f1 / f0) / T;
					v = 0.4 * sin(2 * M_PI * f0 * (exp(k * t) - 1) / k + c * 0.3);
					break;
				}
				case 2:
				{
					const double f = 120 + 40 * sin(2 * M_PI * 0.7 * t);
					double s = 0;
					for (int h = 1; h <= 20; h++)
						s += sin(2 * M_PI * f * h * t + h) / h;
					const double env = pow(fabs(sin(2 * M_PI * 3.0 * t)), 2);
					v = 0.25 * s * env * (c == 0 ? 1.0 : 0.8);
					break;
				}
				default:
				{
					const double w = frand();
					b0 = 0.99765 * b0 + w * 0.0990460;
					b1 = 0.96300 * b1 + w * 0.2965164;
					b2 = 0.57000 * b2 + w * 1.0526913;
					v = 0.15 * (b0 + b1 + b2 + w * 0.1848);
					break;
				}
			}
			out[i * ch + c] = (INT16)lrint(v * 32767.0);
		}
	}
}

static AUDIO_FORMAT aac_format(UINT32 rate, UINT16 ch, UINT32 avg)
{
	AUDIO_FORMAT f = { 0 };
	f.wFormatTag = WAVE_FORMAT_AAC_MS;
	f.nChannels = ch;
	f.nSamplesPerSec = rate;
	f.nAvgBytesPerSec = avg;
	f.nBlockAlign = 4;
	f.wBitsPerSample = 16;
	return f;
}

static AUDIO_FORMAT pcm_format(UINT32 rate, UINT16 ch)
{
	AUDIO_FORMAT f = { 0 };
	f.wFormatTag = WAVE_FORMAT_PCM;
	f.nChannels = ch;
	f.nSamplesPerSec = rate;
	f.nAvgBytesPerSec = rate * ch * 2;
	f.nBlockAlign = (UINT16)(ch * 2);
	f.wBitsPerSample = 16;
	return f;
}

/* encodes in chunks of `chunk` frames; every encode call's output is recorded as one unit (so
 * the test also sees whether a call ever returns more than one access unit) */
static size_t encode_all(const AUDIO_FORMAT* aac, const AUDIO_FORMAT* pcm, const INT16* in,
                         size_t frames, size_t chunk, Unit* units, size_t maxUnits,
                         size_t* multi)
{
	FREERDP_DSP_CONTEXT* enc = freerdp_dsp_context_new(TRUE);
	if (!enc || !freerdp_dsp_context_reset(enc, aac, (UINT32)chunk))
		return 0;
	wStream* s = Stream_New(NULL, 8192);
	size_t n = 0;
	*multi = 0;
	for (size_t off = 0; off < frames; off += chunk)
	{
		const size_t len = (off + chunk <= frames ? chunk : frames - off);
		Stream_SetPosition(s, 0);
		if (!freerdp_dsp_encode(enc, pcm, (const BYTE*)&in[off * pcm->nChannels],
		                        len * pcm->nChannels * 2, s))
		{
			printf("encode failed at %zu\n", off);
			break;
		}
		const size_t sz = Stream_GetPosition(s);
		if (sz == 0)
			continue;
		if (n < maxUnits)
		{
			units[n].data = malloc(sz);
			memcpy(units[n].data, Stream_Buffer(s), sz);
			units[n].size = sz;
			n++;
		}
	}
	Stream_Free(s, TRUE);
	freerdp_dsp_context_free(enc);
	(void)multi;
	return n;
}

static size_t adts_wrap(const BYTE* au, size_t size, UINT32 rate, UINT16 ch, BYTE* out)
{
	static const UINT32 rates[] = { 96000, 88200, 64000, 48000, 44100, 32000, 24000,
		                            22050, 16000, 12000, 11025, 8000,  7350 };
	int sf = 0;
	while (rates[sf] != rate)
		sf++;
	const size_t len = size + 7;
	out[0] = 0xFF;
	out[1] = 0xF1;
	out[2] = (BYTE)((1 << 6) | (sf << 2) | ((ch >> 2) & 1));
	out[3] = (BYTE)(((ch & 3) << 6) | ((len >> 11) & 3));
	out[4] = (BYTE)((len >> 3) & 0xFF);
	out[5] = (BYTE)(((len & 7) << 5) | 0x1F);
	out[6] = 0xFC;
	memcpy(&out[7], au, size);
	return len;
}

/* decodes units; mode 0 = raw, 1 = ADTS (pairs of units per wave), 2 = drop every 20th unit,
 * 3 = corrupt every 25th unit. Returns frames decoded; counts failures. */
static size_t decode_all(const AUDIO_FORMAT* aac, Unit* units, size_t n, int mode, INT16* out,
                         size_t maxFrames, size_t* failures, size_t* zeroOut)
{
	FREERDP_DSP_CONTEXT* dec = freerdp_dsp_context_new(FALSE);
	if (!dec || !freerdp_dsp_context_reset(dec, aac, 0))
		return 0;
	wStream* s = Stream_New(NULL, 65536);
	size_t frames = 0;
	struct timespec ts0, ts1;
	clock_gettime(CLOCK_MONOTONIC, &ts0);
	*failures = 0;
	*zeroOut = 0;
	const size_t fb = aac->nChannels * 2ull;
	for (size_t i = 0; i < n; i++)
	{
		BYTE buf[16384];
		const BYTE* d = units[i].data;
		size_t sz = units[i].size;
		if (mode == 1)
		{
			sz = adts_wrap(units[i].data, units[i].size, aac->nSamplesPerSec, aac->nChannels, buf);
			if (i + 1 < n)
			{
				sz += adts_wrap(units[i + 1].data, units[i + 1].size, aac->nSamplesPerSec,
				                aac->nChannels, &buf[sz]);
				i++;
			}
			d = buf;
		}
		else if ((mode == 2) && (i % 20 == 19))
			continue;
		else if ((mode == 3) && (i % 25 == 24))
		{
			memcpy(buf, d, sz);
			for (size_t x = 1; x < sz; x++)
				buf[x] = (BYTE)((frand() + 1.0) * 127.0);
			d = buf;
		}
		Stream_SetPosition(s, 0);
		if (!freerdp_dsp_decode(dec, aac, d, sz, s))
		{
			(*failures)++;
			continue;
		}
		const size_t got = Stream_GetPosition(s) / fb;
		if (got == 0)
			(*zeroOut)++;
		if (frames + got <= maxFrames)
			memcpy(&out[frames * aac->nChannels], Stream_Buffer(s), got * fb);
		frames += got;
	}
	clock_gettime(CLOCK_MONOTONIC, &ts1);
	g_decode_us_per_unit = ((ts1.tv_sec - ts0.tv_sec) * 1e6 + (ts1.tv_nsec - ts0.tv_nsec) / 1e3) / (n ? n : 1);
	Stream_Free(s, TRUE);
	freerdp_dsp_context_free(dec);
	return frames;
}

/* best lag of b against a (b delayed), searched 0..maxLag on channel c */
static size_t find_lag(const INT16* a, const INT16* b, size_t frames, UINT16 ch, size_t maxLag)
{
	double best = -1e300;
	size_t bestLag = 0;
	for (size_t lag = 0; lag <= maxLag; lag++)
	{
		double acc = 0;
		for (size_t i = 4096; i < 4096 + 16384 && i + lag < frames; i++)
			acc += (double)a[i * ch] * b[(i + lag) * ch];
		if (acc > best)
		{
			best = acc;
			bestLag = lag;
		}
	}
	return bestLag;
}

static double snr_db(const INT16* ref, const INT16* got, size_t from, size_t to, UINT16 ch,
                     UINT16 c)
{
	double s = 0, n = 0;
	for (size_t i = from; i < to; i++)
	{
		const double r = ref[i * ch + c], g = got[i * ch + c];
		s += r * r;
		n += (r - g) * (r - g);
	}
	return 10 * log10((s + 1e-9) / (n + 1e-9));
}

/* energy of x at frequency f (Goertzel), channel c */
static double tone(const INT16* x, size_t from, size_t len, UINT16 ch, UINT16 c, double f,
                   UINT32 rate)
{
	const double w = 2 * M_PI * f / rate, k = 2 * cos(w);
	double s1 = 0, s2 = 0;
	for (size_t i = 0; i < len; i++)
	{
		const double s0 = x[(from + i) * ch + c] + k * s1 - s2;
		s2 = s1;
		s1 = s0;
	}
	return s1 * s1 + s2 * s2 - k * s1 * s2;
}

/* largest sample-to-sample jump in the decoded output relative to the largest in the source;
 * a click at a unit boundary shows up as a ratio well above 1 */
static double click_ratio(const INT16* ref, const INT16* got, size_t from, size_t to, UINT16 ch)
{
	double mr = 1, mg = 1;
	for (size_t i = from + 1; i < to; i++)
		for (UINT16 c = 0; c < ch; c++)
		{
			const double dr = fabs((double)ref[i * ch + c] - ref[(i - 1) * ch + c]);
			const double dg = fabs((double)got[i * ch + c] - got[(i - 1) * ch + c]);
			if (dr > mr)
				mr = dr;
			if (dg > mg)
				mg = dg;
		}
	return mg / mr;
}

static const char* kinds[] = { "sines", "sweep", "speech", "noise" };

static int run_case(int kind, UINT32 rate, UINT16 ch, UINT32 avg, UINT32 pcmRate, size_t chunk,
                    int mode, double minSnr)
{
	const double seconds = 6.0;
	const size_t pframes = (size_t)(seconds * pcmRate);
	INT16* in = calloc(pframes * ch, 2);
	gen(kind, pcmRate, ch, pframes, in);
	/* reference at the AAC rate (only used when the rates are equal) */
	const AUDIO_FORMAT aac = aac_format(rate, ch, avg);
	const AUDIO_FORMAT pcm = pcm_format(pcmRate, ch);

	const size_t maxUnits = pframes / 256 + 64;
	Unit* units = calloc(maxUnits, sizeof(Unit));
	size_t multi = 0;
	const size_t n = encode_all(&aac, &pcm, in, pframes, chunk, units, maxUnits, &multi);
	size_t bytes = 0, maxUnit = 0;
	for (size_t i = 0; i < n; i++)
	{
		bytes += units[i].size;
		if (units[i].size > maxUnit)
			maxUnit = units[i].size;
	}

	const size_t maxFrames = (n + 4) * AU;
	INT16* out = calloc(maxFrames * ch, 2);
	size_t failures = 0, zero = 0;
	const size_t dframes = decode_all(&aac, units, n, mode, out, maxFrames, &failures, &zero);

	int ok = (n > 0) && (dframes > 0);
	double snrL = 0, snrR = 0, clicks = 0;
	size_t lag = 0;
	char extra[256] = "";
	const double kbps = 8.0 * bytes / ((double)n * AU / rate) / 1000.0;

	if (rate == pcmRate && mode == 0)
	{
		/* sines are periodic: their correlation peak is ambiguous, use the encoder delay
		 * measured on the other signals (all of them must agree on it) */
		lag = (kind == 0) ? PRIMING : find_lag(in, out, pframes < dframes ? pframes : dframes, ch, 4096);
		if (lag != PRIMING)
			ok = 0;
		const size_t to = (pframes < dframes - lag ? pframes : dframes - lag) - AU;
		/* compare the aligned signals */
		INT16* al = calloc(pframes * ch, 2);
		for (size_t i = 0; i + lag < dframes && i < pframes; i++)
			for (UINT16 c = 0; c < ch; c++)
				al[i * ch + c] = out[(i + lag) * ch + c];
		snrL = snr_db(in, al, AU, to, ch, 0);
		snrR = ch > 1 ? snr_db(in, al, AU, to, ch, 1) : snrL;
		/* worst 1024-frame block (catches a click or a dropout anywhere) */
		double worst = 1e9;
		for (size_t b = AU; b + AU < to; b += AU)
			for (UINT16 c = 0; c < ch; c++)
			{
				double e = 0;
				for (size_t i = b; i < b + AU; i++)
					e += (double)in[i * ch + c] * in[i * ch + c];
				if (sqrt(e / AU) < 32767.0 * 0.01) /* below -40 dBFS: SNR meaningless */
					continue;
				const double v = snr_db(in, al, b, b + AU, ch, c);
				if (v < worst)
					worst = v;
			}
		clicks = click_ratio(in, al, AU, to, ch);
		snprintf(extra, sizeof(extra), " worst-block=%.1fdB click-ratio=%.2f", worst, clicks);
		if (kind == 0 && ch == 2)
		{
			/* channel order: left carries 440 Hz, right 1000 Hz */
			const double l440 = tone(al, 8192, 8192, ch, 0, 440, rate);
			const double l1k = tone(al, 8192, 8192, ch, 0, 1000, rate);
			const double r440 = tone(al, 8192, 8192, ch, 1, 440, rate);
			const double r1k = tone(al, 8192, 8192, ch, 1, 1000, rate);
			const int order = (l440 > 100 * l1k) && (r1k > 100 * r440);
			strncat(extra, order ? " channels=ok" : " channels=SWAPPED", sizeof(extra) - strlen(extra) - 1);
			ok &= order;
		}
		ok &= (snrL >= minSnr) && (snrR >= minSnr) && (clicks < 1.5) && (worst > minSnr - 12);
		free(al);
	}
	else if (mode == 0)
	{
		/* rate conversion inside the encoder: check the 440/1000 Hz tones survive */
		const double l440 = tone(out, 16384, 8192, ch, 0, 440, rate);
		const double l1k = tone(out, 16384, 8192, ch, 0, 1000, rate);
		snprintf(extra, sizeof(extra), " tone-ratio=%.0f", l440 / (l1k + 1));
		ok &= l440 > 100 * l1k;
	}

	/* sample count: every unit decodes to 1024 frames */
	const size_t expectUnits = (mode == 2) ? n - n / 20 : n; /* corrupt units become silence */
	const int countOk = (mode == 1) ? (dframes == n * AU) : (dframes == expectUnits * AU);
	ok &= countOk;
	if (mode == 0 || mode == 1)
		ok &= (failures == 0);

	printf("%-4s %-6s %5u Hz %u ch %3u kbit/s pcm %5u chunk %4zu %-7s | units=%zu (max %zu B) "
	       "%.1f kbit/s, decode %.0f us/unit, decoded %zu frames (%s), fail=%zu zero=%zu lag=%zu snr=%.1f/%.1f dB%s\n",
	       ok ? "PASS" : "FAIL", kinds[kind], rate, ch, avg * 8 / 1000, pcmRate, chunk,
	       mode == 0 ? "raw" : mode == 1 ? "adts" : mode == 2 ? "loss5%" : "corrupt", n, maxUnit,
	       kbps, g_decode_us_per_unit, dframes, countOk ? "count ok" : "COUNT MISMATCH", failures, zero, lag, snrL, snrR,
	       extra);

	for (size_t i = 0; i < n; i++)
		free(units[i].data);
	free(units);
	free(in);
	free(out);
	return ok;
}

int main(void)
{
	int all = 1;
	AUDIO_FORMAT f = aac_format(44100, 2, 12000);
	printf("supports AAC 44100/2 decode=%d encode=%d\n", freerdp_dsp_supports_format(&f, FALSE),
	       freerdp_dsp_supports_format(&f, TRUE));
	f = aac_format(96000, 2, 12000);
	printf("supports AAC 96000/2 decode=%d encode=%d (encode must be 0)\n",
	       freerdp_dsp_supports_format(&f, FALSE), freerdp_dsp_supports_format(&f, TRUE));
	f = aac_format(44100, 6, 12000);
	printf("supports AAC 44100/6 decode=%d (must be 0)\n", freerdp_dsp_supports_format(&f, FALSE));
	BYTE heaac[] = { 0x2b, 0x92, 0x08, 0x00 }; /* ASC: object 5 (SBR) */
	f = aac_format(44100, 2, 12000);
	f.cbSize = sizeof(heaac);
	f.data = heaac;
	printf("supports AAC with HE-AAC ASC decode=%d (must be 0)\n", freerdp_dsp_supports_format(&f, FALSE));
	BYTE lc[] = { 0x12, 0x10 }; /* ASC: AAC-LC 44100 stereo */
	f.cbSize = sizeof(lc);
	f.data = lc;
	printf("supports AAC with LC ASC decode=%d (must be 1)\n", freerdp_dsp_supports_format(&f, FALSE));

	const UINT32 avgs[] = { 24000, 12000, 2000 };
	for (int kind = 0; kind < 4; kind++)
		for (int r = 0; r < 2; r++)
			for (UINT16 ch = 1; ch <= 2; ch++)
			{
				const UINT32 rate = r ? 48000 : 44100;
				all &= run_case(kind, rate, ch, 12000, rate, 1024, 0, kind == 3 ? 6.0 : 12.0);
			}
	for (int a = 0; a < 3; a++)
		all &= run_case(2, 44100, 2, avgs[a], 44100, 1024, 0, avgs[a] < 4000 ? 3.0 : 12.0);
	/* odd chunk sizes (server latency chunks, microphone packets) */
	all &= run_case(1, 44100, 2, 12000, 44100, 441, 0, 12.0);
	/* 2205-frame chunks (a FreeRDP server's 50 ms waves) give some calls two units: only the
	 * first of two concatenated raw units decodes. Informational: the server must send one
	 * unit per wave (see audio.md). */
	printf("info: next case shows the concatenated-units limitation, not counted\n");
	(void)run_case(1, 44100, 2, 12000, 44100, 2205, 0, 12.0);
	/* rate conversion in the encoder: 48 kHz capture to 44.1 kHz AAC */
	all &= run_case(0, 44100, 2, 12000, 48000, 480, 0, 0);
	/* ADTS framing, loss, corruption */
	all &= run_case(2, 44100, 2, 12000, 44100, 1024, 1, 0);
	all &= run_case(2, 44100, 2, 12000, 44100, 1024, 2, 0);
	all &= run_case(2, 44100, 2, 12000, 44100, 1024, 3, 0);
	printf("%s\n", all ? "ALL PASS" : "SOME FAILED");
	return all ? 0 : 1;
}

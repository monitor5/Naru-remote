/*
 * Codec slots of the statistics: RDPGFX codec IDs and legacy paths -> slot -> HUD name (pure).
 * Split out of naru_stats.c (docs/refactor/architecture.md 4.3).
 */
#include "naru_stats_internal.h"

int naru_stats_gfx_slot(UINT32 codecId)
{
	return codecId <= SLOT_GFX_LAST ? (int)codecId : SLOT_OTHER;
}

const char* naru_stats_slot_name(int slot, uint32_t caps_version)
{
	switch (slot)
	{
		case 0x00:
			return "Uncompressed";
		case 0x01: /* FreeRDP extension: AV1 or AV2 depending on the confirmed caps */
			return caps_version == 0x00020000u ? "AV2" : "AV1";
		case 0x03:
			return "RemoteFX";
		case 0x08:
			return "ClearCodec";
		case 0x09:
			return "Progressive";
		case 0x0A:
			return "Planar";
		case 0x0B:
			return "H.264 AVC420";
		case 0x0C:
			return "Alpha";
		case 0x0D:
			return "Progressive v2";
		case 0x0E:
			return "H.264 AVC444";
		case 0x0F:
			return "H.264 AVC444v2";
		case 0x10:
			return "HEVC 4:2:0";
		case 0x12: /* RDPGFX_CODECID_HEVC444 (was 0x11 here: HEVC 4:4:4 showed as "Other") */
			return "HEVC 4:4:4";
		case SLOT_LEGACY_BITMAP:
			return "Bitmap (legacy)";
		case SLOT_LEGACY_RFX:
			return "RemoteFX (legacy)";
		case SLOT_LEGACY_NSC:
			return "NSCodec (legacy)";
		case SLOT_LEGACY_NONE:
			return "Uncompressed (legacy)";
		default:
			return "Other";
	}
}

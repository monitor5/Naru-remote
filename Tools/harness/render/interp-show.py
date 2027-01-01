import json,sys
for f in sys.argv[1:]:
    for l in open(f):
        if not l.startswith("RESULT"): print(l.strip()); continue
        d=json.loads(l[7:])
        if d.get("mode")=="cycles": print(d); continue
        print(d["label"], "t=%.0f" % d.get("t_start_s",0), "hz",int(d["hz"]),"src %.1f pres %.1f"%(d["source_fps"],d["presented_fps"]), "1ref %.0f%%"%d["intervals_one_refresh_pct"], "hist[",d.get("interval_hist_refreshes"),"] lat %.1f/%.1f"%(d["latency_p50"],d["latency_p95"]), "gen",d.get("generated_shown"),"/",d.get("interp_generated"),"ontime %.0f"%d.get("generated_on_time_pct",0), "T/M",d.get("interp_translated_pairs"),d.get("interp_model_pairs"),"mot",d.get("interp_last_motion"),"skips[",d.get("interp_skips"),"] real[",d.get("real_offset_hist_refreshes"),"] proc %.1f"%d.get("interp_proc_ms",0),"delay %.0f"%d.get("interp_delay_ms",0),"cpu %.0f"%d["cpu_pct"], *( ["EXACT real",d["exact_real_checked"],d["exact_real_mismatch_px"],"gen",d["exact_gen_checked"],"transl",d.get("exact_gen_translated"),"outside",d["exact_gen_outside_dirty_mismatch_px"],"staticIn",d["exact_gen_static_inside_px"],"differ",d["exact_gen_static_inside_differ_px"],"covered",d.get("exact_gen_static_covered_px"),"UNEXPLAINED",d.get("exact_gen_static_unexplained_px"),"noncopy",d.get("exact_gen_translated_noncopy_px")] if "exact_real_checked" in d else []))

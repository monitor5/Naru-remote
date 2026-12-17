import json,sys
keys=sys.argv[2].split(',') if len(sys.argv)>2 else None
for l in open(sys.argv[1]):
    if not l.startswith('RESULT'): print(l.strip()); continue
    d=json.loads(l[7:])
    print({k:(round(v,1) if isinstance(v,float) else v) for k,v in d.items() if (keys is None or k in keys or k=='label') and k not in ('layer_colorspace',)})

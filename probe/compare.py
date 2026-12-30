import json,sys
region=sys.argv[1]
rows={}
for name in ('ours','ours-nominatim','photon','nominatim'):
    try: rows[name]=json.load(open(f'{name}.json'))
    except OSError as e: print('MISSING',name,e)
for name,r in rows.items():
    a=r['all']; m=r['milliseconds']; d=r['first_answer_metres']
    print(f"SCORE {region} {name:15} n {a['queries']} top1 {a['top1']:.3f} top3 {a['top3']:.3f} mrr {a['mrr']:.3f} empty {a['empty']} refused {a['refused']} | ms p50 {m['p50']:.2f} p95 {m['p95']:.2f} p99 {m['p99']:.2f} | first m p50 {d['p50']:.0f} p95 {d['p95']:.0f}")
    print(f"KINDS {region} {name:15} "+' '.join(f"{k} {v['top1']:.2f}/{v['top3']:.2f}" for k,v in r['kinds'].items()))
def missed(name):
    try: return {json.loads(l)['q']:json.loads(l) for l in open(f'{name}.misses.jsonl')}
    except OSError: return {}
ours,photon,nominatim=missed('ours'),missed('photon'),missed('nominatim')
def show(tag,qs,n):
    seen={}
    for q in qs:
        m=ours[q]; k=m['kind']; seen[k]=seen.get(k,0)+1
        if seen[k]<=n: print(tag,region,k,'|',q,'| rank',m.get('rank','-'),'|',' ; '.join(f"{f['label'].strip()} {f['metres']:.0f}m" for f in m['first']))
    print(tag,region,'total',seen)
if photon and nominatim:
    show('LOST',[q for q in ours if q not in photon or q not in nominatim],14)
    show('ALLMISS',[q for q in ours if q in photon and q in nominatim],5)
else: show('LOST',list(ours),20)

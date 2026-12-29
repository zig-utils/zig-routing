import json,sys,urllib.request,collections,statistics
corpus=sys.argv[1]
def post(port,path,b):
    r=urllib.request.Request(f'http://127.0.0.1:{port}{path}',data=json.dumps(b).encode())
    try: return json.load(urllib.request.urlopen(r,timeout=60))
    except urllib.error.HTTPError as e: return {}
qs=[json.loads(l.split('\t',1)[1]) for l in open(corpus) if '\t' in l]
bad=collections.defaultdict(collections.Counter); n=collections.Counter(); deltas=[]
for q in qs[:300]:
    q={**q,'directions_type':'none'}
    r=post(8003,'/route',q)
    if 'trip' not in r: continue
    for leg in r['trip']['legs']:
        b={'encoded_polyline':leg['shape'],'shape_match':'edge_walk','costing':q['costing']}
        if 'costing_options' in q: b['costing_options']=q['costing_options']
        c=[post(p,'/trace_route',{**b,'directions_type':'none'}) for p in (8003,8004)]
        if all('trip' in x for x in c): deltas.append(tuple(x['trip']['summary'][k] for x in c for k in ('cost','time')))
        a=[post(p,'/trace_attributes',b).get('edges') for p in (8003,8004)]
        if not a[0] or not a[1]: n['nowalk']+=1; continue
        if [e.get('way_id') for e in a[0]]!=[e.get('way_id') for e in a[1]]: n['cut differently']+=1; continue
        n['same']+=1
        for x,y in zip(*a):
            n['edges']+=1
            for s,(u,v) in (('edge',(x,y)),('node',(x.get('end_node') or {},y.get('end_node') or {}))):
                for k in set(u)|set(v):
                    if k in ('end_node','id','begin_shape_index','end_shape_index','source_percent_along','target_percent_along','elapsed_time','intersecting_edges','names','sign'): continue
                    if u.get(k)!=v.get(k): bad[s+'.'+k][(str(u.get(k)),str(v.get(k)))]+=1
print('ATTR',corpus,dict(n))
if deltas: print('ATTR cost ratio of the same walk',[round(statistics.quantiles([d[2]/d[0] for d in deltas if d[0]],n=10)[i],4) for i in (0,4,8)],'time',[round(statistics.quantiles([d[3]/d[1] for d in deltas if d[1]],n=10)[i],4) for i in (0,4,8)])
for k,c in sorted(bad.items(),key=lambda x:-sum(x[1].values())): print('ATTR  ',k,sum(c.values()),c.most_common(12))

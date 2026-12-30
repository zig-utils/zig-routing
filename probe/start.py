import json,urllib.request
def ask(p,path,b):
    try: return json.load(urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=json.dumps(b).encode()),timeout=60))
    except urllib.error.HTTPError as e: return {'error':e.read().decode()[:300]}
O={'lat':52.060345,'lon':5.084778}
for p in (8003,8002):
    r=ask(p,'/locate',{'locations':[O],'costing':'auto','verbose':True})
    for e in (r[0].get('edges') or []) if isinstance(r,list) else [r]:
        if 'error' in e: print('START',p,e); continue
        x=e['edge']; print('START',p,'locate',e['edge_id']['value'],'pct',e['percent_along'],'dist',e['distance'],'reach',e['outbound_reach'],e['inbound_reach'],'side',e['side_of_street'],x['use'],x['classification']['classification'],x['forward'],e['edge_info']['way_id'],e['edge_info'].get('names'),x.get('geo_attributes',{}).get('length') or x.get('length'))
E={}
for p in (8003,8002):
    r=ask(p,'/expansion',{'action':'isochrone','locations':[O],'costing':'auto','contours':[{'time':5}],'expansion_properties':['duration','distance','cost','edge_id','pred_edge_id','edge_status']})
    if 'error' in r: print('START',p,r); continue
    f=[x['properties']|{'g':x['geometry']['coordinates']} for x in r['features']]; print('START',p,'edges',len(f),list(f[0])[:9])
    E[p]=f
    for x in f[:40]: print('START',p,{k:v for k,v in x.items() if k!='g'},x['g'][0],x['g'][-1])
if len(E)==2:
    def best(f):
        b={}
        for x in f:
            if x.get('edge_status')!='s': continue
            k=x['edge_id']; b[k]=min(b.get(k,(1e9,)),(x['duration'],x['cost'],x.get('pred_edge_id'),x['g'][0],x['g'][-1]))
        return b
    a,v=best(E[8003]),best(E[8002]); both=[k for k in a if k in v]
    print('START both',len(both),'only ours',len(a.keys()-v.keys()),'only theirs',len(v.keys()-a.keys()))
    d=sorted((k for k in both if abs(a[k][0]-v[k][0])>5),key=lambda k:min(a[k][0],v[k][0]))
    print('START differ',len(d))
    for k in d[:15]: print('START',k,'ours',a[k],'theirs',v[k])
    for k in sorted(a.keys()-v.keys(),key=lambda k:a[k][0])[:12]: print('START only ours',k,a[k])

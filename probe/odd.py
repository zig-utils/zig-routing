import json,urllib.request,collections
P=(47.155448,9.546647)
def ask(p,path,b):
    try:
        with urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=json.dumps(b).encode()),timeout=120) as r: return json.loads(r.read())
    except urllib.error.HTTPError as e: return {'error':e.read().decode()[:200]}
here={'lat':P[0],'lon':P[1]}
for p in (8004,8001,8003,8002):
    a=ask(p,'/locate',{'locations':[here],'costing':'auto','verbose':True})[0]
    print('ODD',p,[(e['edge_info']['way_id'],round(e['percent_along'],3),round(e['distance'],1),e.get('inbound_reach'),e.get('outbound_reach'),e['edge']['classification']['classification'],round(e['edge']['geo_attributes']['length'])) for e in a['edges']])
    b={'locations':[here],'costing':'auto','contours':[{'time':20}],'polygons':True,'generalize':0}
    g=ask(p,'/isochrone',b)['features'][0]['geometry']; rs=[r for q in (g['coordinates'] if g['type']=='MultiPolygon' else [g['coordinates']]) for r in q]
    xs=[x for r in rs for x,_ in r]; ys=[y for r in rs for _,y in r]
    print('ODD',p,g['type'],len(rs),'rings, bounds',*(round(v,3) for v in (min(ys),max(ys),min(xs),max(xs))))
pts=[{'lat':47.04+i*0.0125,'lon':9.46+j*0.0125} for i in range(20) for j in range(16)]
T={}
for p in (8004,8001,8003,8002):
    T[p]=[]
    for k in range(0,len(pts),40):
        a=ask(p,'/sources_to_targets',{'sources':[here],'targets':pts[k:k+40],'costing':'auto'})
        T[p]+=[c.get('time') for c in a['sources_to_targets'][0]] if 'sources_to_targets' in a else [None]*len(pts[k:k+40])
print('ODD answered',{p:sum(t is not None for t in v) for p,v in T.items()})
rows=[(abs((a or 0)-(b or 0)),i,a,b) for i,(a,b) in enumerate(zip(T[8004],T[8001]))]
rows.sort(reverse=True)
print('ODD differ by more than 30 s',sum(r[0]>30 for r in rows))
for d,i,a,b in rows[:14]: print('ODD point',round(pts[i]['lat'],4),round(pts[i]['lon'],4),'ours',a,'Valhalla',b,'same graph',T[8003][i],T[8002][i])
for d,i,a,b in rows[:3]:
    for p in (8004,8001):
        r=ask(p,'/route',{'locations':[here,pts[i]],'costing':'auto'})
        if 'trip' not in r: print('ODD',p,r); continue
        print('ODD route',p,r['trip']['summary']['time'],r['trip']['summary']['cost'],[(m['instruction'][:50],round(m['length'],2),round(m['time'])) for m in r['trip']['legs'][0]['maneuvers']][:14])

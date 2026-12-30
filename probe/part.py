import json,sys,urllib.request
W={'utrecht':[('auto',5,52.083938,5.028044),('auto',5,52.087587,5.142002),('auto',10,52.128311,5.073505),('auto',10,52.103342,5.054155),('auto',10,52.133285,5.065932),('pedestrian',40,52.073333,5.025138)],'liechtenstein':[('auto',20,47.155448,9.546647)]}[sys.argv[1]]
def ask(p,path,b):
    try: return json.load(urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=json.dumps(b).encode()),timeout=120))
    except urllib.error.HTTPError as e: return {'error':e.read().decode()[:300]}
def way(p,m,c):
    x,y=c[len(c)//2] if len(c)>2 else [(c[0][i]+c[-1][i])/2 for i in (0,1)]
    r=ask(p,'/locate',{'locations':[{'lat':y,'lon':x}],'costing':m,'verbose':True})
    out=[]
    for e in (r[0].get('edges') or []) if isinstance(r,list) else []:
        i=e.get('edge_info',{}); g=e.get('edge',{})
        out.append((i.get('way_id'),(i.get('names') or [''])[0],g.get('speeds',{}).get('default') if isinstance(g.get('speeds'),dict) else g.get('speed'),e.get('edge',{}).get('classification',{}) and g['classification'].get('classification'),e.get('percent_along'),e.get('distance')))
    return out[:3]
for m,t,lat,lon in W:
    b={'action':'isochrone','locations':[{'lat':lat,'lon':lon}],'costing':m,'contours':[{'time':t}],'expansion_properties':['duration','cost','edge_id','pred_edge_id','edge_status']}
    E=[]
    for p in (8004,8002):
        e={}; ids={}
        for f in ask(p,'/expansion',b).get('features',[]):
            q=f['properties']
            if q['edge_status']!='s': continue
            c=f['geometry']['coordinates']; k=json.dumps([[round(x,5) for x in z] for z in (c[0],c[-1])])+str(len(c)); ids[q['edge_id']]=k
            if k not in e or q['duration']<e[k][0]: e[k]=(q['duration'],q['cost'],q['pred_edge_id'],c)
        E.append((e,ids))
    (a,ia),(v,iv)=E
    d=[(min(a[k][0],v[k][0]),a[k][0],v[k][0],a[k][1],v[k][1],k) for k in a if k in v and abs(a[k][0]-v[k][0])>5]
    print('PART',m,t,lat,lon,'ours',len(a),'theirs',len(v),'differ',len(d),'only ours',len(a.keys()-v.keys()),'only theirs',len(v.keys()-a.keys()))
    shown=0
    for lo,ta,tv,ca,cv,k in sorted(d):
        pa=ia.get(a[k][2]); pv=iv.get(v[k][2])
        # Only where the way before is alike does a difference begin.
        fresh=pa==pv and pa in a and pa in v and abs(a[pa][0]-v[pa][0])<=5
        other=pa!=pv
        if not(fresh or other): continue
        shown+=1
        if shown>6: break
        c=a[k][3]
        print('PART  ','same before' if fresh else 'other way in','ours',ta,'theirs',tv,'cost',ca,cv,c[0],c[-1],'ways ours',way(8004,m,c),'theirs',way(8002,m,c))
        for n,(z,pp) in (('ours',(a,pa)),('theirs',(v,pv))):
            if pp in z: q=z[pp]; print('PART      before',n,q[0],q[1],q[3][0],q[3][-1],way(8004 if n=='ours' else 8002,m,q[3])[:2],'other engine has it' if pp in (v if n=='ours' else a) else 'NOT IN OTHER')
    miss=sorted((v[k][0],k) for k in v.keys()-a.keys() if v[k][0]<=t*60)
    for s,k in miss[:5]: print('PART   only theirs',s,v[k][3][0],v[k][3][-1],way(8002,m,v[k][3])[:2],'ours there',way(8004,m,v[k][3])[:2])

# iso.py <port> <corpus with places>: gate F, areas and arrival times against Valhalla
import json,sys,time,random,urllib.request,statistics as st
port=sys.argv[1]; THEIRS=int(sys.argv[3]) if len(sys.argv)>3 else 8002; R=random.Random(7)
places=[]
for line in open(sys.argv[2]):
    b=json.loads(line.split('\t')[1]); places+=b.get('sources',[])+b.get('targets',[])
R.shuffle(places)
def ask(p,path,b):
    t=time.perf_counter()
    try:
        with urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=json.dumps(b).encode()),timeout=120) as r: raw=r.read()
    except urllib.error.HTTPError as e: return None,time.perf_counter()-t
    t=time.perf_counter()-t
    return json.loads(raw),t
def rings(f):
    g=f['geometry']; c=g['coordinates']
    return [r for p in (c if g['type']=='MultiPolygon' else [c]) for r in p]
def rows(rs,ys):
    out=[]
    for y in ys:
        xs=[]
        for r in rs:
            for (x1,y1),(x2,y2) in zip(r,r[1:]):
                if (y1>y)!=(y2>y): xs.append(x1+(y-y1)*(x2-x1)/(y2-y1))
        xs.sort(); out.append(list(zip(xs[::2],xs[1::2])))
    return out
def length(a): return sum(q-p for p,q in a)
def both(a,b):
    s=0
    for p,q in a:
        for u,v in b: s+=max(0,min(q,v)-max(p,u))
    return s
def iou(a,b):
    ys=[y for r in a+b for _,y in r]; lo,hi=min(ys),max(ys); n=1500
    grid=[lo+(hi-lo)*(i+.5)/n for i in range(n)]
    A,B=rows(a,grid),rows(b,grid); i=sum(both(p,q) for p,q in zip(A,B)); u=sum(map(length,A))+sum(map(length,B))-i
    return i/u if u else 1
modes={'auto':[5,10,20,30],'bicycle':[10,20,30],'pedestrian':[10,20,40]}
for m,times in modes.items():
    for t in times:
        I=[];mine=[];their=[];bad=0;low=[]
        for k in range(20):
            place=places[(k*37+t)%len(places)]
            b={'locations':[{'lat':place['lat'],'lon':place['lon']}],'costing':m,'contours':[{'time':t}],'polygons':True,'generalize':0}
            ask(port,'/isochrone',b) if k==0 else None
            a,ta=ask(port,'/isochrone',b); v,tv=ask(THEIRS,'/isochrone',b)
            if (a is None)!=(v is None): bad+=1; print('STATUS DIFFERS',m,t,b['locations']); continue
            if a is None: continue
            mine.append(ta*1e3); their.append(tv*1e3)
            A=rings(a['features'][0]); V=rings(v['features'][0])
            x=iou(A,V); I.append(x)
            if x<.97: low.append((round(x,3),place['lat'],place['lon']))
        q=lambda s,p: sorted(s)[min(len(s)-1,int(p*len(s)))]
        print(f'ISO {port} {m} {t} min n={len(I)} IoU min {min(I):.4f} median {st.median(I):.4f} below 0.97: {len(low)} {low[:4]} | ms ours p50 {q(mine,.5):.1f} p95 {q(mine,.95):.1f} theirs p50 {q(their,.5):.1f} p95 {q(their,.95):.1f} | {sum(their)/sum(mine):.1f}x',flush=True)
# When every street is reached, from the expansion of the same search.
for m,t in (('auto',10),('bicycle',20),('pedestrian',20)):
    total=ok=only_a=only_v=0; worst=[]
    for k in range(6):
        place=places[(k*53+t)%len(places)]
        b={'action':'isochrone','locations':[{'lat':place['lat'],'lon':place['lon']}],'costing':m,'contours':[{'time':t}],'expansion_properties':['duration','edge_status'],'dedupe':False}
        got=[]
        for p in (port,THEIRS):
            d,_=ask(p,'/expansion',b); e={}
            for f in (d or {}).get('features',[]):
                pr=f['properties']
                if pr.get('edge_status')!='s': continue
                key=json.dumps([[round(x,5) for x in c] for c in f['geometry']['coordinates']]); e[key]=min(e.get(key,1e9),pr['duration'])
            got.append(e)
        a,v=got; limit=t*60
        a={k:x for k,x in a.items() if x<=limit}; v={k:x for k,x in v.items() if x<=limit}
        for k2,x in v.items():
            if k2 not in a: only_v+=1; continue
            total+=1; d=abs(a[k2]-x)
            if d<=5 or d<=.01*x: ok+=1
            else: worst.append((round(d,1),x,a[k2]))
        only_a+=sum(1 for k2 in a if k2 not in v)
    worst.sort(reverse=True)
    print(f'REACH {port} {m} {t} min edges {total} within {ok} = {100*ok/max(total,1):.2f}% only ours {only_a} only theirs {only_v} worst {worst[:5]} ours later {sum(1 for w in worst if w[2]>w[1])}',flush=True)

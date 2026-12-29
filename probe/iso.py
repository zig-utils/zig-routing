# iso.py <port> <corpus with places>: gate F, areas and arrival times against Valhalla
import json,sys,time,random,urllib.request,statistics as st
port=sys.argv[1]; R=random.Random(7)
places=[]; H=[]
for line in open(sys.argv[2]):
    b=json.loads(line.split('\t')[1]); places+=b.get('sources',[])+b.get('targets',[])
R.shuffle(places)
def ask(p,path,b):
    t=time.perf_counter()
    try:
        with urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=json.dumps(b).encode()),timeout=120) as r: raw=r.read(); H.append((r.headers.get('Server-Timing'),len(raw))) if str(p)==port else None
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
            H.clear() if k==0 else None
            a,ta=ask(port,'/isochrone',b); v,tv=ask(8002,'/isochrone',b)
            if (a is None)!=(v is None): bad+=1; print('STATUS DIFFERS',m,t,b['locations']); continue
            if a is None: continue
            mine.append(ta*1e3); their.append(tv*1e3)
            A=rings(a['features'][0]); V=rings(v['features'][0])
            x=iou(A,V); I.append(x)
            if x<.97: low.append((round(x,3),place['lat'],place['lon']))
        ph={}
        for h,_ in H:
            for part in (h or '').split(', '):
                if ';dur=' in part: n,d=part.split(';dur='); ph.setdefault(n,[]).append(float(d))
        print('PHASES',port,m,t,{n:(round(st.median(v),2),round(max(v),2)) for n,v in ph.items()},'bytes',int(st.median(x for _,x in H)))
        q=lambda s,p: sorted(s)[min(len(s)-1,int(p*len(s)))]
        print(f'ISO {port} {m} {t} min n={len(I)} IoU min {min(I):.4f} median {st.median(I):.4f} below 0.97: {len(low)} {low[:4]} | ms ours p50 {q(mine,.5):.1f} p95 {q(mine,.95):.1f} theirs p50 {q(their,.5):.1f} p95 {q(their,.95):.1f} | {sum(their)/sum(mine):.1f}x',flush=True)

import collections,glob,json,math,random,sys,urllib.request,difflib
R=random.Random(11)
def ask(p,path,b):
    try:
        with urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=json.dumps(b).encode()),timeout=120) as r: return r.status,r.read()
    except urllib.error.HTTPError as e: return e.code,e.read()
    except Exception as e: return 0,str(e).encode()
def decode(s,k=1e6):
    out=[];i=0;v=[0,0]
    while i<len(s):
        for j in (0,1):
            sh=r=0
            while True:
                c=ord(s[i])-63;i+=1;r|=(c&31)<<sh;sh+=5
                if c<32: break
            v[j]+=~(r>>1) if r&1 else r>>1
        out.append((v[0]/k,v[1]/k))
    return out
def sample(rows,n): return rows if len(rows)<=n else R.sample(rows,n)
reqs=[]
for f in sorted(glob.glob('corpora/route-*.tsv')+glob.glob('corpora/upstream*.tsv')):
    rows=[json.loads(l.rstrip('\n').split('\t')[1]) for l in open(f) if l.startswith('/route\t')]
    for b in sample(rows,400):
        b.pop('directions_type',None); b.pop('format',None); reqs.append((f.split('/')[-1][:18],b))
for f,b in [r for r in reqs if r[1].get('costing')=='auto'][:300]: reqs.append(('truck',{**{k:v for k,v in b.items() if k!='costing_options'},'costing':'truck'}))
def path_of(b): return b.get('costing')
def line(d): return [l['shape'] for l in d['trip']['legs']]
def close(a,b,rel,ab): return abs(a-b)<=max(ab,rel*abs(b))
def ends(d): return d
for port,other in ():
    n=collections.Counter(); why=collections.Counter(); ex=collections.defaultdict(list); by=collections.Counter()
    for kind,b0 in reqs:
        b=json.loads(json.dumps(b0))
        if port==8003: b.setdefault('costing_options',{}).setdefault(b['costing'],{})['disable_hierarchy_pruning']=True
        lang=R.choice([None,'de-DE','en-US','fr-FR','nl-NL']) 
        if lang: b['language']=lang
        o,v=ask(port,'/route',b),ask(other,'/route',b); n['asked']+=1
        if o[0]!=v[0]: n['status']+=1; ex['status'].append((o[0],v[0],o[1][:120],v[1][:120],json.dumps(b)[:300])); continue
        if o[0]!=200: n['refused']+=1; continue
        o,v=json.loads(o[1]),json.loads(v[1])
        co,cv=o['trip']['summary']['cost'],v['trip']['summary']['cost']
        if line(o)!=line(v):
            n['other path']+=1; r=(co-cv)/max(cv,1)
            n['other path, '+('same cost' if abs(r)<=1e-3 else 'ours cheaper' if r<0 else 'ours dearer')]+=1
            if r>1e-3: ex['dearer'].append((co,cv,json.dumps(b)[:400]))
            continue
        n['same path, '+('same cost' if abs(co-cv)<=1e-3*max(cv,1) else 'other cost')]+=1
        n['same path']+=1; by[kind,'same path']+=1; bad=set()
        for lo,lv in zip(o['trip']['legs'],v['trip']['legs']):
            mo,mv=lo['maneuvers'],lv['maneuvers']
            if [m['type'] for m in mo]!=[m['type'] for m in mv]:
                bad.add('types'); ex['types'].append(([ (m['type'],m['instruction']) for m in mo][:14],[(m['type'],m['instruction']) for m in mv][:14],json.dumps(b)[:420])); continue
            for i,(x,y) in enumerate(zip(mo,mv)):
                for k in sorted(set(x)|set(y)):
                    p,q=x.get(k),y.get(k)
                    if k in ('time','cost','length') or k.startswith('time_'):
                        if p is None or q is None or not close(p,q,.01,.05 if k=='length' else 1): bad.add(k); ex[k].append((p,q,i,json.dumps(b)[:300]))
                    elif p!=q: bad.add(k); ex[k].append((p,q,i,json.dumps(b)[:300]))
            for k in sorted(set(lo)|set(lv)):
                if k in('maneuvers','shape','summary'): continue
                if lo.get(k)!=lv.get(k): bad.add('leg.'+k); ex['leg.'+k].append((lo.get(k),lv.get(k),json.dumps(b)[:300]))
        for k in bad: why[k]+=1
        if not bad&{'types','street_names','begin_street_names'}: n['maneuvers and names']+=1
        else: by[kind,'differs']+=1
        if 'instruction' not in bad and 'types' not in bad: n['instructions']+=1
        if not bad: n['everything']+=1
        # The other formats of the same route.
        g=[ask(p,'/route',{**b,'format':'gpx'}) for p in (port,other)]
        if g[0]==g[1]: n['gpx equal']+=1
        else: n['gpx differs']+=1; a,c=g[0][1].decode(),g[1][1].decode(); j=next((j for j,(x,y) in enumerate(zip(a,c)) if x!=y),min(len(a),len(c))); ex['gpx'].append((a[max(0,j-60):j+80],c[max(0,j-60):j+80],json.dumps(b)[:300]))
        q=[ask(p,'/route',{**b,'format':'osrm','banner_instructions':True,'voice_instructions':True}) for p in (port,other)]
        if q[0][0]!=q[1][0]: n['osrm status']+=1; continue
        q=[json.loads(x[1]) for x in q]; kb=set()
        def walk(p,q,at):
            if isinstance(p,dict) and isinstance(q,dict):
                for k in sorted(set(p)|set(q)):
                    if k in p and k in q: walk(p[k],q[k],at+'.'+k)
                    else: kb.add(at+'.'+k+(' only ours' if k in p else ' only theirs')); ex['osrm '+at+'.'+k].append((p.get(k),q.get(k),json.dumps(b)[:300]))
            elif isinstance(p,list) and isinstance(q,list):
                if len(p)!=len(q): kb.add(at+' count'); ex['osrm '+at+' count'].append((str(p)[:200],str(q)[:200],json.dumps(b)[:300])); return
                for x,y in zip(p,q): walk(x,y,at)
            elif isinstance(p,(int,float)) and isinstance(q,(int,float)) and not isinstance(p,bool):
                if not close(p,q,.01,1): kb.add(at); ex['osrm '+at].append((p,q,json.dumps(b)[:300]))
            elif p!=q: kb.add(at); ex['osrm '+at].append((str(p)[:160],str(q)[:160],json.dumps(b)[:300]))
        walk(q[0],q[1],'')
        for k in kb: why['osrm '+k]+=1
        n['osrm equal' if not kb else 'osrm differs']+=1
    print('TURN',port,dict(n),flush=True)
    for (k,w),c in sorted(by.items()): print('TURN  ',k,w,c)
    for k,c in why.most_common(60): print('TURN   differs',c,k,flush=True)
    for k in ex:
        for e in ex[k][:3]: print('TURN EX',port,k,str(e)[:900],flush=True)
# Matched traces: the way of a route, thinned out and with noise.
def meters(a,b): return math.hypot((a[0]-b[0])*111320,(a[1]-b[1])*111320*math.cos(math.radians(a[0])))
def trace(pts,step,noise):
    out=[pts[0]];left=step
    for a,b in zip(pts,pts[1:]):
        d=meters(a,b);at=0
        while d-at>=left:
            at+=left;left=step;t=at/d;out.append((a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t))
        left-=d-at
    out.append(pts[-1]); c=math.cos(math.radians(pts[0][0]))
    return [{'lat':round(p[0]+R.gauss(0,noise)/111320,6),'lon':round(p[1]+R.gauss(0,noise)/111320/c,6)} for p in out]
traces=[]
for kind,b in sample([r for r in reqs if r[1]['costing'] in('auto','bicycle','pedestrian') and len(r[1]['locations'])==2],700):
    a=ask(8002,'/route',{'locations':b['locations'],'costing':b['costing'],'directions_type':'none'})
    if a[0]!=200: continue
    pts=decode(json.loads(a[1])['trip']['legs'][0]['shape'])
    if len(pts)<3: continue
    step,noise=R.choice([(20,3),(50,5),(100,5)]); s=trace(pts,step,noise)
    if not 3<=len(s)<=1500: continue
    traces.append(('map_snap',b['costing'],{'shape':s,'shape_match':'map_snap'})); traces.append(('walk_or_snap',b['costing'],{'shape':s,'shape_match':'walk_or_snap'}))
    traces.append(('edge_walk',b['costing'],{'shape':[{'lat':p[0],'lon':p[1]} for p in pts],'shape_match':'edge_walk'}))
def edges(d): return [(e['way_id'],round(e['length'],3),e.get('begin_heading')) for e in d['edges']]
traces=[t for t in traces if t[0]=='edge_walk']
for port,other in ((8003,8002),):
    n=collections.Counter(); ex=[]
    for how,c,b in traces:
        q={**b,'costing':c}
        o,v=ask(port,'/trace_attributes',q),ask(other,'/trace_attributes',q); n[how,c,'asked']+=1
        if v[0]==0: n[how,c,'no answer from Valhalla']+=1; continue
        if o[0]!=v[0]: n[how,c,'status']+=1; ex.append((how,c,o[0],v[0],o[1][:120],v[1][:120],b['shape'][:3],len(b['shape']))); continue
        if o[0]!=200: n[how,c,'refused']+=1; continue
        eo,ev=edges(json.loads(o[1])),edges(json.loads(v[1]))
        if eo==ev: n[how,c,'same edges']+=1
        else:
            if [x[0] for x in eo]==[x[0] for x in ev]: n[how,c,'same ways']+=1
            else: n[how,c,'differs']+=1
            i=next((i for i,(x,y) in enumerate(zip(eo,ev)) if x!=y),min(len(eo),len(ev))); ex.append((how,c,len(eo),len(ev),'first at',i,eo[max(0,i-1):i+4],ev[max(0,i-1):i+4],'points',len(b['shape'])))
        if how!='walk_or_snap':
            f=[ask(p,'/trace_route',q) for p in (port,other)]
            if f[0][0]!=f[1][0]: n[how,c,'route status']+=1; ex.append(('ROUTE',how,c,f[0][0],f[1][0],f[0][1][:100],f[1][1][:100]))
            elif f[0][0]==200:
                x,y=[json.loads(z[1]) for z in f]
                n[how,c,'route same line' if line(x)==line(y) else 'route other line']+=1
                mm=[[(m['type'],m.get('street_names'),round(m['length'],3),m.get('begin_shape_index')) for l in z['trip']['legs'] for m in l['maneuvers']] for z in (x,y)]
                if line(x)!=line(y) or [q0[:2] for q0 in mm[0]]!=[q0[:2] for q0 in mm[1]]:
                    lo,lv=[[decode(q1) for q1 in line(z)] for z in (x,y)]
                    print('WALK',c,'legs',len(lo),len(lv),'points',[len(q1) for q1 in lo],[len(q1) for q1 in lv],'given',len(b['shape']),'\nWALK   ours  ',lo[0][:2],lo[-1][-3:],mm[0][-3:],'\nWALK   theirs',lv[0][:2],lv[-1][-3:],mm[1][-3:],flush=True)
                if line(x)==line(y): n[how,c,'route same maneuvers' if [(m['type'],m.get('street_names')) for l in x['trip']['legs'] for m in l['maneuvers']]==[(m['type'],m.get('street_names')) for l in y['trip']['legs'] for m in l['maneuvers']] else 'route other maneuvers']+=1
    for k,c in sorted(n.items()): print('TRACE',port,*k,c,flush=True)
    seen=collections.Counter()
    for e in ex:
        seen[e[0],e[1]]+=1
        if seen[e[0],e[1]]<=4: print('TRACE EX',port,str(e)[:700],flush=True)

import json,subprocess,sys,urllib.request,glob,os,re,collections
PORT=sys.argv[1]
api=[p for p in glob.glob('up/**/api.proto',recursive=True)][0]; inc=os.path.dirname(api)
V,S,T,B=[dict(lat=a,lon=b) for a,b in ((47.1410,9.5209),(47.1650,9.5087),(47.1077,9.5286),(47.0660,9.5030))]
FAR=dict(lat=47.5000,lon=9.0000)
def ask(port,path,body):
    r=urllib.request.Request(f'http://127.0.0.1:{port}{path}',data=json.dumps(body).encode())
    try:
        with urllib.request.urlopen(r,timeout=60) as x: return x.status,x.headers.get('Content-Type'),x.read()
    except urllib.error.HTTPError as e: return e.code,e.headers.get('Content-Type'),e.read()
def fields(raw):
    p=subprocess.run(['protoc','--decode=valhalla.Api','-I',inc,api],input=raw,capture_output=True)
    if p.returncode: return None,p.stderr.decode()[-200:]
    out=collections.Counter(); at=[]; unknown=[]
    for line in p.stdout.decode('utf8','replace').splitlines():
        t=line.strip()
        if t=='}': at.pop(); continue
        n=re.match(r'([\w.]+)',t).group(1); path='.'.join(at+[n]); out[path]+=1
        if n.isdigit(): unknown.append(path)
        if t.endswith('{') and not re.match(r'[\w.]+: ',t): at.append(n)
    return out,unknown
R=[]
sel=lambda *n:{'pbf_field_selector':{k:True for k in n}}
for c in ('auto','bicycle','pedestrian'):
    m={'sources':[V,S],'targets':[T,B,V],'costing':c}
    for more in ({},{'verbose':False},{'shape_format':'polyline6'},{'date_time':{'type':1,'value':'2026-06-03T08:00'}},{'targets':[T,FAR]}): R.append(('/sources_to_targets',{**m,**more}))
    i={'locations':[V],'costing':c,'contours':[{'time':4,'color':'ff0000'},{'time':8}]}
    for more in ({},{'polygons':True},{'contours':[{'distance':1},{'time':5}]},{'show_locations':True}): R.append(('/isochrone',{**i,**more}))
    r={'locations':[V,T],'costing':c}
    for more in ({},{'locations':[V,S,T]},{'alternates':2},{'date_time':{'type':1,'value':'2026-06-03T08:00'}},{'language':'de-DE','units':'miles'},{'directions_type':'none'}): R.append(('/route',{**r,**more}))
    R.append(('/route',{'locations':[V],'costing':c}))
    R.append(('/sources_to_targets',{'sources':[V],'costing':c}))
    s=json.loads(ask(8002,'/route',{**r,'shape_format':'polyline6'})[2])['trip']['legs'][0]['shape']
    for match in ('map_snap','walk_or_snap'):
        R.append(('/trace_route',{'encoded_polyline':s,'costing':c,'shape_match':match})); R.append(('/trace_attributes',{'encoded_polyline':s,'costing':c,'shape_match':match}))
types=collections.Counter(); tot=collections.Counter(); diff=collections.Counter(); n=0; bad=0; seen=collections.Counter()
for path,b in R:
    o,v=ask(PORT,path,{**b,'format':'pbf'}),ask(8002,path,{**b,'format':'pbf'}); n+=1
    types[o[1],v[1],v[2][:1]==b'{']+=1
    if o[0]!=v[0]: print('PBF STATUS',path,o[:2],v[:2],json.dumps(b)[:200]); bad+=1; continue
    fo,uo=fields(o[2]); fv,uv=fields(v[2])
    if fo is None or fv is None: print('PBF NOT READ',path,uo if fo is None else '',uv if fv is None else ''); bad+=1; continue
    if uo: print('PBF UNKNOWN',path,uo[:5]); bad+=1
    a=[k for k in fo if k not in fv and not k.startswith('options.')]; t=[k for k in fv if k not in fo and not k.startswith('options.')]
    seen[path]+=1
    tot[path]+=1
    for k in a: diff[path,'only ours',k]+=1
    for k in t: diff[path,'only theirs',k]+=1
    if a or [k for k in t if not k.startswith('info')]: bad+=1
    if path=='/sources_to_targets' and 'info.warnings' in t: print('PBF WARNING',json.dumps(b)[-160:],re.findall(rb'[ -~]{12,}',v[2])[:6])
for (path,who,k),c in sorted(diff.items()): print('PBF',path,who,k,c,'of',tot[path])
print('PBF TOTAL',n,'bad',bad,dict(seen))
print('PBF TYPES',dict(types))

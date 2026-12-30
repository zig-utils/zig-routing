# basic.py <port> <other> <corpus>: the requests of Isochrones.Basic, with the checks of its test
import json,sys,runpy,urllib.request
port,other=sys.argv[1:3]
def ask(p,path,b):
    try:
        with urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=b.encode()),timeout=60) as r: return json.loads(r.read())
    except urllib.error.HTTPError as e: return {'error':e.read().decode()[:200]}
src=open('probe/iso.py').read(); src=src[src.index('def rings'):src.index("modes=")]; exec(src)
def lines(g):
    c=g['coordinates']; return {'LineString':[c],'MultiLineString':c,'Polygon':c}.get(g['type']) or [r for p in c for r in p]
for n,line in enumerate(l for l in open(sys.argv[3]) if l.startswith('/')):
    path,b=line.rstrip('\n').split('\t'); a,v=ask(port,path,b),ask(other,path,b)
    if 'features' not in a or 'features' not in v: print('BASIC',port,n+1,'no features',str(a)[:200],str(v)[:200]); continue
    fa,fv=a['features'],v['features']
    print('BASIC',port,n+1,'features',len(fa),len(fv),'types',[f['geometry']['type'] for f in fa]==[f['geometry']['type'] for f in fv],[f['geometry']['type'] for f in fv],'properties',[f['properties'] for f in fa]==[f['properties'] for f in fv])
    for x,y in zip(fa,fv):
        if x['properties']!=y['properties']: print('BASIC   ',x['properties'],y['properties'])
        t=y['geometry']['type']
        if 'Point' in t: print('BASIC   ',t,'equal' if x['geometry']==y['geometry'] else (x['geometry'],y['geometry']))
        else:
            A,B=lines(x['geometry']),lines(y['geometry']); print('BASIC   ',t,'rings',len(A),len(B),'IoU',round(iou(A,B),4))

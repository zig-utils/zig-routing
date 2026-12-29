import json,urllib.request
def ask(p,path,b):
    try: return json.load(urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=json.dumps(b).encode()),timeout=60))
    except Exception as e: return {'error':str(e)}
O={'lat':52.060345,'lon':5.084778}
def ring(p):
    f=ask(p,'/isochrone',{'locations':[O],'costing':'auto','contours':[{'time':5}],'polygons':True,'generalize':50})['features'][0]['geometry']; return f['coordinates'][0] if f['type']=='Polygon' else f['coordinates'][0][0]
def inside(r,x,y):
    c=False
    for (x1,y1),(x2,y2) in zip(r,r[1:]):
        if (y1>y)!=(y2>y) and x<x1+(y-y1)*(x2-x1)/(y2-y1): c=not c
    return c
a,v=ring(8003),ring(8002); n=0; ok=[0,0]; worst=[]
xs=[p[0] for p in a]; ys=[p[1] for p in a]
import random; R=random.Random(3)
while n<60:
    x,y=R.uniform(min(xs),max(xs)),R.uniform(min(ys),max(ys))
    if not inside(a,x,y) or inside(v,x,y): continue
    n+=1
    t=[ask(p,'/route',{'locations':[O,{'lat':y,'lon':x}],'costing':'auto','directions_type':'none'}).get('trip',{}).get('summary',{}).get('time') for p in (8003,8002)]
    for i in (0,1): ok[i]+=t[i] is not None and t[i]<=330
    worst.append(t)
print('TURN places only in our area',n,'reached within 5.5 min by our route',ok[0],"by Valhalla's route",ok[1],worst[:12])

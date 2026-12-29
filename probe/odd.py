import json,urllib.request
def ask(p,path,b): return json.load(urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=json.dumps(b).encode()),timeout=60))
b={'locations':[{'lat':52.060345,'lon':5.084778}],'costing':'auto','contours':[{'time':5}],'polygons':True,'generalize':0}
def area(r): return sum(x1*y2-x2*y1 for (x1,y1),(x2,y2) in zip(r,r[1:]))/2*1e6
for den in (1,0.5,0):
    for p in (8003,8002):
        f=ask(p,'/isochrone',{**b,'denoise':den})['features'][0]['geometry']; c=f['coordinates']
        polys=c if f['type']=='MultiPolygon' else [c]
        print('ODD',p,'denoise',den,f['type'],sorted(((round(area(q[0]),3),len(q[0]),[round(area(h),3) for h in q[1:]][:6],q[0][0]) for q in polys if q),key=lambda t:-abs(t[0]))[:5])

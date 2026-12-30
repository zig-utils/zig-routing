import json,urllib.request,zlib,base64
def ask(p,path,b): return json.load(urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=json.dumps(b).encode()),timeout=60))
b={'locations':[{'lat':52.060345,'lon':5.084778}],'costing':'auto','contours':[{'time':5}],'denoise':0,'generalize':0}
for p in (8003,8002):
    for poly in (True,False):
        s=base64.b64encode(zlib.compress(json.dumps(ask(p,'/isochrone',{**b,'polygons':poly})['features'],separators=(',',':')).encode(),9)).decode()
        for i in range(0,len(s),3000): print('DUMP',p,int(poly),s[i:i+3000])

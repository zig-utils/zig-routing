import json,subprocess,time,urllib.request,sys,re,statistics,random,signal,os
place=sys.argv[1]
json.dump({'httpd':{'service':{'listen':'tcp://127.0.0.1:8003'}},'zig_routing':{'bundle_path':'graph','metric_preload':[json.dumps({'costing':'auto'})]}},open('z.json','w'))
log=open('z.log','w'); p=subprocess.Popen(['zig-out/bin/zr','--config','z.json','serve'],stderr=log,stdout=log,start_new_session=True)
def post(b):
    r=urllib.request.Request('http://127.0.0.1:8003/route',data=json.dumps(b).encode())
    try: return json.load(urllib.request.urlopen(r,timeout=60))
    except urllib.error.HTTPError as e: return {}
try:
    time.sleep(20); random.seed(134); rows=[]
    box={'utrecht':(5.0,51.95,5.4,52.25),'luxembourg':(5.85,49.5,6.4,50.1)}[place]
    n=0
    for _ in range(400):
        q={'costing':'auto','directions_type':'none','locations':[{'lat':random.uniform(box[1],box[3]),'lon':random.uniform(box[0],box[2])} for _ in range(2)]}
        t=time.perf_counter(); a=post(q); t1=time.perf_counter(); b=post({**q,'alternates':2}); t2=time.perf_counter()
        if 'trip' in a and 'trip' in b: rows.append((t1-t,t2-t1,len(b.get('alternates') or [])))
    print('ASKED',len(rows),'median ms',[round(1000*statistics.median(r[i] for r in rows),2) for i in (0,1)],'found',[sum(r[2]==k for r in rows) for k in range(3)])
finally: os.killpg(p.pid,signal.SIGKILL)
alt=[list(map(float,re.findall(r'[\d.]+',l))) for l in open('z.log') if l.startswith('ALT')]
print('ALT',len(alt)); names=['cost','vias','looked','tried','joined','found','ways_us','way_us','guess_us','pre_us','over_us','post_us']
for i,k in enumerate(names):
    v=sorted(x[i] for x in alt); print('  ALT',k,'median',v[len(v)//2],'p90',v[len(v)*9//10],'mean',round(sum(v)/len(v),1))

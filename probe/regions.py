# The answers of a server with two graphs against those of one server for each.
import json,subprocess,http.client,glob,time,re,collections,os,signal,threading
limits={'status':{'allow_verbose':True}}
procs={}
def serve(name,port,routing):
    json.dump({'httpd':{'service':{'listen':f'tcp://127.0.0.1:{port}'}},'service_limits':limits,'zig_routing':{'metric_preload':['{"costing":"auto"}','{"costing":"pedestrian"}','{"costing":"bicycle"}'],**routing}},open(name+'.json','w'))
    procs[name]=subprocess.Popen(['zr','--config',name+'.json','serve'],stdout=open(name+'.log','w'),stderr=subprocess.STDOUT)
    for _ in range(100):
        try:
            c=http.client.HTTPConnection('127.0.0.1',port); c.request('GET','/status'); c.getresponse().read(); return
        except OSError: time.sleep(.2)
    print(open(name+'.log').read()); raise SystemExit(name)
P=os.getcwd()+'/bundles/'
serve('liechtenstein',8101,{'bundle_path':P+'liechtenstein'}); serve('utrecht',8102,{'bundle_path':P+'utrecht'})
serve('both',8103,{'bundles':[{'name':'liechtenstein','path':P+'liechtenstein'},{'name':'utrecht','path':P+'utrecht'}],'admin_listen':'tcp://127.0.0.1:8104'})
def ask(c,path,body):
    c.request('POST',path,body,{'Content-Type':'application/json'}); r=c.getresponse(); return r.status,r.read()
bad=0
for name,port in (('liechtenstein',8101),('utrecht',8102)):
    one,all_=http.client.HTTPConnection('127.0.0.1',port),http.client.HTTPConnection('127.0.0.1',8103)
    for f in sorted(glob.glob(f'corpora/*.{name}.tsv'))+[f'oracle/corpora/isochrones.{name}.txt']:
        if not os.path.exists(f): continue
        n=collections.Counter(); took=[0,0]
        for line in open(f):
            if not line.startswith('/'): continue
            path,_,body=line.rstrip('\n').partition('\t'); body=body or '{}'
            answers=[]
            order=(0,1) if n['asked']%2 else (1,0)
            got=[None,None]
            for k in order:
                t=time.perf_counter(); got[k]=ask((one,all_)[k],path,body); took[k]+=time.perf_counter()-t
            n['asked']+=1
            if got[0]==got[1]: n['same']+=1; n[got[0][0]]+=1
            else:
                bad+=1; n['differs']+=1
                if n['differs']<=2: print('DIFF',f,path,body[:300],got[0][0],got[1][0],got[0][1][:200],got[1][1][:200])
        print('SEVERAL',f,dict(n),f'{took[0]*1e3/max(1,n["asked"]):.3f} ms alone, {took[1]*1e3/max(1,n["asked"]):.3f} ms with both',flush=True)
# Replace one graph while requests go to the other.
rows=[l.rstrip('\n').split('\t') for l in open('corpora/route-auto-10km.utrecht.tsv') if l.startswith('/route')][:100]
c=http.client.HTTPConnection('127.0.0.1',8103); want=[ask(c,*r) for r in rows]; done=False; wrong=asked=0; worst=0
def load():
    global wrong,asked,worst
    c=http.client.HTTPConnection('127.0.0.1',8103)
    while not done:
        for r,w in zip(rows,want):
            t=time.perf_counter(); wrong+=ask(c,*r)!=w; worst=max(worst,time.perf_counter()-t); asked+=1
threads=[threading.Thread(target=load) for _ in range(3)]; [t.start() for t in threads]
time.sleep(3); quiet=worst; worst=0; before=asked
for i in range(10):
    a=http.client.HTTPConnection('127.0.0.1',8104,timeout=300); a.request('POST','/reload?bundle=liechtenstein','{}'); r=a.getresponse(); text=r.read()
    if r.status!=200: bad+=1; print('RELOAD',r.status,text)
done=True; [t.join() for t in threads]
print('SEVERAL reload',text.decode(),'requests meanwhile',asked-before,'wrong',wrong,f'slowest {worst*1e3:.0f} ms, before {quiet*1e3:.0f} ms')
c=http.client.HTTPConnection('127.0.0.1',8103); print('SEVERAL cross',ask(c,'/route','{"locations":[{"lat":47.14,"lon":9.52},{"lat":52.09,"lon":5.12}],"costing":"auto"}'))
print('SEVERAL status',ask(c,'/status','{"verbose":true}')[1].decode()[:900])
for p in procs.values(): p.send_signal(signal.SIGTERM); p.wait(60)
print('SEVERAL total differing',bad+wrong); raise SystemExit(1 if bad+wrong else 0)

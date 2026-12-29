import json,sys
places=[]
for line in open(sys.argv[1]):
    b=json.loads(line.split('\t')[1]); places+=b['sources']
for n,m,t in (('a5','auto',5),('a10','auto',10),('a30','auto',30),('b20','bicycle',20)):
    open(n+'.tsv','w').write(''.join('/isochrone\t'+json.dumps({'locations':[{'lat':p['lat'],'lon':p['lon']}],'costing':m,'contours':[{'time':t}],'polygons':True})+'\n' for p in places[::7][:100]))

import json,subprocess,sys
PORT=sys.argv[1]
V,S,T,B=[dict(lat=a,lon=b) for a,b in ((47.1410,9.5209),(47.1650,9.5087),(47.1077,9.5286),(47.0660,9.5030))]
FAR=dict(lat=47.5000,lon=9.0000)
R=[]
def add(p,b=None): R.append((p,b))
add('/status'); add('/status',{}); add('/status',{'verbose':True}); add('/status',{'verbose':False}); add('/status',{'verbose':True,'id':'x'})
for c in ('auto','bicycle','pedestrian','truck','motor_scooter','motorcycle','bus','taxi'):
    base={'sources':[V,S],'targets':[T,B,V],'costing':c}
    add('/sources_to_targets',base)
    if c not in('auto','pedestrian'): continue
    for more in ({'verbose':False},{'verbose':True},{'shape_format':'polyline6'},{'shape_format':'polyline5'},{'shape_format':'geojson'},{'shape_format':'no_shape'},{'verbose':False,'shape_format':'polyline6'},{'units':'miles'},{'id':'m1'},{'format':'osrm'},{'format':'osrm','verbose':False},{'format':'osrm','shape_format':'polyline6'},{'matrix_locations':2},
      {'date_time':{'type':0}},{'date_time':{'type':1,'value':'2026-06-03T08:00'}},{'date_time':{'type':2,'value':'2026-06-03T08:00'}},{'date_time':{'type':3,'value':'2026-06-03T08:00'}},{'verbose':False,'date_time':{'type':1,'value':'2026-06-03T08:00'}},{'prioritize_bidirectional':True}):
        add('/sources_to_targets',{**base,**more})
    add('/sources_to_targets',{**base,'targets':[T,FAR]}); add('/sources_to_targets',{**base,'targets':[T,FAR],'verbose':False}); add('/sources_to_targets',{**base,'sources':[V],'targets':[V]})
    add('/sources_to_targets',{**base,'sources':[{**V,'date_time':'2026-06-03T08:00'},S]})
    for more in ({},{'action':'route'},):
        pass
    for act in ({'action':'route','locations':[V,T]},{'action':'isochrone','locations':[V],'contours':[{'time':3}]},{'action':'sources_to_targets','sources':[V],'targets':[S,T]}):
        for more in ({},{'skip_opposites':True},{'dedupe':True},{'expansion_properties':['cost','duration','distance']},{'expansion_properties':['edge_id','pred_edge_id','edge_status','expansion_type','flow_sources']},{'expansion_properties':['cost','duration','distance','edge_id','pred_edge_id','edge_status'],'dedupe':True}):
            add('/expansion',{**act,'costing':c,**more})
    add('/centroid',{'locations':[V,S],'costing':c}); add('/centroid',{'locations':[V,S,T],'costing':c}); add('/centroid',{'locations':[V,S,T],'costing':c,'format':'osrm'}); add('/centroid',{'locations':[V,S,T],'costing':c,'directions_type':'none'})
    iso={'locations':[V],'costing':c,'contours':[{'time':4,'color':'ff0000'},{'time':8}]}
    for more in ({},{'polygons':True},{'polygons':True,'denoise':0.5,'generalize':50},{'show_locations':True},{'contours':[{'distance':1.5}]},{'contours':[{'distance':1},{'time':5}]},{'reverse':True},{'id':'i'},{'date_time':{'type':1,'value':'2026-06-03T08:00'}}):
        add('/isochrone',{**iso,**more})
    ro={'locations':[V,T],'costing':c}
    for more in ({},{'units':'miles','language':'de-DE'},{'directions_type':'none'},{'directions_type':'maneuvers'},{'shape_format':'polyline5'},{'shape_format':'geojson'},{'shape_format':'no_shape'},{'alternates':2},{'format':'osrm'},{'format':'osrm','banner_instructions':True,'voice_instructions':True},{'format':'osrm','alternates':2},{'format':'osrm','shape_format':'geojson'},{'format':'osrm','directions_type':'none'},{'locations':[V,S,T]},{'locations':[V,{**S,'type':'through'},T]},{'locations':[V,{**S,'type':'via','waiting':60},T]},{'date_time':{'type':1,'value':'2026-06-03T08:00'}},{'date_time':{'type':2,'value':'2026-06-03T08:00'}},{'elevation_interval':30},{'linear_references':True},{'admin_crossings':True},{'turn_lanes':True},{'recostings':[{'costing':'bicycle','name':'b'}]},{'roundabout_exits':False}):
        add('/route',{**ro,**more})
    add('/optimized_route',{'locations':[V,B,S,T],'costing':c}); add('/optimized_route',{'locations':[V,B,S,T],'costing':c,'format':'osrm'})
    add('/locate',{'locations':[V,S],'costing':c}); add('/locate',{'locations':[V,S],'costing':c,'verbose':True}); add('/locate',{'locations':[V,FAR],'costing':c,'verbose':True}); add('/locate',{'locations':[V],'verbose':True})
import urllib.request
def ask(port,path,body):
    r=urllib.request.Request(f'http://127.0.0.1:{port}{path}',data=json.dumps(body).encode())
    try: return json.load(urllib.request.urlopen(r,timeout=60))
    except Exception as e: return {}
# Traces along the route that Valhalla itself gives.
for c in ('auto','pedestrian'):
    shape=ask(8002,'/route',{'locations':[V,T],'costing':c,'shape_format':'polyline6'}).get('trip',{}).get('legs',[{}])[0].get('shape')
    if not shape: print('no trace for',c); continue
    for match in ('edge_walk','map_snap','walk_or_snap'):
        for more in ({},{'format':'osrm'},{'units':'miles'}):
            add('/trace_route',{'encoded_polyline':shape,'costing':c,'shape_match':match,**more})
        add('/trace_attributes',{'encoded_polyline':shape,'costing':c,'shape_match':match})
    add('/trace_attributes',{'encoded_polyline':shape,'costing':c,'shape_match':'map_snap','best_paths':2})
    add('/trace_attributes',{'encoded_polyline':shape,'costing':c,'shape_match':'map_snap','filters':{'attributes':['edge.length','matched.point','node.type'],'action':'include'}})
seen={}; bad=0
def warned(port,path,body):
    d=ask(port,path,body); w=(d.get('trip') or d).get('warnings') or []
    return [(x['code'],x.get('text',x.get('description'))) for x in w]
X={'locations':[V,{**S,'type':'via','waiting':60},T],'costing':'auto'}
for q in (('/route',X),('/route',{**X,'locations':[{**V,'search_filter':{'level':0}},T]}),('/route',{**X,'locations':[{**V,'search_filter':{'level':0},'search_cutoff':2000},T]}),('/route',{**X,'format':'osrm'})):
    print('WARN',warned(PORT,*q),warned(8002,*q),q[1]['locations'][0].get('search_filter'),q[1].get('format'))
    if 'search_filter' in q[1]['locations'][0]: R.append(q)
for path,body in R:
    line=path+('' if body is None else '\t'+json.dumps(body,separators=(',',':')))
    open('one.tsv','w').write(line+'\n')
    p=subprocess.run(['zr','diff',f'http://127.0.0.1:{PORT}','http://127.0.0.1:8002','--corpus','one.tsv','--out','one.json'],capture_output=True,text=True)
    try: d=json.load(open('one.json'))
    except Exception as e: print('RAN BADLY',line[:200],p.stderr[-300:]); bad+=1; continue
    k=seen.setdefault(path,[0,0,0]); k[0]+=1
    for s in d['scorers']:
        if s['gate']!='H' if 'gate' in s else s['name'] not in('status','json-schema','errors'): continue
        if s['classified']: print('CLASSIFIED',s['name'],s['classified'],line[:300])
        if s['failed']:
            bad+=1; k[1]+=1
            print('DIFFERS',s['name'],[w['detail'] for w in s['worst']],line[:420])
for p,(n,f,_) in seen.items(): print('KEYS',p,n,'requests',f,'differences')
print('TOTAL',len(R),'bad',bad)

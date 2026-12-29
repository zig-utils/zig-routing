import glob, json, sys
for f in glob.glob(sys.argv[1] + '/route-*.tsv'):
    out = []
    for line in open(f):
        path, body = line.rstrip('\n').split('\t'); body = json.loads(body)
        body.setdefault('costing_options', {}).setdefault(body['costing'], {})['disable_hierarchy_pruning'] = True
        out.append(path + '\t' + json.dumps(body, separators=(',', ':')) + '\n')
    open(f, 'w').writelines(out)

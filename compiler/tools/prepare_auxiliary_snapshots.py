#!/usr/bin/env python3
"""Prepare verified offline category/interwiki snapshots from dated captures.

One edition at a time; publish completion last. Use the corpus resource wrapper
when running this across the full inventory. SQLite remains disposable scratch.
"""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import time
from types import SimpleNamespace
import xml.etree.ElementTree as ET
from audit_checkpoint import file_binding
import category_stats_snapshot as stats
import category_tree_snapshot as tree
from download_wiktionaries import render_interwiki_map, validate_item


def sha(path):
    with path.open('rb') as stream:return hashlib.file_digest(stream,'sha256').hexdigest()


def put(path, data):
    if path.exists():
        if path.read_bytes()!=data:raise ValueError(f'Existing snapshot differs: {path}')
        return
    part=path.with_name(path.name+'.part')
    with part.open('xb') as stream:stream.write(data);stream.flush();os.fsync(stream.fileno())
    os.replace(part,path)


def document(path, value):
    put(path,(json.dumps(value,sort_keys=True,indent=2)+'\n').encode())


def verify_sql(manifest, downloads, wiki, date, table, *, bindings=None):
    name=f'{wiki}-{date}-{table}.sql.gz'
    matches=[r for r in manifest['files'] if r.get('wiki')==wiki and r.get('date')==date and r.get('name')==name]
    if len(matches)!=1:raise ValueError(f'Missing/ambiguous source {name}')
    record=matches[0];validate_item(record)
    path=downloads/wiki/date/name
    before = file_binding(path)
    size,sha1,sha256=stats.fingerprint(path)
    if file_binding(path) != before:raise ValueError(f'SQL changed during verification: {name}')
    if bindings is not None:bindings[path] = before
    if size!=record['size'] or sha1!=record['sha1']:raise ValueError(f'Unverified SQL: {path}')
    return path,dict(record,sha256=sha256)


def require_selected_xml(capture, files):
    item = capture['source_xml']
    wiki, date = capture['wiki'], capture['date']
    prefix = f'{wiki}-{date}-'
    if (not isinstance(item, dict) or item.get('wiki') != wiki or item.get('date') != date
            or not isinstance(item.get('name'), str) or not item['name'].startswith(prefix)
            or not re.fullmatch(r'pages-meta-current[0-9]*\.xml(?:-p[0-9]+p[0-9]+)?\.bz2', item['name'][len(prefix):])
            or [f for f in files if f['name'] == item['name']] != [item]):
        raise ValueError('Captured XML is not the unique selected edition/date XML member')
    validate_item(item)


def checked_header(path, record):
    """A capture hash pins bytes, not the database declared by those bytes."""
    digest = hashlib.sha256()
    parser = ET.XMLPullParser(events=('start', 'end'))
    root = None
    with path.open('rb') as stream:
        while data := stream.read(65536):
            digest.update(data)
            parser.feed(data)
            for event, elem in parser.read_events():
                if event == 'start':
                    if root is None:
                        root = elem
                    elif elem.tag.rpartition('}')[2] == 'page':
                        raise ValueError('Expected an XML site header, not page data')
    parser.close()
    if digest.hexdigest() != record['artifacts']['dump-siteinfo.xml']:
        raise ValueError('Changed captured XML')
    if root is None or root.tag.rpartition('}')[2] != 'mediawiki':
        raise ValueError('Invalid captured XML root')
    ns = root.tag[:-len('mediawiki')]
    sites = root.findall('{*}siteinfo')
    names = sites[0].findall('{*}dbname') if len(sites) == 1 and sites[0].tag == ns+'siteinfo' else []
    if len(names) != 1 or names[0].tag != ns+'dbname' or len(names[0]) or names[0].text != record['wiki']:
        raise ValueError('Captured XML database differs from selected edition')
    return digest.hexdigest()


def checked_stat_rows(output, sql):
    """Prove completeness and counts against the selected source, without a second TSV."""
    digest = hashlib.sha256()
    rows = size = 0
    with output.open('rb') as stream:
        for title, total, subcats, files in tree.rows(sql, stats.WANTED, table=b'category'):
            rows += 1
            if (not isinstance(title, bytes) or not title or any(c in title for c in (b'\t', b'\r', b'\n'))
                    or not all(type(n) is int and 0 <= n <= stats.LIMIT for n in (total, subcats, files))
                    or subcats + files > total):
                raise ValueError(f'Invalid category stats source tuple at row {rows}')
            expected = b'%s\t%d\t%d\t%d\n' % (title, total, subcats, files)
            raw = stream.read(len(expected))
            if raw != expected:
                raise ValueError(f'Existing category stats differ from selected SQL at row {rows}')
            digest.update(raw)
            size += len(raw)
        if stream.read(1):
            raise ValueError(f'Existing category stats continue past selected SQL ({rows} rows)')
    return size, rows, digest.hexdigest()


def checked_category_stats(output, provenance, sql, source, producer):
    raw = provenance.read_bytes()
    old = json.loads(raw)
    size, rows, digest = checked_stat_rows(output, sql)
    expected = dict(wiki=source['wiki'], date=source['date'], source=source['name'],
                    source_url=source['url'], source_bytes=source['size'], source_sha1=source['sha1'],
                    source_sha256=source['sha256'], output=output.name, output_bytes=size, rows=rows,
                    output_sha256=digest, columns=list(stats.WANTED),
                    generator_sha256=producer[Path(stats.__file__).name], parser_sha256=producer[Path(tree.__file__).name])
    if (not isinstance(old, dict) or any(type(old.get(k)) is not type(v) or old[k] != v
                                         for k, v in expected.items())):
        raise ValueError('Existing category stats identity or counts differ')
    return rows, {output.name:digest, provenance.name:hashlib.sha256(raw).hexdigest()}


# A previous preparer is compatible only with identical writer identities.
# Revalidate the bytes and retain the original attribution on disk.
_PREVIOUS_PREPARERS = ('d7269c44f12e95f2f73768f5c53b203a14b400f6c0264dfd09665cb2ef04dc49',
                       'dab7c7612924624089ce9b6fddef4509f75a54d21549c8c685f22585acd6a786',
                       '1f9432d858479f109dc7f58b6d11c6c97d35ae4f5971fc1206fe91e50f872a65')


def compatible_producer(old, current):
    if old == current:
        return True
    # The SQL mirror option changed transport only. The selected manifest,
    # verified SQL, parser and writer identities must still match exactly.
    downloader = 'download_wiktionaries.py'
    preparer = Path(__file__).name
    previous = '326b5ddffbb701a8a61a5805ddb760261731effb3dcaf08a506dd4a6d55cf2e8'
    if any(old == {**current, preparer: version} for version in (*_PREVIOUS_PREPARERS, previous)):
        return True
    return (current.get(downloader) == 'f432bf071d54933aa365817503eb60251dc71179c818d2d36db619a70a0ecbc8'
            and old == {**current, preparer: previous,
                        downloader: 'd29c38550b57b92810aae1ff85f29f3b8bd8a65dc1c9f5e1228ad2c2bc95cf86'})


_TREE_HEADER = b"# CategoryTree v2: category_db_key\tscope(main|pages)\tmember_titles...\n"
_SCOPE_ROWS_FORMAT = 'data-records-v1'


def measure_category_tree(path):
    """Hash and count the producer's main/pages pairs in one sequential read."""
    with path.open('rb') as stream:
        if stream.read(len(_TREE_HEADER)) != _TREE_HEADER:
            raise ValueError('Invalid category tree header')
        digest = hashlib.sha256(_TREE_HEADER)
        size, rows = len(_TREE_HEADER), 0
        pending = None
        for row in stream:
            rows += 1
            key_end = row.find(b'\t')
            scope = b'main' if pending is None else b'pages'
            end = key_end + 1 + len(scope)
            if (key_end <= 0 or not row.endswith(b'\n') or b'\r' in row
                    or not row.startswith(scope, key_end + 1) or row[end:end+1] not in (b'\t', b'\n')):
                raise ValueError(f'Invalid category tree {scope.decode()} scope at data row {rows}')
            key = row[:key_end]
            if pending is not None and key != pending:
                raise ValueError(f'Category tree scope keys differ at data row {rows}')
            pending = key if pending is None else None
            digest.update(row)
            size += len(row)
        if pending is not None:
            raise ValueError('Incomplete category tree scope pair')
    return dict(scope_rows=rows, scope_rows_format=_SCOPE_ROWS_FORMAT,
                output_bytes=size, output_sha256=digest.hexdigest())


def checked_tree_receipt(output, provenance, identity):
    receipt = json.loads(provenance.read_bytes())
    if (not isinstance(receipt, dict) or not compatible_producer(receipt.get('producer'), identity['producer'])
            or any(receipt.get(k) != v for k, v in identity.items() if k != 'producer')):
        raise ValueError('Existing category tree identity differs')
    measured = measure_category_tree(output)
    expected = measured
    if 'scope_rows_format' not in receipt:
        # Older preparers counted every physical line, including the header.
        if receipt['producer'][Path(__file__).name] not in _PREVIOUS_PREPARERS:
            raise ValueError('Missing category tree scope count format')
        expected = {k:v for k,v in measured.items() if k != 'scope_rows_format'}
        expected['scope_rows'] += 1
    for key, value in expected.items():
        if type(receipt.get(key)) is not type(value) or receipt[key] != value:
            raise ValueError(f'Existing category tree {key} differs')
    return measured


def interwiki(capture, record):
    raw=(capture/'namespace-siteinfo.raw.json').read_bytes()
    if hashlib.sha256(raw).hexdigest()!=record['artifacts']['namespace-siteinfo.raw.json']:raise ValueError('Changed captured API')
    data=json.loads(raw)
    if data.get('query',{}).get('general',{}).get('wikiid')!=record['wiki']:raise ValueError('Interwiki edition mismatch')
    tsv,count=render_interwiki_map(data)
    provenance={'wiki':record['wiki'],'kind':'current-siteinfo-interwikimap','retrieved_utc':record['retrieved_utc'],
        'source_url':record['siteinfo_source_url'],'rows':count,'raw_bytes':len(raw),'raw_sha256':hashlib.sha256(raw).hexdigest(),
        'tsv_bytes':len(tsv),'tsv_sha256':hashlib.sha256(tsv).hexdigest(),'dump_date':None,
        'transcludability_note':'Missing API trans flags are represented as false'}
    put(capture/'interwiki-map.raw.json',raw)
    put(capture/'interwiki-map.tsv',tsv)
    document(capture/'interwiki-map.provenance.json',provenance)
    return count


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--manifest',type=Path,required=True)
    p.add_argument('--downloads',type=Path,required=True)
    p.add_argument('--scratch',type=Path,required=True)
    p.add_argument('--project',type=Path,default=Path('.'))
    p.add_argument('--category-tree',action='store_true')
    p.add_argument('--wikis',nargs='*')
    args=p.parse_args()
    manifest_binding=file_binding(args.manifest)
    manifest=json.loads(args.manifest.read_text())
    roots=manifest['auxiliary_capture_roots']
    scripts=[Path(__file__),Path(stats.__file__),Path(tree.__file__),Path(__file__).with_name('download_wiktionaries.py')]
    producer={path.name:sha(path) for path in scripts}
    args.scratch.mkdir(parents=True,exist_ok=True)
    results=[]
    failures=[]
    for wiki,raw_root in sorted(roots.items()):
        if args.wikis and wiki not in args.wikis:continue
        start=time.monotonic()
        result={'wiki':wiki,'status':'failed'}
        try:
            if Path(raw_root).is_absolute() or '..' in Path(raw_root).parts:raise ValueError('Unsafe capture root')
            capture=args.project/raw_root
            parent = capture/'capture.complete.json'
            bindings = {args.manifest:manifest_binding, parent:file_binding(parent)}
            record=json.loads(parent.read_text())
            date=record['date']
            if record['wiki']!=wiki:raise ValueError('Capture identity mismatch')
            xml=capture/'dump-siteinfo.xml'
            require_selected_xml(record, manifest['files'])
            bindings[xml] = file_binding(xml)
            header_sha = checked_header(xml, record)
            category_source,category_record=verify_sql(manifest,args.downloads,wiki,date,'category', bindings=bindings)
            output=capture/'category-stats.tsv';provenance=capture/'category-stats.manifest.json'
            if not output.exists() and not provenance.exists():
                stats.build(SimpleNamespace(category_sql=category_source,download_manifest=args.manifest,wiki=wiki,date=date,output=output,output_manifest=provenance))
            stats_files = (output, provenance)
            bindings.update((path,file_binding(path)) for path in stats_files)
            result['category_rows'], stats_artifacts = checked_category_stats(output, provenance, category_source, category_record, producer)
            result['interwiki_rows']=interwiki(capture,record)
            if args.category_tree:
                sources={};paths={}
                for table in ('page','linktarget','categorylinks'):
                    paths[table],sources[table]=verify_sql(manifest,args.downloads,wiki,date,table, bindings=bindings)
                output=capture/'category-tree.tsv';provenance=capture/'category-tree.manifest.json'
                expected={'wiki':wiki,'date':date,'sources':sources,'dump_siteinfo_sha256':header_sha,'producer':producer,
                    'ordering_policy':'target,kind,sortkey,from_id; first 200 per main/pages scope'}
                if output.exists() or provenance.exists():
                    bindings.update((path, file_binding(path)) for path in (output, provenance))
                    measured = checked_tree_receipt(output, provenance, expected)
                else:
                    if shutil.disk_usage(args.scratch).free<4*1024**3:raise ValueError('Insufficient scratch disk headroom')
                    scratch=args.scratch/(wiki+'-'+date)
                    scratch.mkdir(exist_ok=False)
                    database=scratch/'category-tree.sqlite'
                    temporary=scratch/'category-tree.tsv'
                    subprocess.run([sys.executable,'-B',str(Path(tree.__file__)),
                        '--xml',str(xml),'--page',str(paths['page']),'--linktarget',str(paths['linktarget']),
                        '--categorylinks',str(paths['categorylinks']),'--database',str(database),'--output',str(temporary)],check=True)
                    db=sqlite3.connect('file:'+str(database)+'?mode=ro',uri=True)
                    try:expected['input_rows']={name:db.execute('SELECT count(*) FROM '+name).fetchone()[0] for name in ('pages','targets','links')}
                    finally:db.close()
                    before = file_binding(temporary)
                    measured = measure_category_tree(temporary)
                    if file_binding(temporary) != before:
                        raise ValueError('Category tree changed during verification')
                    expected.update(measured)
                    if {path.name:sha(path) for path in scripts}!=producer:raise ValueError('Producer changed during generation')
                    # Publish a completed derived file, then provenance. Discovery
                    # must require the pair; an orphan is never a reusable success.
                    os.replace(temporary,output)
                    bindings[output] = file_binding(output)
                    # rename changes ctime, not the measured inode, size or mtime.
                    if bindings[output][-1][:-1] != before[-1][:-1]:
                        raise ValueError('Category tree changed during publication')
                    document(provenance,expected)
                    bindings[provenance] = file_binding(provenance)
                    database.unlink()
                    scratch.rmdir()
                result['category_tree_scope_rows'] = measured['scope_rows']
            if {path.name:sha(path) for path in scripts}!=producer:raise ValueError('Producer changed during generation')
            marker={'wiki':wiki,'date':date,'producer':producer,'category_tree':args.category_tree,
                    'artifacts':{**stats_artifacts, **{name:sha(capture/name) for name in ('interwiki-map.tsv','interwiki-map.raw.json','interwiki-map.provenance.json')}}}
            if args.category_tree:
                marker['artifacts'].update({output.name:measured['output_sha256'], provenance.name:sha(provenance)})
            completion = capture/('auxiliary-all.complete.json' if args.category_tree else 'auxiliary-basic.complete.json')
            if completion.exists():
                prior = json.loads(completion.read_bytes())
                if compatible_producer(prior.get('producer'), producer):
                    marker['producer'] = prior['producer']
            for path, before in bindings.items():
                if file_binding(path) != before:
                    raise ValueError(f'Selected auxiliary input changed during preparation: {path.name}')
            document(completion, marker)
            result['status']='complete'
        except Exception as error:
            result['error']=str(error);failures.append(wiki)
        result['seconds']=round(time.monotonic()-start,3)
        results.append(result)
        print(json.dumps(result),flush=True)
    report={'producer':producer,'requested':len(results),'complete':sum(r['status']=='complete' for r in results),'failed':failures,'results':results}
    document(args.scratch/('all-results.json' if args.category_tree else 'basic-results.json'),report)
    if failures:raise SystemExit(f'{len(failures)} auxiliary editions failed')

if __name__=='__main__':main()

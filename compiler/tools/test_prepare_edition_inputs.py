import bz2
import contextlib
import gzip
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from category_tree_snapshot_test import sql_dump
import prepare_edition_inputs as prep


class EditionInputsTests(unittest.TestCase):
    def setUp(self):
        scratch = prep.PROJECT / '.tmp'
        scratch.mkdir(exist_ok=True)
        self.work = Path(self.enterContext(tempfile.TemporaryDirectory(dir=scratch)))
        self.wiki, self.date = 'testwiktionary', '20260701'
        self.downloads = self.work / 'inputs'
        self.output = self.work / 'metadata'
        self.root = self.output / self.wiki / self.date
        self.source = self.downloads / self.wiki / self.date
        self.source.mkdir(parents=True)
        self.primary = self.work / 'review'
        self.primary.mkdir()
        pins = {}
        for leaf in prep.info.SOURCE_PINS:
            (self.primary / leaf).write_text(leaf)
            pins[leaf] = prep.auxiliary.sha(self.primary / leaf)
        self.enterContext(patch.object(prep.info, 'SOURCE_PINS', pins))
        self.enterContext(patch('urllib.request.urlopen', side_effect=AssertionError('Unexpected HTTP')))
        self.enterContext(patch.dict(prep.os.environ))
        self.enterContext(patch.object(tempfile, 'tempdir', tempfile.tempdir))
        self.make_inputs()
        self.fetch = self.enterContext(patch.object(prep.dumps, 'fetch', return_value=json.dumps(self.api)))
        defaults = {'query': {'general': dict(self.api['query']['general'], time='2026-08-01T00:00:00Z',
                                             thumblimits={'0': 220}, **{'git-hash': prep.info.CORE}),
                              'statistics': dict.fromkeys(prep.info.FIELDS.values(), 1),
                              'defaultoptions': {'thumbsize': 0}}}
        self.http = self.enterContext(patch.object(prep.evidence, 'get_response',
                                                   return_value=(200, {}, json.dumps(defaults).encode())))
        # SQL ImageInfo has its own API and tuple verification suite.
        self.figure = self.enterContext(patch.object(prep.figures, 'prepare_for_build', return_value={}))

    def test_dated_project_rename_requires_paired_live_aliases(self):
        api = self.api['query']
        api['general']['wikiid'] = 'madwiktionary'
        inventory = list(api['namespaces'].values())
        for ns, prefix, canonical in ((4, '', 'Project'), (5, "Pakanḍhâ'ânna ", 'Project talk')):
            row = dict(id=ns, name=prefix + "Wikioca'", canonical=canonical, case='case-sensitive')
            api['namespaces'][str(ns)] = row
            inventory.append(dict(row, name=prefix + 'Wikikamus'))
            api['namespacealiases'].append(dict(id=ns, alias=prefix + 'Wikikamus'))
        def render(date='20261001'):
            return prep.namespaces.render('madwiktionary', date, api, inventory)
        data, roles = render()
        self.assertEqual(roles['4']['name'], 'Wikikamus')
        self.assertIn(b"Wikioca'", data)
        self.assertEqual(api['namespaces']['4']['name'], "Wikioca'")
        with self.assertRaises(ValueError): render('20260901')
        api['namespaces']['4']['case'] = 'first-letter'
        with self.assertRaises(ValueError): render()
        api['namespaces']['4']['case'] = 'case-sensitive'
        api['namespacealiases'].pop()
        with self.assertRaises(ValueError): render()

    def make_inputs(self):
        ns = {str(key): dict(id=key, name=name, canonical=name, case='case-sensitive')
              for key, name in ((0, ''), (10, 'Template'), (14, 'Category'))}
        self.api = {'query': dict(general=dict(wikiid=self.wiki, lang='en', server='//test.wiktionary.org'),
                                  namespaces=ns, namespacealiases=[],
                                  interwikimap=[dict(prefix='w', url='https://example.org/wiki/$1')])}
        rows = ''.join(f'<namespace key="{key}" case="case-sensitive">{row["name"]}</namespace>'
                       for key, row in ns.items())
        xml = f'<mediawiki><siteinfo><dbname>{self.wiki}</dbname><namespaces>{rows}</namespaces></siteinfo></mediawiki>'
        tables = {'category': (('cat_id', 'cat_title', 'cat_pages', 'cat_subcats', 'cat_files'), (1, b'Parent', 1, 0, 0)),
                  'page': (('page_id', 'page_namespace', 'page_title'), (1, 0, b'Word')),
                  'linktarget': (('lt_id', 'lt_namespace', 'lt_title'), (10, 14, b'Parent')),
                  'categorylinks': (('cl_from', 'cl_sortkey', 'cl_type', 'cl_target_id'), (1, b'KEY', b'page', 10))}
        jobs = {}
        for job in prep.dumps.JOBS:
            table = prep.dumps.SQL_TABLES.get(job)
            member = table + '.sql.gz' if table else 'pages-meta-current.xml.bz2'
            path = self.source / f'{self.wiki}-{self.date}-{member}'
            if table in tables:
                columns, record = tables[table]
                sql_dump(path, table, columns, [record])
            elif table:
                path.write_bytes(gzip.compress(b'-- unused'))
            else:
                path.write_bytes(bz2.compress(xml.encode()))
                self.xml = path
            raw = path.read_bytes()
            row = dict(url=f'/{self.wiki}/{self.date}/{path.name}', size=len(raw), sha1=hashlib.sha1(raw).hexdigest())
            jobs[job] = dict(status='done', files={path.name: row})
        self.status = self.source / prep.STATUS
        self.status.write_text(json.dumps(dict(jobs=jobs)))
        files = prep.dumps.files_from_status(self.wiki, self.date, prep.dumps.JOBS, jobs)
        text = '# wikidict-language-registry-v2\n# content-language\ten\n# mediawiki\nen\tEnglish\ten\n# iso-639-3\neng\tEnglish\teng\n'
        reg = prep.dumps.write_language_registry(self.downloads, self.wiki, self.date,
                                                 prep.dumps.append_reviewed_language_aliases(text), 'en')
        self.manifest = self.downloads / 'manifest.json'
        self.manifest.write_text(json.dumps(dict(files=files, dump_jobs=prep.dumps.JOBS, language_registries=[reg])))
        self.digest = prep.auxiliary.sha(self.manifest)

    def run_cli(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            prep.main([str(self.downloads), self.wiki, self.digest, '--output', str(self.output),
                       '--primary-sources', str(self.primary)])
        return json.loads(output.getvalue().splitlines()[-1])

    def test_reuse_verified_pre_rename_registry_without_rewriting_provenance(self):
        self.run_cli()
        path = self.root / 'namespace-registry.manifest.json'
        prior = json.loads(path.read_text())
        prior['generator_sha256'] = '31986aee35996a443f9d56c1b618d878030f832638aabb51bfd3cdc41addd5ef'
        path.write_text(json.dumps(prior))
        self.assertEqual(prep.namespaces.build(self.root), prior)
        self.assertEqual(path.read_text(), json.dumps(prior))
        for field in ('output_sha256', 'generator_sha256', 'semantic_policy_sha256'):
            path.write_text(json.dumps(dict(prior, **{field: '0' * 64})))
            with self.assertRaisesRegex(ValueError, 'provenance differs'):
                prep.namespaces.build(self.root)

    def test_offline_replay_and_builder_flags(self):
        flags = self.run_cli()
        options = dict(zip(flags[::2], flags[1::2], strict=True))
        self.assertEqual(options['--input-manifest-sha256'], self.digest)
        self.assertEqual(prep.auxiliary.sha(self.manifest), self.digest)
        for role in ('namespace-registry', 'site-info', 'category-stats', 'category-tree', 'interwiki-map'):
            path = prep.PROJECT / options[f'--{role}-snapshot']
            self.assertTrue(path.is_relative_to(self.root) and path.is_file())
        self.assertTrue((self.root / 'auxiliary-all.complete.json').is_file())
        self.assertTrue(self.figure.call_args.kwargs['network'])
        (self.root / 'figure-inputs').mkdir()
        (self.root / 'figure-inputs' / prep.figures.COMPLETE).touch()
        self.assertEqual(self.run_cli(), flags)
        self.assertFalse(self.figure.call_args.kwargs['network'])
        self.fetch.assert_called_once()
        self.assertEqual(self.http.call_count, 2)
        site = prep.PROJECT / options['--site-info-snapshot']
        self.assertEqual(json.loads(site.read_bytes())['profile'], prep.info.PROFILE)
        defaults = self.root / 'figure-defaults' / prep.info.SNAPSHOT
        self.assertEqual(json.loads(defaults.read_bytes())['profile'], prep.info.FIGURE_PROFILE)
        self.assertEqual(self.figure.call_args.args[3], self.downloads)
        (self.root / prep.HEADER).write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'capture artifact'):
            self.run_cli()
        self.fetch.assert_called_once()

    def test_mismatched_manifest_and_dump_fail_before_fetch(self):
        before = self.digest
        self.digest = '0' * 64
        with self.assertRaisesRegex(ValueError, 'authentication'):
            self.run_cli()
        self.digest = before
        self.xml.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'Unverified inputs'):
            self.run_cli()
        self.fetch.assert_not_called()

    def test_changed_status_and_missing_source_rejected_before_http(self):
        self.status.write_text('{"jobs":{}}')
        with self.assertRaisesRegex(ValueError, 'status differs'):
            self.run_cli()
        (self.primary / 'mw.site.lua').write_bytes(b'wrong')
        with self.assertRaisesRegex(ValueError, 'primary source bundle'):
            self.run_cli()
        self.fetch.assert_not_called()

    def test_unsafe_paths_are_rejected(self):
        for path in (self.downloads, self.source, self.primary, self.output):
            if not path.exists():
                path.mkdir()
            alias = self.work / ('alias-' + path.name)
            alias.symlink_to(path)
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'checkout-local'):
                prep.local(alias / 'child')
        self.root.mkdir(parents=True)
        (self.root / 'capture.complete.json').symlink_to(self.manifest)
        with self.assertRaisesRegex(ValueError, 'Unsafe metadata'):
            self.run_cli()
        self.fetch.assert_not_called()

    def test_missing_status_fetches_only_metadata_and_replays_without_fetch(self):
        status = self.status.read_text()
        self.status.unlink()
        self.fetch.side_effect = [status, json.dumps(self.api)]
        files = prep.dumps.select_manifest_files(json.loads(self.manifest.read_bytes()), [self.wiki])
        self.root.mkdir(parents=True)
        record = prep.namespace_capture(self.root, self.source, files)
        self.assertEqual(self.fetch.call_args_list[0].args,
                         (f'{prep.dumps.BASE}/{self.wiki}/{self.date}/dumpstatus.json',))
        self.assertEqual(self.fetch.call_args_list[1].args, (record['siteinfo_source_url'],))
        self.assertEqual(record, prep.namespace_capture(self.root, self.source, files))
        self.assertEqual(self.fetch.call_count, 2)
        (self.root / prep.STATUS).write_text('{}')
        with self.assertRaisesRegex(ValueError, 'capture artifact'):
            prep.namespace_capture(self.root, self.source, files)

    def test_uncommitted_header_is_preserved_without_refetch(self):
        self.root.mkdir(parents=True)
        pending = self.root / prep.HEADER
        pending.write_bytes(b'partial')
        with self.assertRaisesRegex(ValueError, 'Uncommitted'):
            self.run_cli()
        self.assertEqual(pending.read_bytes(), b'partial')
        self.fetch.assert_not_called()

    def test_crossed_api_namespace_does_not_publish(self):
        self.api['query']['general']['wikiid'] = 'otherwiktionary'
        self.fetch.return_value = json.dumps(self.api)
        with self.assertRaisesRegex(ValueError, 'Edition mismatch'):
            self.run_cli()
        self.assertFalse((self.root / prep.MARKER).exists())
        self.http.assert_not_called()

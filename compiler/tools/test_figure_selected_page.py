from argparse import Namespace
import copy
import gzip
import json
from pathlib import Path
import tempfile
import unittest
from urllib.parse import parse_qs, parse_qsl, urlsplit

import build_wiktionaries as builder
import prepare_figure_metadata as figure
import test_prepare_figure_files as figure_fixtures


class SelectedPageFigureTests(unittest.TestCase):
    setUp = figure_fixtures.FigureFileTests.setUp
    write_projection = figure_fixtures.FigureFileTests.write_projection
    inventory = figure_fixtures.FigureFileTests.inventory
    args = figure_fixtures.FigureFileTests.args
    response = figure_fixtures.FigureFileTests.response

    def selection(self, names):
        text = 'Original page\n' + '\n'.join('[[' + name + '|thumb|caption]]' for name in names)
        raw = text.encode()
        occurrences = []
        position = 0
        for name in names:
            token = ('[[' + name).encode()
            start = raw.index(token, position)
            end = start + len(token)
            occurrences.append(dict(start=start, end=end, file=name))
            position = end
        page = dict(wiki=self.wiki, date=self.date, page_id=1, revision_id=42,
                    title='Original', source_wikitext=text, source_sha256=figure.digest(raw),
                    occurrences=occurrences)
        path = self.root / 'selected-page.json'
        path.write_bytes(figure.encoded(page))
        return page, path

    def capture(self, capture_files=figure.capture_files):
        names = ['ملف:Example.svg', 'ملف:Missing.svg']
        args = self.args(links=('Example.svg', 'Missing.svg', 'Unselected.svg'))
        page, args.page_selection = self.selection(names)
        calls = []
        def transport(url, timeout):
            titles = parse_qs(urlsplit(url).query)['titles'][0].split('|')
            calls.append(titles)
            value = self.response(names[0])
            value['query']['pages'].append(dict(ns=6, title=names[1], missing=True, imagerepository=''))
            return 200, {}, figure.encoded(value)
        manifest = capture_files(args, transport=transport, sleep=lambda _: None)
        return args, page, calls, manifest

    def test_builder_completes_selected_capture_and_withholds_general_tuple_replay(self):
        args, page, calls, manifest = self.capture(builder.capture_figure_files)
        self.assertEqual(calls, [['ملف:Example.svg', 'ملف:Missing.svg']])
        self.assertEqual(manifest['coverage']['selected_page'],
                         dict(wiki=self.wiki, date=self.date, page_id=1, revision_id=42,
                              title='Original', source_sha256=page['source_sha256']))
        self.assertEqual(figure.verify(args.output), manifest)
        paths = {role: args.output / name for role, name in figure.output_roles(args.output).items()}
        with self.assertRaisesRegex(ValueError, 'requires its exact page identity'):
            builder.verified_figure_tuple(figure, paths, self.wiki, self.date)

    def test_actual_capture_replays_only_selected_positive_and_negative(self):
        args, page, calls, manifest = self.capture()
        self.assertEqual(calls, [['ملف:Example.svg', 'ملف:Missing.svg']])
        self.assertEqual(manifest['coverage']['files'], 2)
        self.assertEqual(manifest['coverage']['eligible'], 1)
        self.assertEqual(manifest['coverage']['missing'], 1)
        self.assertFalse(manifest['coverage']['file_inventory_complete'])
        self.assertFalse(manifest['coverage']['whole_edition_occurrence_coverage'])
        self.assertEqual(manifest['coverage']['selected_page']['source_sha256'], page['source_sha256'])
        self.assertEqual(figure.verify(args.output), manifest)
        inventory = figure.inventory_document(args.output / figure.INVENTORY)
        self.assertIn('ملف:Unselected.svg', inventory['catalogue']['titles'])
        self.assertNotIn('ملف:Unselected.svg', inventory['titles'])
        batches = list(figure.stream_values(args.output / figure.ROLES['figure-sizing-raw'], figure.RAW_STREAM_SCHEMA))
        expected = self.response('ملف:Example.svg')
        expected['query']['pages'].append(dict(ns=6, title='ملف:Missing.svg', missing=True, imagerepository=''))
        self.assertEqual(batches[1]['response'], figure.encoded(expected).decode())
        self.assertTrue((args.output / 'file-metadata.response-000001-01.receipt.json').is_file())
        paths = {role: args.output / name for role, name in {**figure.ROLES, 'file-metadata': figure.PROVIDER}.items()}
        identity = manifest['coverage']['selected_page']
        with self.assertRaisesRegex(ValueError, 'exact page identity'):
            figure.verify_tuple(paths, self.wiki, self.date)
        for field, value in [('page_id', 2), ('page_id', True), ('revision_id', 43), ('source_sha256', '0'*64)]:
            with self.subTest(field=field, value=value), self.assertRaisesRegex(ValueError, 'exact page identity'):
                figure.verify_tuple(paths, self.wiki, self.date, selected_page={**identity, field: value})
        verified = figure.verify_tuple(paths, self.wiki, self.date, selected_page=identity)
        self.assertEqual(verified['figure-sizing'][0]['coverage']['selected_page'], identity)
        geometry = {role: path for role, path in paths.items() if role in figure.ROLES}
        self.assertEqual(set(figure.verify_tuple(geometry, self.wiki, self.date, selected_page=identity)), set(figure.ROLES))
        with self.assertRaisesRegex(ValueError, 'exact page identity'):
            figure.verify_tuple(geometry, self.wiki, self.date)
        provider = args.output / figure.PROVIDER
        original = provider.read_bytes()
        provider.write_bytes(original + b'forged')
        with self.assertRaises(ValueError):
            figure.verify_tuple(geometry, self.wiki, self.date, selected_page=identity)
        provider.write_bytes(original)

    def test_page_hash_ranges_identity_and_catalogue_membership_refuse(self):
        args = self.args(links=('Example.svg',))
        catalogue = figure.selected_inventory(args, self.namespace.read_bytes())
        page, _ = self.selection(['ملف:Example.svg'])
        mutations = []
        for key, value in [('wiki', 'plwiktionary'), ('date', '20261002'), ('page_id', True),
                           ('revision_id', 0), ('title', ''), ('source_sha256', '0'*64),
                           ('source_wikitext', page['source_wikitext']+'!')]:
            bad = copy.deepcopy(page); bad[key] = value; mutations.append(bad)
        for key, value in [('start', True), ('end', 1), ('file', 'ملف:Foreign.svg')]:
            bad = copy.deepcopy(page); bad['occurrences'][0][key] = value; mutations.append(bad)
        for bad in mutations:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                figure.selected_page_inventory(catalogue, bad, self.namespace.read_bytes(), self.wiki, self.date)
        missing, _ = self.selection(['ملف:Absent.svg'])
        with self.assertRaisesRegex(ValueError, 'absent'):
            figure.selected_page_inventory(catalogue, missing, self.namespace.read_bytes(), self.wiki, self.date)

    def test_registered_file_prefix_keeps_literal_occurrences_and_one_query_key(self):
        args = self.args(links=('Example.svg',))
        namespace = self.namespace.read_bytes()
        catalogue = figure.selected_inventory(args, namespace)
        page, _ = self.selection(['File:Example.svg', 'ملف:Example.svg'])
        result = figure.selected_page_inventory(catalogue, page, namespace, self.wiki, self.date)
        self.assertEqual(result['titles'], ['ملف:Example.svg'])
        self.assertEqual(result['selected_page'], page)
        for title in (':File:Example.svg', 'Media:Example.svg', 'Template:Example.svg',
                      'File: Example.svg', 'File:Absent.svg'):
            with self.subTest(title=title), self.assertRaises(ValueError):
                other, _ = self.selection([title])
                figure.selected_page_inventory(catalogue, other, namespace, self.wiki, self.date)

    def test_authored_file_underscores_resolve_only_to_corresponding_catalogue_spaces(self):
        filename = 'Osthyvel 20050723 001.jpg'
        args = self.args(links=(filename.replace(' ', '_'),))
        namespace = self.namespace.read_bytes()
        catalogue = figure.selected_inventory(args, namespace)
        page, _ = self.selection(['File:Osthyvel_20050723_001.jpg', 'File:' + filename])
        selected = figure.selected_page_inventory(catalogue, page, namespace, self.wiki, self.date)
        self.assertEqual(selected['titles'], ['ملف:' + filename])
        self.assertEqual(selected['selected_page'], page)
        for title in ('File:_Osthyvel_20050723_001.jpg', 'File:Osthyvel__20050723_001.jpg',
                      'File:Osthyvel_20050723_002.jpg', 'Media:Osthyvel_20050723_001.jpg'):
            with self.subTest(title=title), self.assertRaises(ValueError):
                other, _ = self.selection([title])
                figure.selected_page_inventory(catalogue, other, namespace, self.wiki, self.date)

    def test_duplicate_occurrences_share_one_file_and_keep_source_order(self):
        args = self.args()
        catalogue = figure.selected_inventory(args, self.namespace.read_bytes())
        page, _ = self.selection(['ملف:Example.svg', 'ملف:Example.svg'])
        result = figure.selected_page_inventory(catalogue, page, self.namespace.read_bytes(), self.wiki, self.date)
        self.assertEqual(result['titles'], ['ملف:Example.svg'])
        self.assertEqual(len(result['selected_page']['occurrences']), 2)
        page['occurrences'].reverse()
        with self.assertRaises(ValueError):
            figure.selected_page_inventory(catalogue, page, self.namespace.read_bytes(), self.wiki, self.date)

    def test_catalogue_and_coverage_cannot_be_relabelled_full(self):
        args, _, _, manifest = self.capture()
        path = args.output / figure.INVENTORY
        original = path.read_bytes()
        changed = json.loads(original)
        changed['catalogue']['titles'].remove('ملف:Unselected.svg')
        path.write_bytes(figure.encoded(changed))
        with self.assertRaises(ValueError): figure.verify(args.output)
        path.write_bytes(original)
        path = args.output / figure.MANIFEST
        changed = copy.deepcopy(manifest)
        changed['coverage']['file_inventory_complete'] = True
        path.write_bytes(figure.encoded(changed))
        with self.assertRaises(ValueError): figure.verify(args.output, require_complete=False)

    def test_selected_page_rejects_query_log_widening_before_http(self):
        args = self.args()
        _, args.page_selection = self.selection(['ملف:Example.svg'])
        log = self.root / 'extra.log'; log.write_text('unrelated')
        args.log = [log]
        calls = []
        with self.assertRaisesRegex(ValueError, 'extra query logs'):
            figure.capture_files(args, transport=lambda *a: calls.append(a), sleep=lambda _: None)
        self.assertEqual(calls, [])
        self.assertFalse(args.output.exists())

    def test_real_transport_refusal_stays_failure_without_marker_or_retry(self):
        args = self.args()
        _, args.page_selection = self.selection(['ملف:Example.svg'])
        calls = []
        def transport(*a):
            calls.append(a)
            return 403, {'content-type': 'text/plain'}, b'Forbidden'
        with self.assertRaises(ValueError):
            figure.capture_files(args, transport=transport, sleep=lambda _: None)
        self.assertEqual(len(calls), 1)
        self.assertFalse((args.output / figure.COMPLETE).exists())
        receipt = json.loads((args.output / 'file-metadata.response-000001-01.receipt.json').read_bytes())
        self.assertEqual(receipt['status'], 403)
        self.assertFalse(receipt['accepted'])


class IgboSelectedPngTests(unittest.TestCase):
    wiki, date = 'igwiktionary', '20261001'
    title = 'Faịlụ:Letter from Aubrey Hall to Helen, 1935-12-24, p1.png'
    caption = 'Letter_from_Aubrey_Hall_to_Helen,_1935-12-24,_p1'
    testdata = Path(__file__).with_name('testdata')
    fixture = testdata / 'ig-selected-figure-png'
    defaults_fixture = testdata / 'ig-current-figure-defaults'

    def unpack(self, name):
        return gzip.decompress((self.fixture / (name + '.gz')).read_bytes())

    def source_profile(self, raw, registration):
        leaves = figure.decode(self.unpack('source-leaves.json'))
        return {**{role: leaves[name]['sha256'] for role, name in figure.FIGURE_SOURCE_FILES.items()},
                'kind': figure.FIGURE_PROFILE_V4, 'site_family': 'wikimedia-wiktionary',
                'handler_families': {'image/png': {'handler_class': 'MediaWiki\\Media\\PNGHandler',
                                                   'mediatype': 'BITMAP'}},
                'media_extensions': figure._figure_media_extensions(figure.decode(raw)),
                'site_raw_sha256': figure.digest(registration)}

    def defaults_capture(self, output, namespace_path):
        body = (self.defaults_fixture / 'site-info.01.raw.json').read_bytes()
        receipt = figure.decode((self.defaults_fixture / 'site-info.01.raw.json.http.json').read_bytes())
        self.assertEqual((len(body), figure.digest(body)), (receipt['bytes'], receipt['sha256']))
        args = Namespace(wiki=self.wiki, date=self.date, output=output,
                         namespace_registry=namespace_path, figure_defaults=True, delay=0, wall_seconds=30,
                         primary_sources=self.testdata / 'ab-site-statistics/normal-site-info',
                         primary_sources_prefix='site-info.source-')

        def offline_transport(url, _timeout):
            expected, actual = urlsplit(receipt['url']), urlsplit(url)
            self.assertEqual(actual._replace(query=''), expected._replace(query=''))
            self.assertEqual(sorted(parse_qsl(actual.query)), sorted(parse_qsl(expected.query)))
            return receipt['status'], receipt['headers'], body

        record = figure.site_info.capture(args, transport=offline_transport)
        self.assertEqual(record['core'], 'f74cd9c2a46b176e91f3d374c5860a1cc7942974')
        return figure.decode(body)['query']

    def test_retained_widthless_png_seals_only_the_exact_original_page(self):
        work = Path(self.enterContext(tempfile.TemporaryDirectory()))
        namespace_path = self.defaults_fixture / 'namespace-registry.tsv'
        namespace = namespace_path.read_bytes()
        defaults_query = self.defaults_capture(work / 'defaults', namespace_path)
        width = figure.site_info.figure_thumbnail_width(defaults_query)
        self.assertEqual(width, 250)
        raw = self.unpack('figure-imageinfo-250.raw.json')
        request = [{'canonical_file': self.title, 'format': 'thumbnail', 'width_px': width, 'height_px': None}]
        profile = self.source_profile(raw, raw)
        result = figure.figure_sizing_document(raw, namespace, self.wiki, self.date, request, profile, raw)
        record, = result['records']
        self.assertEqual((record['original_width'], record['original_height'], record['width_px']),
                         (3224, 4080, 250))
        self.assertEqual(record['file_sha1'], '42a2620cd86b078ad7db8b27ee5067d403c2172a')
        observed, = figure.decode(raw)['query']['pages'][0]['imageinfo']
        self.assertEqual((observed['thumbwidth'], observed['thumbheight']), (250, 316))
        oldid = self.unpack('oldid27612.html')
        self.assertIn(b'"wgRevisionId":27612', oldid)
        fragment, = [fragment for fragment in oldid.split(b'</figure>')
                     if fragment.endswith(('>' + self.caption + '</figcaption>').encode())]
        html = figure.ObservedFigureHTML()
        html.feed((b'<figure' + fragment.rsplit(b'<figure', 1)[1] + b'</figure>').decode())
        html.close()
        self.assertEqual(html.figures[0]['class'], 'mw-default-size')
        self.assertEqual((html.images[0]['width'], html.images[0]['height']), ('250', '316'))
        self.assertEqual(html.links[0]['href'], 'https://ig.wiktionary.org/wiki/' + self.title.replace(' ', '_'))

        sql = [self.fixture / f'{self.wiki}-{self.date}-{table}.sql.gz'
               for table in ('image', 'imagelinks', 'linktarget')]
        catalogue = figure.source_inventory(namespace, self.wiki, self.date, self.unpack('dumpstatus.json'), sql)
        self.assertEqual(len(catalogue['titles']), 5493)
        selected = figure.decode(self.unpack('selected-page.json'))
        body = selected['source_wikitext'].encode()
        self.assertEqual(body[23:139], ('[[File:' + self.title.split(':', 1)[1] +
                                       '|thumb|' + self.caption + ']]').encode())
        inventory = figure.selected_page_inventory(catalogue, selected, namespace, self.wiki, self.date)
        self.assertEqual(inventory['titles'], [self.title])
        projection = work / 'projection'
        projection.mkdir()
        requests_path = projection / figure.REQUESTS
        requests_path.write_bytes(figure.encoded(request))
        (projection / figure.INVENTORY).write_bytes(figure.encoded(inventory))
        (projection / 'oldid27612.html').write_bytes(oldid)
        for name in ('figure-imageinfo-250.raw.json.http.json', 'commons-at-cutoff.raw.json',
                     'commons-at-cutoff.raw.json.http.json'):
            (projection / name).write_bytes((self.fixture / name).read_bytes())
        authority = {'schema': figure.FIGURE_SIZING_SCHEMA + '.projection',
                     'temporal_scope': 'fresh-current-api-observation-not-historical-equivalence',
                     'inputs': {'api_response_sha256': figure.digest(raw),
                                'namespace_registry_sha256': figure.digest(namespace),
                                'requests_sha256': figure.digest(requests_path.read_bytes()),
                                'sources': figure.decode(self.unpack('source-leaves.json'))}}
        for key, role, member in (('raw', 'figure-sizing-raw', raw), ('site', 'figure-sizing-site', raw),
                                  ('output', 'figure-sizing', figure.encoded(result))):
            name = figure.ROLES[role]
            (projection / name).write_bytes(member)
            authority[key] = {'path': name, 'bytes': len(member), 'sha256': figure.digest(member)}
        (projection / figure.PROJECTION).write_bytes(figure.encoded(authority))
        output = work / 'figure-capture'
        manifest = figure.stage(Namespace(wiki=self.wiki, date=self.date, defaults=work / 'defaults',
                                          projection=projection, requests=requests_path, output=output))
        coverage = manifest['coverage']
        self.assertEqual((coverage['files'], coverage['occurrences']), (1, 1))
        self.assertFalse(coverage['whole_edition'])
        self.assertFalse(coverage['file_inventory_complete'])
        identity = dict(wiki=self.wiki, date=self.date, page_id=5930, revision_id=27612, title='Akwụkwọ ozi',
                        source_sha256='7bc66b5059f50fc32aaf3272e84d30e23c9d9daf2afffb39f42ad62ba5f0ffdc')
        self.assertEqual(coverage['selected_page'], identity)
        paths = {role: output / name for role, name in figure.ROLES.items()}
        verified = figure.verify_tuple(paths, self.wiki, self.date, selected_page=identity)
        self.assertEqual({role: result[0]['output_sha256'] for role, result in verified.items()},
                         manifest['outputs'])
        with self.assertRaisesRegex(ValueError, 'requires its exact page identity'):
            builder.validated_figure_tuple(paths, self.wiki, self.date)
        with self.assertRaisesRegex(ValueError, 'requires its exact page identity'):
            figure.verify_tuple(paths, self.wiki, self.date, selected_page={**identity, 'revision_id': 27613})
        with self.assertRaisesRegex(ValueError, 'cannot seed an unscoped file batch'):
            figure.retained_file_batch(output, self.wiki, self.date)
        (output / 'oldid27612.html').write_bytes(oldid.replace(b'height="316"', b'height="315"', 1))
        with self.assertRaisesRegex(ValueError, 'Igbo PNG retained evidence differs: oldid27612.html'):
            figure.verify(output)

    def test_changed_axes_width_and_other_f74_edition_refuse(self):
        namespace = (self.defaults_fixture / 'namespace-registry.tsv').read_bytes()
        raw = self.unpack('figure-imageinfo-250.raw.json')
        request = {'canonical_file': self.title, 'format': 'thumbnail', 'width_px': 250, 'height_px': None}
        changed = figure.decode(raw)
        changed['query']['pages'][0]['imageinfo'][0]['thumbheight'] = 315
        changed = figure.encoded(changed)
        dv = (self.testdata / 'dv-site-statistics/site/site-info.01.raw.json').read_bytes()
        self.assertEqual(figure.decode(dv)['query']['general']['git-hash'],
                         figure.decode(raw)['query']['general']['git-hash'])
        for name, axes, registration, requested in (
            ('axes', changed, changed, request),
            ('width', raw, raw, {**request, 'width_px': 200}),
            ('registration', raw, dv, request),
        ):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'Unreviewed Igbo selected PNG'):
                profile = self.source_profile(raw, registration)
                figure.figure_sizing_document(axes, namespace, self.wiki, self.date, [requested], profile,
                                              registration)
        with self.assertRaisesRegex(ValueError, 'Unreviewed figure sizing source core'):
            figure.figure_sizing_document(dv, namespace, 'dvwiktionary', self.date, [request],
                                          self.source_profile(raw, dv), dv)

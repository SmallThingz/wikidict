import hashlib
import io
import json
from contextlib import nullcontext
from pathlib import Path
import struct
import sys
import tempfile
import unittest
import urllib.error
import urllib.parse
from email.utils import formatdate
from unittest import mock
from types import SimpleNamespace

sys.dont_write_bytecode = True
from verify_wikimedia import (decode_reply, select_pages, source_at, render_signature,
                              unresolved_syntax, dependency_revisions, compare, request_payload, NativeWorker, API)


def sample_dump(wiki, text):
    prefix = f'<mediawiki><siteinfo><dbname>{wiki}</dbname></siteinfo><page><revision><text>'.encode()
    return len(prefix), prefix + text + b'</text></revision></page></mediawiki>'


def sample_oracle(wiki, text):
    def reply(**params):
        if params == dict(action='query', meta='siteinfo', siprop='general'):
            return {'query': {'general': {'wikiid': wiki}}}
        assert params['action'] == 'expandtemplates'
        return {'expandtemplates': {'wikitext': text}}
    return reply


class VerifyWikimediaTest(unittest.TestCase):
    def setUp(self):
        scratch = Path(__file__).resolve().parents[2] / '.tmp'
        scratch.mkdir(exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(dir=scratch)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_cached_expansion_has_to_belong_to_the_request_not_only_its_filename(self):
        api = API('https://fy.example.invalid/api', self.root, 0, 2, 'offline-test', language='fy')
        query = dict(action='expandtemplates',title='hûn',revid=1,text='{{wurd}}')
        response = {'expandtemplates':{'wikitext':'hûn'}}
        with mock.patch('verify_wikimedia.urllib.request.urlopen',return_value=self.api_response(response)) as fetch:
            self.assertEqual(api.call(**query),response)
            path, = self.root.glob('*.json')
            original = json.loads(path.read_bytes())
            for change in [dict(endpoint='https://en.example.invalid/api'),dict(params=None),
                           *(dict(params=dict(original['params'],**{key:value})) for key,value in
                             [('title','kat'),('revid',True),('revid',2),('uselang','en'),('text','{{kat}}')])]:
                with self.subTest(change=change):
                    raw = json.dumps(dict(original,**change)).encode()
                    path.write_bytes(raw)
                    with self.assertRaisesRegex(ValueError,'Cached API request identity'):
                        api.call(**query)
                    self.assertEqual(path.read_bytes(),raw)  # retain the conflicting evidence
            path.write_text(json.dumps(original,sort_keys=True))
            self.assertEqual(api.call(**query),response)
            fetch.assert_called_once()

    def test_endpoint_backoff_preserves_cached_checks_and_defers_other_cases(self):
        api = API('https://example.invalid/api', self.root, 0.5, 2, 'offline-test')
        ok = lambda: self.api_response({'ok': 1})
        unavailable = urllib.error.HTTPError(api.endpoint, 429, 'slow down', {'Retry-After': '90'}, io.BytesIO())
        with mock.patch('verify_wikimedia.time.monotonic', return_value=1000) as clock, \
                mock.patch('verify_wikimedia.time.sleep') as sleep, \
                mock.patch('verify_wikimedia.urllib.request.urlopen', side_effect=[ok(), unavailable, ok()]) as fetch:
            self.assertEqual(api.call(title='cached'), {'ok': 1})
            clock.return_value += 1
            with self.assertRaisesRegex(RuntimeError, '90.0s remaining'):
                api.call(title='first')
            self.assertEqual(api.call(title='cached'), {'ok': 1})
            clock.return_value += 45
            with self.assertRaisesRegex(RuntimeError, '45.0s remaining'):
                api.call(title='second')
            sleep.assert_not_called()
            self.assertEqual(fetch.call_count, 2)
            clock.return_value += 45
            self.assertEqual(api.call(title='second'), {'ok': 1})
            self.assertEqual(fetch.call_count, 3)

    def test_api_language_scopes_expansion_parsing_and_cached_results(self):
        endpoint = 'https://example.invalid/api'
        with mock.patch('verify_wikimedia.urllib.request.urlopen',
                        side_effect=lambda *args, **kwargs: self.api_response({'parse': {}})) as fetch:
            for language in ('fy', 'en', None):
                api = API(endpoint, self.root, 0, 2, 'offline-test', language)
                for action in ('expandtemplates', 'parse'):
                    api.call(action=action, title='hûn')
                    params = urllib.parse.parse_qs(fetch.call_args.args[0].data.decode())
                    self.assertEqual(params.get('uselang'), [language] if language else None)
            api.call(action='query', titles='hûn')
            self.assertNotIn('uselang', urllib.parse.parse_qs(fetch.call_args.args[0].data.decode()))
            english = API(endpoint, self.root, 0, 2, 'offline-test')
            english.call(action='parse', title='hûn')
            self.assertEqual(fetch.call_count, 7)

    @staticmethod
    def api_response(data, headers=None):
        response = io.BytesIO(json.dumps(data).encode())
        response.headers = headers or {}
        return response

    def test_maxlag_http_date_paces_the_next_request_from_response_time(self):
        api = API('https://example.invalid/api', self.root, 0.5, 2, 'offline-test')
        maxlag = self.api_response({'error': {'code': 'maxlag'}}, {'Retry-After': formatdate(1017, usegmt=True)})
        with mock.patch('verify_wikimedia.time.time', return_value=1000), \
                mock.patch('verify_wikimedia.time.monotonic', return_value=2000) as clock, \
                mock.patch('verify_wikimedia.time.sleep', side_effect=lambda delay: setattr(clock, 'return_value', clock.return_value + delay)) as sleep, \
                mock.patch('verify_wikimedia.urllib.request.urlopen', side_effect=[maxlag, self.api_response({'ok': 1})]):
            self.assertEqual(api.call(title='delayed'), {'ok': 1})
            sleep.assert_called_once_with(17)

    def test_last_error_still_defers_next_case(self):
        api = API('https://example.invalid/api', self.root, 0.5, 2, 'offline-test')
        errors = [urllib.error.HTTPError(api.endpoint, 503, 'busy', {'Retry-After': delay}, io.BytesIO())
                  for delay in ('0', '0', '120')]
        with mock.patch('verify_wikimedia.time.monotonic', return_value=1000), \
                mock.patch('verify_wikimedia.time.sleep'), \
                mock.patch('verify_wikimedia.urllib.request.urlopen', side_effect=errors) as fetch:
            with self.assertRaises(urllib.error.HTTPError):
                api.call(title='first')
            with self.assertRaisesRegex(RuntimeError, '120.0s remaining'):
                api.call(title='second')
            self.assertEqual(fetch.call_count, 3)

    def test_unrecognized_retry_after_prevents_another_request(self):
        api = API('https://example.invalid/api', self.root, 0.5, 2, 'offline-test')
        maxlag = self.api_response({'error': {'code': 'maxlag'}}, {'Retry-After': 'later'})
        with mock.patch('verify_wikimedia.urllib.request.urlopen', return_value=maxlag) as fetch:
            with self.assertRaisesRegex(ValueError, 'Unrecognized Retry-After'):
                api.call(title='first')
            with self.assertRaisesRegex(RuntimeError, 'deferred'):
                api.call(title='second')
            self.assertEqual(fetch.call_count, 1)

    def test_selected_identity_preserves_exact_binary_row_offset(self):
        index = self.root / 'index'
        header = b'# raw fixture\n\n'
        first = '0\t1\técole\t\t11\t21\ttime\tuser\twikitext\t0\t1\t0\n'.encode()
        second = b"1\t1\tAcara:Wikilatih Wikioca'\t\t8451\t32521\ttime\tuser\twikitext\t0\t1\t0"
        index.write_bytes(header + first + second)
        selected, targets, _, population = select_pages(index, 2, 42, ['école', "Acara:Wikilatih Wikioca'"])
        self.assertEqual(population, 2)
        self.assertEqual(selected[0]['index_offset'], len(header))
        exact = targets["Acara:Wikilatih Wikioca'"]
        self.assertEqual((exact['ordinal'], exact['index_offset'], exact['page_id'], exact['revision'], exact['namespace']),
                         (1, len(header + first), 8451, 32521, 0))
        self.assertEqual(index.read_bytes()[exact['index_offset']:], second)

    def test_raw_sampler_rejects_rows_and_layout_claims_the_whole_index_will_not_admit(self):
        from page_index_audit import MAX_LINE_BYTES, selected_index_census
        fixtures = Path(__file__).with_name('testdata')
        with (fixtures/'gv-regional-proper-nouns/dated-page-index.tsv').open('rb') as stream:
            row = stream.readline().removesuffix(b'\n')
        with (fixtures/'hsb-figure242/page-index.tsv').open('rb') as stream:
            streamed = stream.readline().removesuffix(b'\n')
        index = self.root/'index'
        for extra in (b'# dict-page-index-v4\tfuture\n', streamed+b'\r\n', b' \t\n', b'\r\n',
                      b'\n'+streamed+b'\n', b'#'+b'x'*(MAX_LINE_BYTES-1)+b'\n'):
            with self.subTest(prefix=extra[:40]):
                index.write_bytes(extra+row)
                with self.assertRaises(ValueError): selected_index_census(index)
                with self.assertRaises(ValueError): select_pages(index,0,1,[])
        # A real v3 first line is not raw: reject before consuming a data row.
        with self.assertRaisesRegex(ValueError,'Compressed page index unsupported'):
            select_pages(fixtures/'hsb-figure242/page-index.tsv',0,1,[])
        # Exactly the producer limit (including LF), an empty LF row, and an
        # unterminated final row are valid. Comments never acquire an ordinal.
        prefix = b'#'+b'x'*(MAX_LINE_BYTES-2)+b'\n\n'
        index.write_bytes(prefix+row)
        title = row.split(b'\t')[2].decode()
        target = select_pages(index,0,1,[title])[1][title]
        self.assertEqual((target['ordinal'],target['index_offset'],target['revision']),(0,len(prefix),2203))
        self.assertEqual(selected_index_census(index)['input_pages'],1)

    def test_sampling_cannot_bind_two_manx_pages_to_one_known_current_revision(self):
        index = self.root/'index'
        dated = Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        with dated.open('rb') as source:
            rows = [source.readline().rstrip(b'\n').split(b'\t') for _ in range(2)]
        self.assertEqual([r[4:6] for r in rows], [[b'17',b'2203'],[b'59',b'2245']])
        for revisions in ((b'2203',b'2245'),(b'2203',b'2203'),(b'0',b'0')):
            for r, rev in zip(rows,revisions): r[5]=rev
            index.write_bytes(b''.join(b'\t'.join(r)+b'\n' for r in rows))
            with self.subTest(revisions=revisions):
                if revisions==(b'2203',b'2203'):
                    with self.assertRaisesRegex(ValueError,'Duplicate producer current revision ID 2203'):
                        select_pages(index,0,42,[])
                else:
                    self.assertEqual(len(select_pages(index,0,42,[])[2]),2)

    def test_v5_request_serializes_selected_identity_and_fragment(self):
        page = dict(title="Acara:Wikilatih Wikioca'", ordinal=7, index_offset=123,
                    page_id=8451, revision=32521, namespace=0)
        payload = request_payload('root', 'dump.xml', 42, page, 'redirect tail')
        header = struct.unpack('<BqQQQQIIIII', payload[:61])
        self.assertEqual(header[:7], (5, 42, 7, 123, 8451, 32521, 0))
        self.assertEqual(header[7:], (4, 8, len(page['title'].encode()), 13))
        self.assertEqual(payload[61:], b'rootdump.xml' + page['title'].encode() + b'redirect tail')
        for key in ('index_offset', 'page_id', 'revision', 'namespace'):
            missing = dict(page)
            del missing[key]
            with self.assertRaises(KeyError):
                request_payload('root', 'dump', 42, missing, '')
        for key, value in (('index_offset', -1), ('revision', 2**64), ('namespace', 2**32)):
            with self.assertRaises(ValueError):
                request_payload('root', 'dump', 42, dict(page, **{key: value}), '')

    @staticmethod
    def timed(payload, cpu_ns):
        return b'\x85' + payload + struct.pack('<Q', cpu_ns)

    def worker_with(self, frames):
        worker = NativeWorker(None, None, None, 42, 1, None)
        worker.child = SimpleNamespace(stdout=object())
        pieces = []
        for frame in frames:
            pieces.extend((struct.pack('<I', len(frame)), frame))
        def transfer(pipe, size, writing, deadline):
            value = pieces.pop(0)
            self.assertFalse(writing)
            self.assertEqual(size, len(value))
            return value
        worker.transfer = transfer
        return worker

    def test_native_ready_handshake_is_once_per_child(self):
        success = b'\0' + struct.pack('<II', 1, 0) + b'\0x'
        worker = self.worker_with([self.timed(b'\3', 10), self.timed(success, 20), self.timed(success, 20)])
        self.assertEqual(worker.read_reply(1), ('x', ''))
        self.assertTrue(worker.ready_received)
        self.assertEqual(worker.last_reply_cpu_ns, 20)
        self.assertEqual(worker.read_reply(1), ('x', ''))
        with self.assertRaisesRegex(ValueError, 'before readiness'):
            self.worker_with([self.timed(success, 20)]).read_reply(1)
        with self.assertRaisesRegex(ValueError, 'Duplicate'):
            self.worker_with([self.timed(b'\3', 10), self.timed(b'\3', 20)]).read_reply(1)
        failure = b'\1' + struct.pack('<III', 6, 3, 0) + b'assetsbad'
        worker = self.worker_with([self.timed(failure, 5)])
        with self.assertRaisesRegex(RuntimeError, 'assets: bad'):
            worker.read_reply(1)
        self.assertEqual(worker.last_reply_cpu_ns, 5)
        self.assertFalse(worker.ready_received)

    def test_timed_envelope_rejects_legacy_truncation_and_regression(self):
        success = b'\0' + struct.pack('<II', 1, 0) + b'\0x'
        ready = self.timed(b'\3', 10)
        for bad in (b'\3', success, b'\x84' + ready[1:], ready[:-1], ready + b'x',
                    self.timed(b'\3x', 10), self.timed(b'\x85', 10)):
            with self.subTest(frame=bad):
                worker = self.worker_with([bad])
                with self.assertRaises(ValueError):
                    worker.read_reply(1)
                self.assertIsNone(worker.last_reply_cpu_ns)
        worker = self.worker_with([ready, self.timed(success, 9)])
        with self.assertRaisesRegex(ValueError, 'CPU stamp regressed'):
            worker.read_reply(1)
        self.assertIsNone(worker.last_reply_cpu_ns)
        for size in (0, 32 * 1024 * 1024 + 1):
            worker = self.worker_with([])
            worker.transfer = lambda *args: struct.pack('<I', size)
            with self.assertRaisesRegex(ValueError, 'reply length'):
                worker.read_reply(1)

    def test_timed_variants_preserve_metadata_errors_and_cpu(self):
        for tag, metadata in ((0, []), (4, [b'poem']), (5, [b'missing']), (6, [b'poem', b'missing'])):
            payload = bytes([tag]) + struct.pack('<II', 2, 3) + b'\0'
            payload += struct.pack('<' + 'I' * len(metadata), *map(len, metadata))
            payload += 'é字'.encode() + b''.join(metadata)
            worker = self.worker_with([self.timed(b'\3', 0), self.timed(payload, 2**64 - 1)])
            self.assertEqual(worker.read_reply(1), ('é', '字'))
            self.assertEqual(worker.last_reply_cpu_ns, 2**64 - 1)
            bad = self.worker_with([self.timed(b'\3', 0), self.timed(payload[:-1], 5)])
            with self.assertRaises(ValueError):
                bad.read_reply(1)
            self.assertIsNone(bad.last_reply_cpu_ns)
        for payload, message in ((b'\1' + struct.pack('<III', 6, 3, 6) + b'expandbaddetail', 'expand: bad: detail'),
                                 (b'\0' + struct.pack('<II', 1, 0) + b'\1x', 'Native expansion unverified')):
            worker = self.worker_with([self.timed(b'\3', 10), self.timed(payload, 15)])
            with self.assertRaisesRegex(RuntimeError, message):
                worker.read_reply(1)
            self.assertEqual(worker.last_reply_cpu_ns, 15)
        with self.assertRaisesRegex(ValueError, 'noncanonical'):
            self.worker_with([self.timed(b'\3', 0), self.timed(b'\2', 5)]).read_reply(1)

    def test_expand_keeps_deadline_identity_and_error_cleanup(self):
        page = dict(title='title', ordinal=7, index_offset=123, page_id=8451, revision=32521, namespace=0)
        success = b'\0' + struct.pack('<II', 1, 0) + b'\0x'
        worker = NativeWorker(Path('worker'), 'root', 'dump', 42, 2.5, None)
        child = mock.Mock()
        frames = [self.timed(b'\3', 10), self.timed(success, 20)]
        pieces = [piece for frame in frames for piece in (struct.pack('<I', len(frame)), frame)]
        expected = request_payload('root', 'dump', 42, page, 'exact source')
        def transfer(pipe, value, writing, deadline):
            self.assertEqual(deadline, 1002.5)
            if writing:
                self.assertIs(pipe, child.stdin)
                self.assertEqual(value, struct.pack('<I', len(expected)) + expected)
                return b''
            self.assertIs(pipe, child.stdout)
            piece = pieces.pop(0)
            self.assertEqual(len(piece), value)
            return piece
        worker.transfer = transfer
        with mock.patch('verify_wikimedia.subprocess.Popen', return_value=child) as popen, \
             mock.patch('verify_wikimedia.os.set_blocking'), \
             mock.patch('verify_wikimedia.time.monotonic', return_value=1000):
            self.assertEqual(worker.expand(page, 'exact source'), ('x', ''))
            self.assertEqual(popen.call_args.args, (['worker'],))
            self.assertEqual(worker.last_reply_cpu_ns, 20)
            worker.transfer = mock.Mock(side_effect=TimeoutError('deadline'))
            with self.assertRaisesRegex(TimeoutError, 'deadline'):
                worker.expand(page, 'exact source')
        child.kill.assert_called_once()
        child.wait.assert_called_once()
        child.stdin.close.assert_called_once()
        child.stdout.close.assert_called_once()
        self.assertIsNone(worker.child)
        self.assertFalse(worker.ready_received)
        self.assertIsNone(worker._child_cpu_ns)
        self.assertIsNone(worker.last_reply_cpu_ns)
        # A new child may start from a smaller cumulative CPU stamp.
        fresh = self.worker_with([self.timed(b'\3', 1), self.timed(success, 2)])
        worker.child, worker.transfer = fresh.child, fresh.transfer
        self.assertEqual(worker.read_reply(1), ('x', ''))
        self.assertEqual(worker.last_reply_cpu_ns, 2)

    def test_completed_failure_keeps_cpu_stamp_after_child_cleanup(self):
        failure = b'\1' + struct.pack('<III', 6, 3, 6) + b'expandbaddetail'
        worker = self.worker_with([self.timed(b'\3', 10), self.timed(failure, 15)])
        read = worker.transfer
        worker.transfer = lambda pipe, value, writing, deadline: b'' if writing else read(pipe, value, writing, deadline)
        child = mock.Mock()
        worker.child = child
        worker.root, worker.dump = 'root', 'dump'
        page = dict(title='title', ordinal=1, index_offset=10, page_id=2, revision=3, namespace=0)
        with self.assertRaisesRegex(RuntimeError, 'expand: bad: detail'):
            worker.expand(page, 'exact source')
        self.assertEqual(worker.last_reply_cpu_ns, 15)
        self.assertIsNone(worker._child_cpu_ns)
        self.assertFalse(worker.ready_received)
        child.kill.assert_called_once()
        child.wait.assert_called_once()
        with self.assertRaises(KeyError):
            worker.expand({}, 'source')
        self.assertIsNone(worker.last_reply_cpu_ns)

    def test_current_success_metadata_variants_keep_output_and_validate_lengths(self):
        for tag, metadata in ((4, [b'poem']), (5, [b'missing']), (6, [b'poem', b'missing'])):
            payload = bytes([tag]) + struct.pack('<II', 1, 0) + b'\0'
            payload += struct.pack('<' + 'I' * len(metadata), *map(len, metadata))
            payload += b'x' + b''.join(metadata)
            self.assertEqual(decode_reply(payload), ('x', ''))
            with self.assertRaises(ValueError):
                decode_reply(payload[:-1])
        with self.assertRaisesRegex(ValueError, 'metadata length'):
            decode_reply(b'\4' + struct.pack('<II', 1, 0) + b'\0' + struct.pack('<I', 0) + b'x')

    def test_protocol_lengths_errors_and_utf8(self):
        source, title = 'école'.encode(), '字'.encode()
        payload = b'\0' + struct.pack('<II', len(source), len(title)) + b'\0' + source + title
        self.assertEqual(decode_reply(payload), ('école', '字'))
        for bad in (b'', b'\2x', payload[:-1], payload + b'x',
                    payload[:9], payload[:9] + payload[10:],
                    payload[:9] + b'\2' + payload[10:]):
            with self.assertRaises(ValueError):
                decode_reply(bad)
        with self.assertRaisesRegex(RuntimeError, 'Native expansion unverified'):
            decode_reply(payload[:9] + b'\1' + payload[10:])
        with self.assertRaisesRegex(ValueError, 'noncanonical'):
            decode_reply(b'\2')
        with self.assertRaisesRegex(RuntimeError, 'expand: bad: detail'):
            decode_reply(b'\1' + struct.pack('<III', 6, 3, 6) + b'expandbaddetail')

    def test_sampling_is_reproducible_and_excludes_redirects_and_namespaces(self):
        index = self.root / 'index'
        lines = []
        for n in range(100):
            lines.append(f'0\t1\tword{n}\t\t{n+1}\t{100+n}\ttime\tuser\twikitext\t0\t1\t0\n')
        lines += ['0\t1\tredirect\ttarget\t101\t201\ttime\tuser\twikitext\t0\t1\t0\n',
                  '0\t1\tModule:M\t\t102\t202\ttime\tuser\tScribunto\t828\t1\t0\n']
        index.write_text(''.join(lines))
        a = select_pages(index, 10, 42, ['word99'])
        self.assertEqual(a, select_pages(index, 10, 42, ['word99']))
        self.assertEqual(a[3], 100)
        self.assertEqual(len(a[0]), 10)
        self.assertEqual(a[1]['word99']['ordinal'], 99)
        self.assertEqual(a[2]['Module:M'], 202)
        self.assertTrue(any(p['ordinal'] > 50 for p in a[0]))

    def test_differential_sample_refuses_a_different_api_database_before_expansion(self):
        from verify_wikimedia import main
        header = (Path(__file__).with_name('testdata')/'category-tree-siteinfo-element/dump-siteinfo.xml').read_bytes()
        self.assertEqual(hashlib.sha256(header).hexdigest(),'c1d4919428f2172ce5d497c56bfd767691954e2a436766efac73ebe93c40bf07')
        # Preserve the original Chinese siteinfo. The single controlled page
        # expands identically in the two API doubles; wording is not identity.
        prefix = (header[:header.index(b'</mediawiki>')] + b'<page><title>one</title><ns>0</ns><id>1</id>'
                  b'<revision><id>2</id><timestamp>T</timestamp><contributor><username>u</username></contributor>'
                  b'<model>wikitext</model><text>')
        dump = self.root/'dump.xml'
        dump.write_bytes(prefix+b'one</text></revision></page></mediawiki>')
        (self.root/'page-index.tsv').write_text(f'{len(prefix)}\t3\tone\t\t1\t2\tT\tu\twikitext\t0\t1\t0\n')
        (self.root/'manifest.jsonl').write_text('')
        for wiki, ok in [('zhwiktionary',True),('itwiktionary',False),(None,False)]:
            with self.subTest(wiki=wiki):
                calls = []
                def reply(**params):
                    calls.append(params)
                    if params['action']=='query':
                        return {'query':{'general':{} if wiki is None else {'wikiid':wiki}}}
                    return {'expandtemplates':{'wikitext':'one'}}
                report = self.root/str(wiki)
                argv = ['verify_wikimedia','--corpus-only','--root',str(self.root),'--dump',str(dump),
                        '--worker',str(dump),'--samples','1','--report',str(report),'--no-render']
                with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    api.return_value.call.side_effect=reply
                    worker.return_value.expand.return_value=('one','')
                    self.assertEqual(main(), 0 if ok else 1)
                    self.assertEqual(worker.call_count, int(ok))
                self.assertEqual(calls[0],{'action':'query','meta':'siteinfo','siprop':'general'})
                self.assertEqual([c['action'] for c in calls[1:]],['expandtemplates'] if ok else [])
                result=json.loads((report/'report.json').read_bytes())
                self.assertEqual(result['dump_database'],'zhwiktionary')
                self.assertEqual(result['oracle_database'],wiki)
                self.assertEqual(result['state'],'passed_sample' if ok else 'not_verified')
                self.assertEqual(bool(result['oracle_identity_error']),not ok)

    def test_corpus_only_uses_local_titles_and_refuses_empty_coverage(self):
        from verify_wikimedia import main

        title = 'hûn'
        source = '[[hûn]]'
        raw = source.encode()
        dump = self.root / 'dump.xml'
        offset, xml = sample_dump('fywiktionary', raw)
        dump.write_bytes(xml)
        (self.root / 'manifest.jsonl').write_text('')
        index = self.root / 'page-index.tsv'
        index.write_text(f'{offset}\t{len(raw)}\t{title}\t\t1643\t155355\tdate\tuser\twikitext\t0\t1\t0\n')
        for samples, titles, expected_count, expected_missing, status in [
            (1, [title, title], 1, [], 0),
            (0, [title], 1, [], 0),
            (1, ['absent'], 1, ['absent'], 1),
            (0, [], 0, [], 1),
        ]:
            with self.subTest(samples=samples, titles=titles):
                report = self.root / f'report-{samples}-{len(titles)}'
                argv = ['verify_wikimedia', '--corpus-only', '--uselang', 'fy', '--endpoint', 'https://fy.example.invalid/w/api.php',
                        '--root', str(self.root), '--dump', str(dump), '--worker', str(dump),
                        '--report', str(report), '--samples', str(samples)]
                for requested in titles:
                    argv.extend(['--title', requested])
                with mock.patch.object(sys, 'argv', argv), mock.patch('verify_wikimedia.API') as api, \
                        mock.patch('verify_wikimedia.NativeWorker') as worker, mock.patch('builtins.print'):
                    worker.return_value.expand.return_value = (source, '')
                    api.return_value.call.side_effect = sample_oracle('fywiktionary', source)
                    self.assertEqual(main(), status)
                    self.assertEqual(worker.return_value.expand.call_count, expected_count)
                    self.assertEqual(api.return_value.call.call_count, expected_count + bool(expected_count))
                result = json.loads((report / 'report.json').read_text())
                self.assertEqual(result['requested_titles'], list(dict.fromkeys(titles)))
                self.assertEqual(result['missing_targets'], expected_missing)
                self.assertEqual([case['page']['title'] for case in result['results']], [title] * expected_count)
                self.assertTrue(result['corpus_only'])
                self.assertEqual(result['api_language'], 'fy')

    def test_unavailable_or_nonwikitext_targets_cannot_pass_a_corpus_sample(self):
        from verify_wikimedia import main
        # This actual Manx page belongs to the dated source, but a wikitext
        # expansion comparison cannot qualify a stored JSON configuration.
        dated = (Path(__file__).parent / 'testdata/gv-regional-proper-nouns/dated-page-index.tsv').read_bytes()
        self.assertEqual(hashlib.sha256(dated).hexdigest(), 'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        config = 'MediaWiki:BabelConfig.json'
        row, = (line for line in dated.splitlines() if line.split(b'\t')[2:3] == [config.encode()])
        fields = row.split(b'\t')
        self.assertEqual((fields[5], fields[8], fields[10]), (b'14143', b'json', b'1'))
        # Controlled adjacent rows: an actual empty wikitext page and a
        # suppressed revision can share identical physical length/offset.
        index = self.root / 'page-index.tsv'
        # Retain the actual catalog identity, not its offset into a different
        # file. The controlled JSON text has the same XML-escape requirement.
        text = b'"&amp;"'
        offset, xml = sample_dump('gvwiktionary', text)
        config_row = b'\t'.join([str(offset).encode(), str(len(text)).encode(), *fields[2:]])
        end = offset + len(text)
        index.write_bytes(config_row + f'\n{end}\t0\tEmpty\t\t1\t10\tT\tu\twikitext\t0\t1\t0\n'.encode()
                          + f'{end}\t0\tWithheld\t\t2\t20\tT\tu\twikitext\t0\t0\t0\n'.encode())
        dump = self.root / 'dump.xml'
        dump.write_bytes(xml)
        (self.root / 'manifest.jsonl').write_text('')
        report = self.root / 'report'
        requested = [config, 'Withheld', 'Empty']
        argv = ['verify_wikimedia', '--corpus-only', '--root', str(self.root), '--dump', str(dump),
                '--worker', str(dump), '--report', str(report), '--samples', '1', '--no-render']
        for title in requested:
            argv.extend(['--title', title])
        with mock.patch.object(sys, 'argv', argv), mock.patch('verify_wikimedia.API') as api, \
                mock.patch('verify_wikimedia.NativeWorker') as worker, mock.patch('builtins.print'), \
                mock.patch('verify_wikimedia.source_at', wraps=source_at) as read:
            api.return_value.call.side_effect = sample_oracle('gvwiktionary', '')
            worker.return_value.expand.return_value = ('', '')
            self.assertEqual(main(), 1)
            self.assertEqual([c.args[1]['title'] for c in read.call_args_list], ['Empty'])
            self.assertEqual(worker.return_value.expand.call_count, 1)
            self.assertEqual(api.return_value.call.call_count, 2)
        result = json.loads((report / 'report.json').read_text())
        self.assertEqual(result['state'], 'not_verified')
        self.assertEqual(result['missing_targets'], [])
        self.assertEqual([(t['title'], t['revision'], t['reason']) for t in result['ineligible_targets']],
                         [(config, 14143, 'not_wikitext'), ('Withheld', 20, 'source_unavailable')])
        self.assertEqual([r['page']['title'] for r in result['results']], ['Empty'])

    def test_comparison_does_not_certify_inputs_replaced_after_selection(self):
        from verify_wikimedia import main
        offset, xml = sample_dump('testwiktionary', b'one')
        raw_index = f'# index\n\n{offset}\t3\tone\t\t1\t10\tT\tu\twikitext\t0\t1\t0\n'.encode()
        index = self.root / 'page-index.tsv'
        dump = self.root / 'dump.xml'
        exe = self.root / 'worker'
        exe.write_bytes(b'worker')
        (self.root / 'manifest.jsonl').write_text('')
        for event in ('index-before-comparison', 'dump-during-comparison', 'stable'):
            with self.subTest(event=event):
                index.write_bytes(raw_index)
                dump.write_bytes(xml)
                report = self.root / event
                argv = ['verify_wikimedia', '--corpus-only', '--root', str(self.root), '--dump', str(dump),
                        '--worker', str(exe), '--report', str(report), '--samples', '1', '--no-render']

                def read(*args, **kwargs):
                    source = source_at(*args, **kwargs)
                    if event == 'index-before-comparison':
                        new = self.root / 'replacement'
                        new.write_bytes(raw_index.replace(b'\t10\t', b'\t11\t'))
                        new.replace(index)
                    return source

                def expand(page, source):
                    if event == 'dump-during-comparison':
                        new = self.root / 'replacement'
                        new.write_bytes(xml.replace(b'>one<',b'>two<'))  # Same extent; old bytes still match the API double.
                        new.replace(dump)
                    return source, ''

                with mock.patch.object(sys, 'argv', argv), mock.patch('verify_wikimedia.API') as api, \
                        mock.patch('verify_wikimedia.NativeWorker') as worker, mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.source_at', side_effect=read):
                    worker.return_value.expand.side_effect = expand
                    api.return_value.call.side_effect = sample_oracle('testwiktionary', 'one')
                    if event == 'index-before-comparison':
                        with self.assertRaisesRegex(ValueError, 'changed before comparison.*index'):
                            main()
                        worker.assert_not_called()
                        api.assert_not_called()
                        self.assertFalse((report / 'report.json').exists())
                        continue
                    stable = event == 'stable'
                    self.assertEqual(main(), 0 if stable else 1)
                result = json.loads((report / 'report.json').read_bytes())
                self.assertEqual(result['state'], 'passed_sample' if stable else 'not_verified')
                self.assertEqual(result['changed_inputs'], [] if stable else ['dump'])
                self.assertEqual(result['index_sha256'], hashlib.sha256(raw_index).hexdigest())
                self.assertEqual(result['counts'], {'exact_match': 1})

    def test_unsampled_raw_extent_cannot_qualify_a_truncated_edition_dump(self):
        from verify_wikimedia import main
        data = Path(__file__).with_name('testdata')/'rw-current-figure'
        raw = (data/'failure-00000001-raw.wikitext').read_bytes()
        row = (data/'failure-00000001-index-row.tsv').read_bytes()
        capture = json.loads((data/'capture.json').read_bytes())
        self.assertEqual(hashlib.sha256(raw).hexdigest(), capture['raw_source']['sha256'])
        self.assertEqual(hashlib.sha256(row).hexdigest(), capture['index_row']['sha256'])
        dump = self.root/'dump.xml'
        offset, xml = sample_dump('rwwiktionary',raw)
        dump.write_bytes(xml)
        (self.root/'manifest.jsonl').write_text('')
        # Only the target Itumba will be read. A never-sampled talk page
        # still needs a physical coordinate in this raw dump.
        chosen = row.rstrip(b'\n').split(b'\t')
        chosen[0] = str(offset).encode()
        for n, (start, length, valid) in enumerate([(len(xml),0,True),(len(xml)-1,1,True),
                (len(xml),1,False),(len(xml)+1,0,False),(2**64-1,2**64-1,False)]):
            with self.subTest(start=start,length=length):
                tail = f'{start}\t{length}\tTalk:Itumba\t\t3\t4\tT\tu\twikitext\t1\t1\t0\n'.encode()
                (self.root/'page-index.tsv').write_bytes(b'\t'.join(chosen)+b'\n'+tail)
                report = self.root/f'report-{n}'
                argv = ['verify_wikimedia','--corpus-only','--samples','0','--title','Itumba','--no-render',
                        '--root',str(self.root),'--dump',str(dump),'--worker',str(dump),'--report',str(report)]
                with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    api.return_value.call.side_effect=sample_oracle('rwwiktionary',raw.decode())
                    worker.return_value.expand.return_value=(raw.decode(),'')
                    if valid:
                        self.assertEqual(main(),0)
                        evidence = json.loads((report/'report.json').read_bytes())
                        self.assertEqual(evidence['index_extents_checked'], 'all raw rows against dump size')
                        self.assertEqual(evidence['population'], 1)
                    else:
                        with self.assertRaisesRegex(ValueError,'extent.*ordinal 1'):
                            main()
                        api.assert_not_called()
                        worker.assert_not_called()

    def test_selected_raw_source_extent_must_fit_the_open_dump_before_reading(self):
        dump = self.root / 'dump.xml'
        dump.write_bytes(b'abc')
        # Zero bytes at EOF is legitimate, but zero bytes beyond EOF cannot
        # witness a real empty source. Refuse even a gigantic span before read().
        for offset, length in ((4, 0), (0, -1), (-1, 1), (1, 3), (0, 1 << 63)):
            with self.subTest(offset=offset, length=length), dump.open('rb') as stream:
                wrapped = mock.Mock(wraps=stream)
                source = mock.Mock(spec=Path)
                source.open.return_value = nullcontext(wrapped)
                with self.assertRaisesRegex(ValueError, 'source extent'):
                    source_at(source, dict(offset=offset, length=length, decode=False))
                wrapped.read.assert_not_called()
        self.assertEqual(source_at(dump, dict(offset=3, length=0, decode=False)), '')
        self.assertEqual(source_at(dump, dict(offset=1, length=2, decode=False)), 'bc')

    def test_selected_source_must_have_the_proved_decoded_revision_size(self):
        data = Path(__file__).with_name('testdata') / 'rw-current-figure'
        capture = json.loads((data / 'capture.json').read_bytes())
        index = self.root / 'index'
        row = (data / 'failure-00000001-index-row.tsv').read_bytes()
        self.assertEqual(hashlib.sha256(row).hexdigest(), capture['index_row']['sha256'])
        index.write_bytes(row)
        page, = select_pages(index, 1, 42, [])[0]
        # This is the retained diagnostic slice, not a reconstruction of the
        # whole XML file. Rebase its single read to the start of that slice.
        saved = data / 'failure-00000001-raw.wikitext'
        self.assertEqual(hashlib.sha256(saved.read_bytes()).hexdigest(), capture['raw_source']['sha256'])
        self.assertEqual(source_at(saved, {**page, 'offset': 0}).encode(), saved.read_bytes())
        fields = row.split(b'\t')
        fields[-1] = b'572'  # Extent is still fully in range and nonempty.
        index.write_bytes(b'\t'.join(fields))
        with self.assertRaisesRegex(ValueError, 'literal revision size at ordinal 0'):
            select_pages(index, 0, 42, [])  # even without sampling the bad row
        with self.assertRaisesRegex(ValueError, 'revision size'):
            source_at(saved, {**page, 'offset': 0, 'revision_size': 572})

        dump = self.root / 'dump.xml'
        raw = 'é&amp;amp;'.encode()
        dump.write_bytes(raw)
        fields[:2] = [b'0', str(len(raw)).encode()]
        fields[11] = b'1'
        for size in [b'7', b'6', b'0', None]:
            with self.subTest(size=size):
                index.write_bytes(b'\t'.join(fields[:12] if size is None else [*fields[:13], size]))
                page, = select_pages(index, 1, 42, [])[0]
                if size in (None, b'7'):
                    self.assertEqual(source_at(dump, page), 'é&amp;')
                else:
                    with self.assertRaisesRegex(ValueError, 'revision size'):
                        source_at(dump, page)

    def test_invalid_row_metadata_cannot_remove_a_page_from_the_sampling_population(self):
        data = Path(__file__).with_name('testdata') / 'rw-current-figure'
        original = (data / 'failure-00000001-index-row.tsv').read_bytes()
        proof = json.loads((data / 'capture.json').read_bytes())
        self.assertEqual(hashlib.sha256(original).hexdigest(), proof['index_row']['sha256'])
        fields = original.rstrip(b'\n').split(b'\t')
        index = self.root / 'page-index.tsv'
        # Both the legacy and size-proved layouts require the same core fields.
        # With sample size zero even this eligible row is never materialized.
        for width in (12, 14):
            index.write_bytes(b'\t'.join(fields[:width]))
            self.assertEqual(select_pages(index, 0, 42, [])[3], 1)
            for field, bad in ((2, b''), (6, b''), (8, b''), (10, b'?'), (11, b'2')):
                with self.subTest(width=width, field=field):
                    altered = fields[:width]
                    altered[field] = bad
                    index.write_bytes(b'\t'.join(altered))
                    with self.assertRaisesRegex(ValueError, 'ordinal 0'):
                        select_pages(index, 0, 42, [])

    def test_two_page_ids_cannot_supply_the_same_literal_module_name(self):
        from module_source_audit import read_module_inventory
        manifest=Path(__file__).with_name('testdata')/'it-nero227'/'manifest.jsonl'
        retained={r['page_id']:r for r in map(json.loads,manifest.read_bytes().splitlines())}
        base, peer=(retained[i] for i in (491823,491824))
        with tempfile.TemporaryDirectory() as td:
            selected=Path(td)/'manifest.jsonl'
            def check(title):
                selected.write_text(''.join(json.dumps(r)+'\n' for r in (base,dict(peer,title=title))))
                return read_module_inventory(selected)[0]
            self.assertEqual(len(check(peer['title'])),2)
            with self.assertRaisesRegex(ValueError,'Duplicate module title.*491824'):
                check(base['title'])

    def test_module_inventory_requires_unique_known_current_revisions(self):
        from module_source_audit import read_module_inventory
        fixture = Path(__file__).with_name('testdata')/'hsb-figure242/manifest.jsonl'
        with fixture.open('rb') as source:
            a, b = json.loads(next(source)), json.loads(next(source))
        self.assertEqual((a['page_id'], b['page_id']), (5846, 5847))
        self.assertNotEqual(a['revision_id'], b['revision_id'])
        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp)/'manifest.jsonl'
            def select(first, second):
                manifest.write_text(''.join(json.dumps(dict(row,revision_id=rev))+'\n'
                                            for row,rev in ((a,first),(b,second))))
                return read_module_inventory(manifest)[0]
            with self.assertRaisesRegex(ValueError,'Duplicate module current revision ID 18058'):
                select(a['revision_id'],a['revision_id'])
            self.assertEqual(len(select(a['revision_id'],b['revision_id'])),2)
            # Zero means unavailable for legacy rows, not a shared revision.
            self.assertEqual(len(select(0,0)),2)

    def test_upper_sorbian_retained_index_and_module_manifest_identify_the_same_dependencies(self):
        from verify_wikimedia import read_module_inventory, match_indexed_module
        fixture = Path(__file__).with_name('testdata')/'hsb-figure242'
        pending, digest = read_module_inventory(fixture/'manifest.jsonl')
        self.assertEqual(digest,'6a965cb71cfeb643488f4e35af830d689160848cb0e0659cc2542a77ce5c8cba')
        data = (fixture/'page-index.tsv').read_bytes()
        self.assertEqual(hashlib.sha256(data).hexdigest(),'bd4d46438ae01d1d97392d0b4026f66b0a735bca2f5fbdaed3720c87ad9ab0ce')
        header, *rows = data.splitlines()
        self.assertEqual(header,b'# dict-page-index-v3\tmultistream-zstd')
        self.assertEqual((len(rows), len(pending)), (7016,1212))
        # Metadata join only. Never interpret compressed coordinates as raw
        # XML offsets or materialize a second edition to exercise this case.
        for line in rows:
            fields = line.split(b'\t')
            if fields[10:12] == [b'828',b'1'] and fields[9] == b'Scribunto':
                match_indexed_module(pending,int(fields[5]),int(fields[6]),fields[3].decode())
        self.assertEqual(pending,{})

    def test_streamed_module_hash_preserves_one_decode_across_a_buffer_boundary(self):
        from verify_wikimedia import verify_module_extent
        prefix = b'-' * 65533
        raw = prefix + b'&amp;lt;\r\n&#x2713;'
        body = prefix + '&lt;\r\n✓'.encode()
        proof = len(body), hashlib.sha256(body).digest()
        verify_module_extent(io.BytesIO(b'X'+raw+b'Y'), 12, 1, len(raw), True, proof)
        for bad in [raw[:-1], raw.replace(b'&#x2713;', b'<b/>'), raw+b'!']:
            with self.subTest(tail=bad[-16:]), self.assertRaisesRegex(ValueError, '[Mm]odule'):
                verify_module_extent(io.BytesIO(bad), 12, 0, len(bad), True, proof)
        with self.assertRaisesRegex(ValueError, '[Mm]odule'):
            verify_module_extent(io.BytesIO(raw[:-1]), 12, 0, len(raw), True, proof)
        verify_module_extent(io.BytesIO(), 12, 0, 0, False, (0,hashlib.sha256(b'').digest()))

    def test_only_direct_export_page_fields_can_identify_a_raw_lookup_route(self):
        from raw_export_extents import export_extents, ExtentOwners
        prefix=b'<mediawiki version="0.11" xmlns="http://www.mediawiki.org/xml/export-0.11/"><page>'
        tail=b'<id>7</id><revision><id>8</id><timestamp>T</timestamp><model>wikitext</model><text/></revision></page></mediawiki>'
        def measure(fields):
            return export_extents(io.BytesIO(prefix+fields+tail),page_routes=True)
        title=b'<title> A&amp;amp; </title>'; ns=b'<ns>000</ns>'; redirect=b'<redirect title="B&amp;C"/>'
        # A secondary field neither owns nor shadows the direct route.
        actual=measure(title+ns+redirect+b'<extra><ns>123</ns><title>other</title></extra>')
        expected=ExtentOwners();expected.add(7,8,0,0);expected.add_route(7,0,b' A&amp; ',b'B&C')
        expected.add_context(7,8,b'wikitext',b'T',b'')
        self.assertEqual(actual.match(expected),0)
        for fields in (title,title+ns+ns,title+title+ns,title+ns+redirect+redirect,
                       ns+b'<title xmlns="urn:other">other</title>',title+ns+b'<redirect title=""/>',
                       b'<extra>'+title+b'</extra>'+ns,title+ns+b'<redirect title="Q"><x/></redirect>',
                       title+b'<ns>4294967296</ns>',ns+b'<title>x<extra/>y</title>'):
            with self.subTest(fields=fields), self.assertRaisesRegex(ValueError,'raw XML'):
                measure(fields)

    def test_raw_main_extent_boundaries_are_physical_not_decoded_character_counts(self):
        from raw_export_extents import export_extents, ExtentOwners
        head = b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
        # Large enough to straddle parser feeds. Quotes in the opening tag,
        # entities, multibyte UTF-8, and normalized CRLF change logical length.
        source = b'&amp;\r\n'+('é'*32769).encode()+b'&#x41;'
        prefix = head+b'<page><id>4</id><revision><id>92</id><text note="a>b">'
        tail = b'</text></revision></page>'
        extra = (b'<page><id>9</id><revision><id>2</id><text location="tt:9">external</text></revision></page>'
                 b'<page><id>6</id><revision><id>6</id><text bytes="0"/></revision></page>'
                 b'<page><id>8</id><revision><id>3</id><content><text>side</text></content></revision></page>')
        def scan(body):
            return export_extents(io.BytesIO(body+b'</mediawiki>'))
        owners = ExtentOwners()
        owners.add(4,92,len(prefix),len(source))
        for page_id,revision in [(9,2),(6,6),(8,3)]:
            owners.add(page_id,revision,0,0,has_source=page_id == 6)
        self.assertEqual(scan(prefix+source+tail+extra).match(owners),1)
        for content in (b'<!--ci-->x',b'<![CDATA[a&b]]>',b'<?pi x?>y'):
            expected=ExtentOwners(); expected.add(4,92,len(prefix),len(content))
            self.assertEqual(scan(prefix+content+tail).match(expected),1)
        for bad in (prefix.replace(b'<id>92</id>',b'<contributor><id>92</id></contributor>'),
                    prefix.replace(b'<id>4</id>',b'<id>4</id><id>9</id>'),
                    prefix.replace(b'<text note="a>b">',b'<text/><text>'),
                    prefix.replace(b'<id>92</id>',b'<id>0</id>')):
            with self.subTest(bad=bad[-64:]), self.assertRaisesRegex(ValueError,'raw XML'):
                scan(bad+source+tail)

    def test_different_pages_cannot_trade_equal_sized_raw_sources_before_sampling(self):
        from verify_wikimedia import main
        data = Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        raw = data.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        rows = [l.split(b'\t') for l in raw.splitlines() if l.split(b'\t')[4] in (b'1948',b'2792')]
        self.assertEqual([r[2] for r in rows],[b'aderyn', b'ocell'])
        # Retained real identities and lengths, controlled 80-byte bodies.
        # A secondary slot and contributor IDs must not supply coordinates.
        # This controlled XML adds a side slot to the original main-only
        # pages, so it cannot retain their optional single-slot size claim.
        rows = [r[:12] for r in rows]
        xml = bytearray(b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
                        b'<siteinfo><dbname>gvwiktionary</dbname></siteinfo>')
        for n,row in enumerate(rows):
            xml.extend(b'<page><title>'+row[2]+b'</title><ns>0</ns><id>'+row[4]+b'</id><revision><id>'+row[5]+b'</id>'
                       b'<timestamp>'+row[6]+b'</timestamp><contributor><username>'+row[7]+b'</username><id>9</id></contributor><content><text>'+b'S'*80+b'</text></content>'
                       b'<model>wikitext</model><format>text/x-wiki</format><text bytes="80" xml:space="preserve">')
            row[0]=str(len(xml)).encode(); xml.extend(bytes([65+n])*80+b'</text></revision></page>')
        dump=self.root/'dump.xml'; dump.write_bytes(xml+b'</mediawiki>')
        (self.root/'manifest.jsonl').write_text('')
        for label in ('swap','shift','right','reordered'):
            with self.subTest(label=label):
                pair=[r[:] for r in rows]
                if label=='swap': pair[0][0],pair[1][0]=pair[1][0],pair[0][0]
                if label=='shift': pair[1][0]=str(int(pair[1][0])-1).encode()
                if label=='reordered': pair.reverse()
                (self.root/'page-index.tsv').write_bytes(b''.join(b'\t'.join(r)+b'\n' for r in pair))
                report=self.root/label
                argv=['verify_wikimedia','--corpus-only','--samples','0','--title','aderyn','--no-render',
                      '--dump',str(dump),'--root',str(self.root),'--worker',str(dump),'--report',str(report)]
                with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    # Both comparison engines could agree on the SAME wrong
                    # reading. Even the other, unrequested row must be bound.
                    text = ('B' if label=='swap' else 'A')*80
                    worker.return_value.expand.return_value=(text,'')
                    api.return_value.call.side_effect=sample_oracle('gvwiktionary',text)
                    if label in ('swap','shift'):
                        with self.assertRaisesRegex(ValueError,'raw XML.*extent'):
                            main()
                        worker.assert_not_called(); api.assert_not_called()
                    else:
                        self.assertEqual(main(),0)
                        evidence=json.loads((report/'report.json').read_bytes())
                        self.assertEqual(evidence['raw_xml_extent_owners']['nonempty'],2)
                        if label=='right': proof=evidence['raw_xml_extent_owners']
                        else: self.assertEqual(evidence['raw_xml_extent_owners'],proof)

    def test_differential_cannot_credit_two_pages_using_one_current_revision(self):
        from verify_wikimedia import main
        # Only A is requested. The index has distinct revision IDs, but the
        # original XML assigns the same revision to B. Check the XML independently.
        dump=self.root/'dump.xml'
        head='<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>gvwiktionary</dbname></siteinfo>'
        pages=''.join(f'<page><title>{title}</title><ns>0</ns><id>{pid}</id><revision><id>12</id><timestamp>T</timestamp><model>wikitext</model><text>{title} body</text></revision></page>'
                      for pid,title in [(1,'A'),(2,'B')])
        raw=head+pages+'</mediawiki>'
        dump.write_text(raw)
        (self.root/'page-index.tsv').write_text(''.join(f'{raw.index(title+" body")}\t6\t{title}\t\t{pid}\t{11+pid}\tT\t\twikitext\t0\t1\t0\n'
                                                     for pid,title in [(1,'A'),(2,'B')]))
        (self.root/'manifest.jsonl').write_text('')
        argv=['verify_wikimedia','--corpus-only','--samples','0','--title','A','--no-render',
              '--dump',str(dump),'--root',str(self.root),'--worker',str(dump),'--report',str(self.root/'report')]
        with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
            with self.assertRaisesRegex(ValueError,'Duplicate raw XML current revision ID 12'):main()
            api.assert_not_called(); worker.assert_not_called()

    def test_differential_compares_unsampled_empty_source_owners_not_just_row_counts(self):
        from verify_wikimedia import main
        head='<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>gvwiktionary</dbname></siteinfo>'
        def page(i,slot):
            return f'<page><title>P{i}</title><ns>0</ns><id>{i}</id><revision><id>{i+10}</id><timestamp>T</timestamp><model>wikitext</model>{slot}</revision></page>'
        dump=self.root/'dump.xml'
        xml=head+page(1,'<text>read me</text>')+page(2,'<text/>')+page(3,'<text deleted="deleted"/>')+'</mediawiki>'
        dump.write_text(xml)
        (self.root/'manifest.jsonl').write_text('')
        for swapped in (True,False):
            rows=[(xml.index('read me'),7,True),(0,0,not swapped),(0,0,swapped)]
            (self.root/'page-index.tsv').write_text(''.join(f'{off}\t{size}\tP{i}\t\t{i}\t{i+10}\tT\t\twikitext\t0\t{int(stored)}\t0\n'
                for i,(off,size,stored) in enumerate(rows,1)))
            report=self.root/('bad' if swapped else 'good')
            argv=['verify_wikimedia','--corpus-only','--samples','0','--title','P1','--no-render',
                  '--dump',str(dump),'--root',str(self.root),'--worker',str(dump),'--report',str(report)]
            with self.subTest(swapped=swapped), mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                    mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                if swapped:
                    with self.assertRaisesRegex(ValueError,'raw XML source availability'):main()
                    api.assert_not_called(); worker.assert_not_called()
                else:
                    api.return_value.call.side_effect=sample_oracle('gvwiktionary','read me')
                    worker.return_value.expand.return_value=('read me','')
                    self.assertEqual(main(),0)
                    proof=json.loads((report/'report.json').read_bytes())['raw_xml_extent_owners']
                    self.assertEqual((proof['stored_empty_rows'],proof['unavailable_rows']),(1,1))

    def test_whole_revision_context_cannot_be_supplied_by_secondary_or_foreign_fields(self):
        from raw_export_extents import export_extents
        def scan(fields):
            raw = (b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><page>'
                   b'<title>p</title><ns>0</ns><id>1</id><revision><id>41</id>' + fields +
                   b'<text/></revision></page></mediawiki>')
            return export_extents(io.BytesIO(raw),page_routes=True)
        stamp=b'<timestamp>2026-01-02T00:00:00Z</timestamp>'
        model=b'<model>wikitext</model>'
        for bad in (stamp+b'<content>'+model+b'</content>', model+b'<contributor>'+stamp+b'</contributor>',
                    model+stamp+stamp, stamp+model+b'<model xmlns="urn:secondary">wikitext</model>',
                    stamp+b'<model>wiki<value/>text</model>',model+b'<timestamp/>'):
            with self.subTest(fields=bad), self.assertRaisesRegex(ValueError,'raw XML'):
                scan(bad)
        self.assertEqual(scan(stamp+b'<content><model>css</model></content>'+model).receipt(),
                         scan(stamp+b'<model>wiki&#116;ext</model>').receipt())

    def test_proven_single_main_wikitext_revision_checks_its_own_digest_before_sampling(self):
        from page_index_audit import selected_index_census
        from verify_wikimedia import main
        checksum = '30bagx6ajo2f5i8bomju4ncebdwta94'  # & + literal CRLF + xyz
        slot = f' sha1="{checksum}"'
        good = f'<sha1>{checksum}</sha1>'
        empty = '<sha1>phoiac9h4m842xq45sp7s6u21eteeq1</sha1>'
        dump,index=self.root/'dump.xml',self.root/'page-index.tsv'
        (self.root/'manifest.jsonl').write_bytes(b'')
        for mode,raw,attr,tag,claim,want in [
            ('revision-only',b'&amp;\r\nxyz','',good,True,1),
            ('both',b'&amp;\r\nxyz',slot,good,True,1),
            ('empty',b'','',empty,True,1),
            ('withheld-digest',b'&amp;\r\nxyz',slot,'<sha1 deleted="deleted"/>',True,0),
            ('absent-digest',b'&amp;\r\nxyz',slot,'',True,0),
            ('secondary-owner',b'&amp;\r\nxyz',slot,'<content><sha1>0</sha1></content><sha1>0</sha1>',False,0),
            ('slot-agrees-revision-does-not',b'&amp;\r\nxyz',slot,'<sha1>0</sha1>',True,-1),
            ('wrong-unsampled',b'&amp;\r\nxyZ','',good,True,-1),
            ('repeated',b'&amp;\r\nxyz',slot,good+good,True,-1),
            ('nested',b'&amp;\r\nxyz',slot,f'<sha1><x>{checksum}</x></sha1>',True,-1),
        ]:
            with self.subTest(mode=mode):
                xml=bytearray(b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>gvwiktionary</dbname></siteinfo>')
                rows=[]
                for pid,source,attrs,checksum_tag,proved in [(1,b'x','','',False),(2,raw,attr,tag,claim)]:
                    size=len(source.replace(b'&amp;',b'&'))
                    xml.extend(f'<page><title>P{pid}</title><ns>0</ns><id>{pid}</id><revision><id>{pid+8}</id><timestamp>T</timestamp><model>wikitext</model><format>text/x-wiki</format><text bytes="{size}" xml:space="preserve"{attrs}>'.encode())
                    extra=f'\tmw-export-0.11-single-main-wikitext-v1\t{size}' if proved else ''
                    rows.append(f"{len(xml)}\t{len(source)}\tP{pid}\t\t{pid}\t{pid+8}\tT\t\twikitext\t0\t1\t{int(b'&' in source)}{extra}\n")
                    xml.extend(source+b'</text>'+checksum_tag.encode()+b'</revision></page>')
                dump.write_bytes(xml+b'</mediawiki>');index.write_text(''.join(rows))
                with dump.open('rb') as stream:
                    if want>=0:
                        proof=selected_index_census(index,raw_dump=stream,whole_raw_export=True)['raw_xml_extent_owners']
                        self.assertEqual(proof.get('matched_single_main_revision_sha1_rows',0),want)
                        self.assertEqual(proof.get('matched_main_text_sha1_rows',0),int(bool(attr)))
                    else:
                        with self.assertRaisesRegex(ValueError,'revision SHA-1'):
                            selected_index_census(index,raw_dump=stream,whole_raw_export=True)
                if mode=='wrong-unsampled':
                    argv=['verify_wikimedia','--corpus-only','--samples','0','--title','P1','--no-render',
                          '--dump',str(dump),'--root',str(self.root),'--worker',str(dump),'--report',str(self.root/'sample')]
                    with mock.patch.object(sys,'argv',argv),mock.patch('builtins.print'),mock.patch('verify_wikimedia.API') as api, \
                            mock.patch('verify_wikimedia.NativeWorker') as worker:
                        with self.assertRaisesRegex(ValueError,'revision SHA-1'):main()
                        api.assert_not_called();worker.assert_not_called()

    def test_unsampled_size_claim_requires_its_own_export_main_slot(self):
        from page_index_audit import selected_index_census
        from verify_wikimedia import main
        envelope='<format>text/x-wiki</format><text bytes="1" xml:space="preserve">'
        # Identical payloads, except that the second page is entity encoded.
        # Even a true decoded count is not a Writer size proof on its own.
        variants={'matched':envelope, 'wrong-declared':envelope.replace('"1"', '"2"'),
                  'padded-size':envelope.replace('"1"', '"01"'),
                  'undeclared':envelope.replace(' bytes="1"',''),
                  'inherited-space':envelope.replace(' xml:space="preserve"',''),
                  'foreign-format':envelope.replace('<format>','<format xmlns="urn:other">'),
                  'duplicate-format':'<format>text/x-wiki</format>'+envelope,
                  'secondary':'<content><format>text/x-wiki</format></content>'+envelope,
                  'not-claimed':'<format>text/plain</format><text>',
                  'bad-format':envelope.replace('text/x-wiki','text/plain'),
                  'overflow':envelope.replace('"1"','"18446744073709551616"'),
                  'stored-empty':envelope.replace('"1"','"0"')}
        dump=self.root/'dump.xml'; index=self.root/'page-index.tsv'
        (self.root/'manifest.jsonl').write_bytes(b'')
        for mode,second in variants.items():
            with self.subTest(mode=mode):
                xml=bytearray(b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11" xml:space="preserve"><siteinfo><dbname>gvwiktionary</dbname></siteinfo>')
                rows=[]
                other=b'' if mode=='stored-empty' else b'&#120;'
                for pid,header,raw,claim in ((1,envelope,b'x',False),(1025,second,other,mode!='not-claimed')):
                    xml.extend(f'<page><title>P{pid}</title><ns>0</ns><id>{pid}</id><revision><id>{pid+8}</id><timestamp>T</timestamp><model>wikitext</model>{header}'.encode())
                    extra=f'\tmw-export-0.11-single-main-wikitext-v1\t{int(bool(raw))}' if claim else ''
                    rows.append(f"{len(xml)}\t{len(raw)}\tP{pid}\t\t{pid}\t{pid+8}\tT\t\twikitext\t0\t1\t{int(b'&' in raw)}{extra}\n")
                    xml.extend(raw+b'</text></revision></page>')
                dump.write_bytes(xml+b'</mediawiki>'); index.write_text(''.join(reversed(rows)))
                ok=mode in ('matched','not-claimed','stored-empty')
                with dump.open('rb') as stream:
                    if ok:
                        seen=selected_index_census(index,raw_dump=stream,whole_raw_export=True)
                        count=int(mode!='not-claimed')
                        self.assertEqual(seen['raw_revision_sizes_checked'],count)
                        self.assertEqual(seen['raw_xml_extent_owners'].get('matched_size_declarations',0),count)
                    else:
                        with self.assertRaisesRegex(ValueError,'raw XML revision size'):
                            selected_index_census(index,raw_dump=stream,whole_raw_export=True)
                report=self.root/mode
                argv=['verify_wikimedia','--corpus-only','--samples','0','--title','P1','--no-render',
                      '--dump',str(dump),'--root',str(self.root),'--worker',str(dump),'--report',str(report)]
                with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    if ok:
                        api.return_value.call.side_effect=sample_oracle('gvwiktionary','x')
                        worker.return_value.expand.return_value=('x','')
                        self.assertEqual(main(),0)
                    else:
                        with self.assertRaisesRegex(ValueError,'raw XML revision size'): main()
                        api.assert_not_called(); worker.assert_not_called()

    def test_in_range_revision_size_on_unselected_raw_page_must_match_writer_decode(self):
        from page_index_audit import selected_index_census
        from verify_wikimedia import main
        # P1 is the only comparison case. P2's escape crosses the decoder's
        # read boundary. XML newline normalization or a second HTML decode
        # would both produce the wrong length for the actual Writer input.
        prefix = b'x' * 65534
        literal = prefix + '&amp;\r\n💬'.encode()
        escaped = prefix + b'&amp;amp;\r\n&#x1F4AC;'
        size = len(literal)
        xml = bytearray(b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>gvwiktionary</dbname></siteinfo>')
        rows = []
        for key, raw, n in ((1,b'x',1), (2,escaped,size)):
            xml.extend(f'<page><title>P{key}</title><ns>0</ns><id>{key}</id><revision><id>{key+8}</id><timestamp>date</timestamp>'
                       f'<model>wikitext</model><format>text/x-wiki</format><text bytes="{n}" xml:space="preserve">'.encode())
            rows.append([str(len(xml)),str(len(raw)),f'P{key}','',str(key),str(key+8),'date','','wikitext','0','1',str(int(key==2)),
                         'mw-export-0.11-single-main-wikitext-v1',str(n)])
            xml.extend(raw+b'</text></revision></page>')
        dump=self.root/'dump.xml'; dump.write_bytes(xml+b'</mediawiki>')
        index=self.root/'page-index.tsv'
        (self.root/'manifest.jsonl').write_bytes(b'')
        for tag,flag,claim in [('correct','1',size),('normalized','1',size-1),('once-more','1',size-4),
                               ('literal','0',len(escaped))]:
            with self.subTest(tag=tag):
                rows[1][11],rows[1][13]=flag,str(claim)
                index.write_text(''.join('\t'.join(r)+'\n' for r in rows))
                with dump.open('rb') as f:
                    if tag=='correct':
                        self.assertEqual(selected_index_census(index,raw_dump=f,whole_raw_export=True)['input_pages'],2)
                    else:
                        with self.assertRaisesRegex(ValueError,'decode flag|decoded revision size'):
                            selected_index_census(index,raw_dump=f,whole_raw_export=True)
                argv=['verify_wikimedia','--corpus-only','--samples','0','--title','P1','--no-render','--dump',str(dump),
                      '--root',str(self.root),'--worker',str(dump),'--report',str(self.root/tag)]
                with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    if tag=='correct':
                        api.return_value.call.side_effect=sample_oracle('gvwiktionary','x')
                        worker.return_value.expand.return_value=('x','')
                        self.assertEqual(main(),0)
                    else:
                        with self.assertRaisesRegex(ValueError,'decode flag|decoded revision size'):main()
                        api.assert_not_called();worker.assert_not_called()

    def test_raw_revision_contributor_is_taken_only_from_the_current_revision(self):
        from raw_export_extents import export_extents, ExtentOwners
        head=b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><page><title>A</title><ns>0</ns><id>1</id><revision><id>2</id><timestamp>T</timestamp>'
        tail=b'<model>wikitext</model><text/></revision></page></mediawiki>'
        def scan(contributor):
            return export_extents(io.BytesIO(head+contributor+tail),page_routes=True)
        def wrap(fields):return b'<contributor>'+fields+b'</contributor>'
        for actor,user in [(b'',b''),(b'<contributor deleted="deleted"/>',b''),
                (wrap(b'<id>12</id>'),b''),(wrap(b'<username>A&amp;amp;B</username>'),b'A&amp;B'),
                (wrap(b'<ip>192.0.2.3</ip>'),b'192.0.2.3'),
                (wrap(b'<ip>192.0.2.3</ip><username/>'),b''),
                (b'<content>'+wrap(b'<username>side</username>')+b'</content>',b'')]:
            expected=ExtentOwners()
            expected.add(1,2,0,0);expected.add_route(1,0,b'A',b'');expected.add_context(1,2,b'wikitext',b'T',user)
            self.assertEqual(scan(actor).match(expected),0)
        for actor in (wrap(b'')+wrap(b''),wrap(b'<username/><username/>'),wrap(b'<ip/><ip/>'),
                wrap(b'<username xmlns="urn:other">foreign</username>'),wrap(b'<ip>not<x/>plain</ip>'),
                b'<contributor xmlns="urn:other"/>',b'<contributor deleted=""><username>withheld</username></contributor>'):
            with self.assertRaisesRegex(ValueError,'raw XML'):scan(actor)

    def test_unsampled_revision_context_must_match_before_comparing_other_dictionary_entries(self):
        from verify_wikimedia import main
        head = b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><siteinfo><dbname>gvwiktionary</dbname></siteinfo>'
        xml = bytearray(head)
        rows = []
        for page_id, model, ts in ((1,'wikitext','2020-07-20T17:56:24Z'), (2,'javascript','2008-01-01T00:00:00Z'),
                                   (3,'wikitext','2020-07-20T17:56:25Z')):
            actor,user = {1:('<contributor deleted="deleted"/>',''),
                          2:('<contributor><username>Bot&amp;amp;A</username><id>71</id></contributor>','Bot&amp;A'),
                          3:('<contributor><ip>192.0.2.3</ip></contributor>','192.0.2.3')}[page_id]
            xml.extend(f'<page><title>P{page_id}</title><ns>0</ns><id>{page_id}</id><revision><id>{page_id+8}</id>'
                       f'<timestamp>{ts}</timestamp>{actor}<content><model>NotMain</model></content><model>{model}</model><text>'.encode())
            rows.append([str(len(xml)),'1',f'P{page_id}','',str(page_id),str(page_id+8),ts,user,model,'0','1','0'])
            actor,user = {1:('<contributor deleted="deleted"/>',''),
                          2:('<contributor><username>Bot&amp;amp;A</username><id>71</id></contributor>','Bot&amp;A'),
                          3:('<contributor><ip>192.0.2.3</ip></contributor>','192.0.2.3')}[page_id]
            xml.extend(b'x</text></revision></page>')
        xml.extend(b'</mediawiki>')
        dump=self.root/'dump.xml'; dump.write_bytes(xml)
        (self.root/'manifest.jsonl').write_text('')
        # Same selected P1, same lexical population and bytes; only the
        # unsampled revisions exchange their parser, timestamp or contributor.
        for field in (8,6,7,None):
            with self.subTest(field=field):
                selected=[r[:] for r in rows]
                if field is not None:
                    selected[1][field],selected[2][field]=selected[2][field],selected[1][field]
                (self.root/'page-index.tsv').write_text(''.join('\t'.join(r)+'\n' for r in reversed(selected)))
                report=self.root/str(field)
                argv=['verify_wikimedia','--corpus-only','--samples','0','--title','P1','--no-render',
                      '--dump',str(dump),'--root',str(self.root),'--worker',str(dump),'--report',str(report)]
                with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    if field is None:
                        api.return_value.call.side_effect=sample_oracle('gvwiktionary','x')
                        worker.return_value.expand.return_value=('x','')
                        self.assertEqual(main(),0)
                        proof=json.loads((report/'report.json').read_bytes())['raw_xml_extent_owners']
                        self.assertEqual(proof['matched_revision_contexts'],3)
                    else:
                        with self.assertRaisesRegex(ValueError,'raw XML revision contributor' if field==7 else 'raw XML revision context'):main()
                        api.assert_not_called(); worker.assert_not_called()

    def test_module_source_identity_before_differential_sampling(self):
        from verify_wikimedia import main
        from xml.sax.saxutils import escape
        # Original Italian extractor rows and source, in a controlled raw XML
        # container. Not the Italian dump, a compiled module, or an API result.
        fixture = Path(__file__).with_name('testdata') / 'it-nero227'
        records = {r['page_id']:r for r in map(json.loads,(fixture/'manifest.jsonl').read_bytes().splitlines())}
        modules = [records[n] for n in (491823,491828)]
        self.assertEqual([r['sha256'] for r in modules],
            ['129f57d9c95edf65ba22406abc39875ec815ddde7366597c75c24c52e222058a',
             'edf06d9fc81809533d0561c16cd2e19125ef3e0dcf94e8d0b4182836ed63305a'])
        texts = [escape((fixture/r['path']).read_bytes().decode()).encode() for r in modules]
        dump = self.root/'dump.xml'
        lead = b'<mediawiki><siteinfo><dbname>itwiktionary</dbname></siteinfo>'
        body = bytearray(lead)
        def page(text):
            body.extend(b'<page><revision><text>'); start = len(body)
            body.extend(text); body.extend(b'</text></revision></page>')
            return start
        first = page(b'una')
        offsets = [page(text) for text in texts]
        body.extend(b'</mediawiki>')
        idx = [f"{start}\t{len(raw)}\t{r['title']}\t\t{r['page_id']}\t{r['revision_id']}\tT\tu\tScribunto\t828\t1\t{int(b'&' in raw)}\n"
               for start,raw,r in zip(offsets,texts,modules)]
        (self.root/'page-index.tsv').write_text(f'{first}\t3\tuna\t\t1\t2\tT\tu\twikitext\t0\t1\t0\n'+''.join(idx))
        for label in ('corrupt','ok','size','malformed','partial','legacy'):
            with self.subTest(label=label):
                data = body.copy()
                manifest = [dict(r) for r in modules]
                if label == 'corrupt':
                    # Change one letter in an unsampled dependency at the same
                    # size. All page IDs, timestamps, titles and offsets match.
                    i = data.index(b'local ',offsets[1]); data[i] = ord('L')
                if label == 'size': manifest[0]['bytes'] += 1
                if label == 'malformed': manifest[0]['sha256'] = 'not a digest'
                if label in ('partial','legacy'): del manifest[0]['bytes']
                if label == 'legacy': del manifest[0]['sha256']
                dump.write_bytes(data)
                (self.root/'manifest.jsonl').write_text(''.join(json.dumps(r)+'\n' for r in manifest))
                report=self.root/label
                argv=['verify_wikimedia','--corpus-only','--samples','1','--no-render','--root',str(self.root),
                      '--dump',str(dump),'--worker',str(dump),'--report',str(report)]
                with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    api.return_value.call.side_effect=sample_oracle('itwiktionary','una')
                    worker.return_value.expand.return_value=('una','')
                    if label not in ('ok','legacy'):
                        with self.assertRaisesRegex(ValueError,'[Mm]odule'):
                            main()
                        api.assert_not_called(); worker.assert_not_called()
                    else:
                        self.assertEqual(main(),0)
                        evidence=json.loads((report/'report.json').read_bytes())
                        self.assertEqual((evidence['matched_module_index_records'], evidence['matched_module_source_digests']),
                                         (2,2 if label=='ok' else 1))

    def test_wrong_module_generation_refuses_raw_differential_intake_before_either_engine(self):
        from verify_wikimedia import main
        prefix, blob = sample_dump('hsbwiktionary',b'one')
        dump = self.root/'dump.xml'
        dump.write_bytes(blob)
        # Controlled raw coordinates. The additional module is not requested
        # as a sample; it still has to belong to this exact index.
        (self.root/'page-index.tsv').write_text(
            f'{prefix}\t3\tone\t\t1\t2\tT\tu\twikitext\t0\t1\t0\n' +
            f'{prefix}\t3\tModul:languages\t\t5847\t18939\tT\tu\tScribunto\t828\t1\t0\n')
        record = dict(page_id=5847,revision_id=18939,title='Modul:languages',model='Scribunto',path='modules/5847.lua')
        for label,records in [('ok',[record]),('stale',[dict(record,revision_id=18938)]),('renamed',[dict(record,title='Modul:other')]),
                              ('absent',[]),('extra',[record,dict(record,page_id=2,path='modules/2.lua')]),('duplicate',[record,record]),
                              ('wrong-kind',[dict(record,model='wikitext')]),('bool-id',[dict(record,revision_id=True)])]:
            with self.subTest(label=label):
                (self.root/'manifest.jsonl').write_text(''.join(json.dumps(r)+'\n' for r in records))
                report = self.root/label
                argv = ['verify_wikimedia','--corpus-only','--samples','1','--no-render','--root',str(self.root),
                        '--dump',str(dump),'--worker',str(dump),'--report',str(report)]
                with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    if label=='ok':
                        api.return_value.call.side_effect=sample_oracle('hsbwiktionary','one')
                        worker.return_value.expand.return_value=('one','')
                        self.assertEqual(main(),0)
                        output=json.loads((report/'report.json').read_bytes())
                        self.assertEqual(output['matched_module_index_records'],1)
                        self.assertEqual(output['state'],'passed_sample')
                    else:
                        with self.assertRaisesRegex(ValueError,'[Mm]odule'):
                            main()
                        api.assert_not_called()
                        worker.assert_not_called()

    def test_raw_sample_binds_module_redirects_including_unsampled_routes_and_late_replacement(self):
        from verify_wikimedia import main
        offset, blob = sample_dump('hsbwiktionary', b'one')
        dump, index, redirects = (self.root / name for name in ('dump.xml', 'page-index.tsv', 'module-redirects.tsv'))
        dump.write_bytes(blob)
        (self.root/'manifest.jsonl').write_bytes(b'')
        main_row = f'{offset}\t3\tone\t\t1\t2\tT\tu\twikitext\t0\t1\t0\n'
        edge_row = f'{offset}\t3\tModul:A\tModul:B\t17\t18\tT\tu\twikitext\t828\t1\t0\n'
        edge = b'M\tModul:A\tModul:B\n'
        for event in ('wrong', 'missing', 'unexpected', 'replaced', 'appeared', 'ok', 'no-edges'):
            with self.subTest(event=event):
                redirects.unlink(missing_ok=True)
                has_edges = event not in ('unexpected', 'appeared', 'no-edges')
                index.write_text(main_row + (edge_row if has_edges else ''))
                if event not in ('missing', 'appeared', 'no-edges'):
                    redirects.write_bytes(edge.replace(b'Modul:B', b'Modul:C') if event == 'wrong' else edge)
                report = self.root/event
                argv = ['verify_wikimedia','--corpus-only','--samples','1','--no-render','--root',str(self.root),
                        '--dump',str(dump),'--worker',str(dump),'--report',str(report)]
                def expand(page, source):
                    if event in ('replaced', 'appeared'):
                        tmp = self.root/'new-routes'
                        tmp.write_bytes(edge)
                        tmp.replace(redirects)
                    return source, ''
                with mock.patch.object(sys,'argv',argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    api.return_value.call.side_effect = sample_oracle('hsbwiktionary','one')
                    worker.return_value.expand.side_effect = expand
                    if event in ('wrong', 'missing', 'unexpected'):
                        with self.assertRaisesRegex(ValueError, '(?i)module redirect'):
                            main()
                        api.assert_not_called()
                        worker.assert_not_called()
                    else:
                        stable = event in ('ok', 'no-edges')
                        self.assertEqual(main(), 0 if stable else 1)
                        result = json.loads((report/'report.json').read_bytes())
                        self.assertEqual(result['selected_module_redirects'], dict(matched_rows=int(has_edges),
                            sha256=hashlib.sha256(edge).hexdigest() if has_edges else None))
                        self.assertEqual(result['changed_inputs'], [] if stable else ['module redirects'])

    def test_manx_differential_titles_have_one_index_owner_before_local_or_api_lookup(self):
        index = Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        raw = index.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(), 'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        rows = [line.split(b'\t') for line in raw.splitlines()]
        requested = [r[2].decode() for r in rows]
        _, targets, dependencies, _ = select_pages(index,0,0,requested)
        self.assertEqual((len(targets),len(dependencies)),(1560,443))
        for fields in rows:
            title = fields[2].decode()
            self.assertEqual((targets[title]['page_id'],targets[title]['revision']), tuple(map(int,fields[4:6])))
            if fields[9] in (b'10',b'828'):
                self.assertEqual(dependencies[title],int(fields[5]))
        # A broken sibling row retains its own ID/revision but borrows the
        # first page's exact lookup key. Neither encounter order can qualify.
        for ns,wanted,problem in ((b'10',[], 'dependency'),(b'0',['kutuk'], 'target')):
            pair = [r.copy() for r in rows if r[9] == ns][:2]
            pair[0][2] = pair[1][2] = b'kutuk' if wanted else pair[0][2]
            for order in (pair,pair[::-1]):
                bad = self.root/'bad-index.tsv'
                bad.write_bytes(b''.join(b'\t'.join(r)+b'\n' for r in order))
                with self.subTest(ns=ns,first=order[0][4]), self.assertRaisesRegex(ValueError,'Ambiguous '+problem+' title'):
                    select_pages(bad,0,0,wanted)

    def test_complete_manx_index_population_depends_on_numeric_namespace_not_its_spelling(self):
        dated = Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        raw = dated.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),
                         'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        sample, targets, revisions, population = select_pages(dated, 6, 42, ['kutuk'])
        self.assertEqual((len(raw.splitlines()), population, targets['kutuk']['namespace']), (1560,609,0))
        # The same unsigned values, no change of ordinal, title or sampling
        # distribution. Physical row offsets following a longer spelling do change.
        data = bytearray()
        for line in raw.splitlines():
            fields = line.split(b'\t')
            if fields[9] in (b'0',b'10',b'828'):
                fields[9] = b'0'+fields[9]
            data.extend(b'\t'.join(fields)+b'\n')
        index = self.root/'index'
        index.write_bytes(data)
        changed, selected, dependencies, total = select_pages(index, 6, 42, ['kutuk'])
        self.assertEqual(total,population)
        self.assertEqual(dependencies,revisions)
        self.assertEqual([(p['title'],p['ordinal']) for p in changed], [(p['title'],p['ordinal']) for p in sample])
        self.assertEqual(selected['kutuk']['page_id'],targets['kutuk']['page_id'])
        with index.open('rb') as f:
            f.seek(selected['kutuk']['index_offset'])
            self.assertEqual(f.readline().split(b'\t')[2], b'kutuk')

    def test_differential_sample_checks_source_ids_outside_its_population(self):
        from verify_wikimedia import main
        offset, raw = sample_dump('rwwiktionary', b'one')
        dump=self.root/'dump.xml';dump.write_bytes(raw)
        (self.root/'manifest.jsonl').write_bytes(b'')
        index=self.root/'page-index.tsv'
        for i,(second,error) in enumerate([('0','zero page ID'),('+01_024','Duplicate producer page ID 1024'),
                                             ('18446744073709551615',None)]):
            with self.subTest(second=second):
                index.write_text(f'{offset}\t3\tword\t\t1024\t11\tT\tu\twikitext\t0\t1\t0\n'
                                 f'0\t0\tTemplate:other\t\t{second}\t12\tT\tu\twikitext\t10\t0\t0\n')
                report=self.root/f'identity-{i}'
                argv=['verify_wikimedia','--corpus-only','--root',str(self.root),'--worker',str(dump),'--dump',str(dump),
                      '--report',str(report),'--samples','1','--no-render']
                with mock.patch.object(sys,'argv',argv), mock.patch('verify_wikimedia.NativeWorker') as worker, \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('builtins.print'):
                    if error:
                        api.side_effect=AssertionError('comparison started on invalid index')
                        with self.assertRaisesRegex(ValueError,error): main()
                        api.assert_not_called();worker.assert_not_called()
                        self.assertFalse((report/'manifest.json').exists())
                    else:
                        worker.return_value.expand.return_value=('one','')
                        api.return_value.call.side_effect=sample_oracle('rwwiktionary','one')
                        self.assertEqual(main(),0)
                        worker.return_value.expand.assert_called_once()
                        sampled=json.loads((report/'manifest.json').read_bytes())
                        self.assertEqual(sampled['index_page_ids_checked'],'unique and nonzero across all namespaces')
                        self.assertEqual([c['page']['page_id'] for c in sampled['cases']],[1024])

    def test_invalid_coordinates_in_unsampled_rows_do_not_qualify_an_index(self):
        index = self.root/'index'
        prefix = b'0\t5\tentry\t\t1\t2\ttime\tuser\twikitext\t0\t1\t0\n'
        row = b'5\t0\tTalk:entry\t\t3\t4\ttime\tuser\twikitext\t1\t0\t0'.split(b'\t')
        for field,bad in [(0,b'-1'),(1,b'?'),(4,b'18446744073709551616'),(5,b''),(9,b'4294967296')]:
            with self.subTest(field=field):
                fields = row.copy()
                fields[field] = bad
                index.write_bytes(prefix+b'\t'.join(fields))
                with self.assertRaisesRegex(ValueError, 'ordinal 1'):
                    select_pages(index, 0, 42, [])

    def test_raw_source_decode_flag_must_agree_with_the_actual_selected_extent(self):
        from verify_wikimedia import main
        data = Path(__file__).with_name('testdata') / 'rw-current-figure'
        source = (data / 'failure-00000001-raw.wikitext').read_bytes()
        original = (data / 'failure-00000001-index-row.tsv').read_bytes()
        capture = json.loads((data / 'capture.json').read_bytes())
        self.assertEqual(hashlib.sha256(source).hexdigest(), capture['raw_source']['sha256'])
        self.assertEqual(hashlib.sha256(original).hexdigest(), capture['index_row']['sha256'])
        # Rebase only the physical extent into a controlled single-page XML.
        # Both XML spellings must send exactly the same original bytes.
        encoded = source.replace(b'[', b'&#91;', 1)
        self.assertNotEqual(encoded, source)
        dump = self.root / 'dump.xml'
        (self.root / 'manifest.jsonl').write_text('')
        for n, (raw, flag, valid) in enumerate(((source, b'0', True), (encoded, b'1', True),
                                                (encoded, b'0', False), (source, b'1', False))):
            with self.subTest(flag=flag, valid=valid):
                offset, xml = sample_dump('rwwiktionary', raw)
                dump.write_bytes(xml)
                fields = original.split(b'\t')[:12]  # legacy row: no size proof to catch a wrong decode
                fields[:2] = [str(offset).encode(), str(len(raw)).encode()]
                fields[11] = flag
                (self.root / 'page-index.tsv').write_bytes(b'\t'.join(fields))
                report = self.root / f'report-{n}'
                argv = ['verify_wikimedia', '--corpus-only', '--root', str(self.root), '--dump', str(dump),
                        '--worker', str(dump), '--report', str(report), '--samples', '1', '--no-render']
                with mock.patch.object(sys, 'argv', argv), mock.patch('builtins.print'), \
                        mock.patch('verify_wikimedia.API') as api, mock.patch('verify_wikimedia.NativeWorker') as worker:
                    api.return_value.call.side_effect = sample_oracle('rwwiktionary', 'offline comparison')
                    worker.return_value.expand.return_value = ('offline comparison', '')
                    if valid:
                        self.assertEqual(main(), 0)
                        page, text = worker.return_value.expand.call_args.args
                        self.assertEqual((page['title'], page['revision']), ('Itumba', capture['revision_id']))
                        self.assertEqual(text.encode(), source)
                        self.assertEqual(api.return_value.call.call_args.kwargs['text'], text)
                    else:
                        with self.assertRaisesRegex(ValueError, 'decode flag'):
                            main()
                        worker.assert_not_called()
                        api.assert_not_called()
                        self.assertFalse((report / 'report.json').exists())

    def test_positive_proved_revision_cannot_come_from_a_zero_length_source_extent(self):
        data = Path(__file__).with_name('testdata') / 'rw-current-figure'
        raw = (data / 'failure-00000001-index-row.tsv').read_bytes()
        capture = json.loads((data / 'capture.json').read_text())
        self.assertEqual(hashlib.sha256(raw).hexdigest(), capture['index_row']['sha256'])
        index = self.root / 'index'
        index.write_bytes(raw)
        selected, _, _, _ = select_pages(index, 1, 0, ['Itumba'])
        self.assertEqual((selected[0]['length'], selected[0]['revision']), (capture['raw_source']['bytes'], capture['revision_id']))
        fields = raw.rstrip(b'\n').split(b'\t')
        fields[1] = b'0'
        index.write_bytes(b'\t'.join(fields))
        with self.assertRaisesRegex(ValueError, 'revision size proof'):
            select_pages(index, 1, 0, ['Itumba'])
        fields[-1] = b'0'
        index.write_bytes(b'\t'.join(fields))
        self.assertEqual(select_pages(index, 1, 0, ['Itumba'])[0][0]['length'], 0)
        index.write_bytes(b'\t'.join(fields[:-2]))  # no proof claimed for this legacy row
        self.assertEqual(select_pages(index, 1, 0, ['Itumba'])[0][0]['length'], 0)

    def test_raw_index_titles_are_literal_for_reader_requests_and_dependency_identity(self):
        # writePageIndexRow prints the decoded title verbatim and refuses
        # actual tabs/newlines. The separate redirects TSV has its own escaping.
        wanted = [r'entry\name', r'Module:two\\slashes', r'Module:two\slashes']
        rows = []
        for i,title in enumerate(wanted,1):
            rows.append(f'0\t1\t{title}\t\t{i}\t{10+i}\tT\tu\t' +
                        ('wikitext\t0' if i==1 else 'Scribunto\t828') + '\t1\t0\n')
        path = self.root/'index'
        path.write_text(''.join(rows))
        sample, targets, revisions, count = select_pages(path,1,42,wanted)
        self.assertEqual(count,1)
        self.assertEqual(list(targets),wanted)
        self.assertEqual(sample[0]['title'],wanted[0])
        self.assertEqual(revisions,{wanted[1]:12,wanted[2]:13})
        self.assertIn(wanted[0].encode(),request_payload(self.root,self.root/'dump',0,sample[0],'x'))

    def test_mixed_revision_size_proofs_preserve_raw_coordinates(self):
        index = self.root / 'index'
        legacy = b'0\t3\told\t\t1\t2\ttime\tuser\twikitext\t0\t1\t0\n'
        prefix = b'3\t7\tx\\ty\t\t3\t4\ttime\tuser\twikitext\t0\t1\t1'
        proof = b'\tmw-export-0.11-single-main-wikitext-v1\t'
        proved = prefix + proof + b'3\n'
        index.write_bytes(legacy + proved)
        selected, targets, _, population = select_pages(index, 2, 42, [r'x\ty'])
        self.assertEqual(population, 2)
        self.assertEqual(selected[1], targets[r'x\ty'])
        self.assertEqual((selected[1]['ordinal'], selected[1]['index_offset'], selected[1]['offset'],
                          selected[1]['length']), (1, len(legacy), 3, 7))
        # Full-width counts are valid only with a sufficiently large XML extent.
        maximum = b'18446744073709551615'
        for extent, size in ((b'7', b'0'), (maximum, maximum)):
            index.write_bytes(b'0\t' + extent + b'\t' + prefix.split(b'\t', 2)[2] + proof + size)
            self.assertEqual(select_pages(index, 1, 42, [])[3], 1)
        for invalid in (proof, proof + b'+1', proof + b'01', proof + maximum, proof + b'18446744073709551616',
                        b'\twrong\t1', proof + b'1\textra', b'\t3'):
            with self.subTest(suffix=invalid):
                index.write_bytes(legacy + prefix + invalid)
                with self.assertRaisesRegex(ValueError, 'ordinal 1'):
                    select_pages(index, 0, 42, [])
        for field, other in ((8, b'Scribunto'), (10, b'0')):
            fields = prefix.split(b'\t')
            fields[field] = other
            index.write_bytes(b'\t'.join(fields) + proof + b'1')
            with self.assertRaisesRegex(ValueError, 'revision size proof'):
                select_pages(index, 0, 42, [])

    def test_compressed_offsets_are_rejected_for_raw_dumps(self):
        index = self.root / 'index'
        for header in (b'# dict-page-index-v2\tmultistream-bz2', b'# dict-page-index-v3\tmultistream-zstd'):
            index.write_bytes(header + b'\n')
            with self.assertRaisesRegex(ValueError, 'Compressed page index'):
                select_pages(index, 0, 42, [])

    def test_xml_decoding_is_single_pass(self):
        dump = self.root / 'dump.xml'
        raw = b'&amp;lt; &lt;nowiki&gt; &#xE9;'
        dump.write_bytes(b'prefix' + raw)
        self.assertEqual(source_at(dump, dict(offset=6, length=len(raw), decode=True)), '&lt; <nowiki> é')

    def test_page_comparison_preserves_literal_newlines_during_one_xml_decode(self):
        # Genuine Malagasy template spelling; quoted tags decode once, while
        # the authored &nbsp; is not another XML reference to decode.
        root = Path(__file__).parents[1]/'src/encoder/testdata/mg-karbord-etymology210'
        raw = (root/'etym-template.xmlencoded.wikitext').read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'bc69442e1d3503512cfdbf86c271b91dacfba8568eb0f972ee96d0d46315aaf5')
        expected = raw.replace(b'&lt;',b'<').replace(b'&gt;',b'>').replace(b'&quot;',b'"').replace(b'&amp;',b'&')
        self.assertIn(b'&nbsp;',expected)
        dump = self.root/'dump'
        for ending in [b'\n',b'\r\n',b'\r']:
            with self.subTest(ending=ending):
                body = raw.replace(b'\n',ending)
                want = expected.replace(b'\n',ending)
                dump.write_bytes(b'ignored'+body+b'ignored')
                page = dict(title='template',offset=7,length=len(body),decode=True)
                self.assertEqual(source_at(dump,page).encode(),want)
                self.assertEqual(source_at(dump,{**page,'revision_size':len(want)}).encode(),want)

    def test_sampled_text_cannot_silently_drop_markup_and_its_following_bytes(self):
        dump = self.root/'dump'
        # ET.fromstring(...).text used to drop the child and everything
        # following it. Refuse instead of feeding two engines a damaged page.
        for inner in [b'<child/>',b'<!--hidden-->',b'<![CDATA[text]]>',b'<?x y?>']:
            for prefix, decode in ((b'head&amp;',True),(b'head',False)):
                with self.subTest(inner=inner, decode=decode):
                    data=prefix+inner+b'tail'
                    dump.write_bytes(data)
                    with self.assertRaisesRegex(ValueError,'markup.*selected'):
                        source_at(dump,dict(offset=0,length=len(data),decode=decode))
        literal='é\r\ntext\r'.encode()
        dump.write_bytes(literal)
        self.assertEqual(source_at(dump,dict(offset=0,length=len(literal),decode=False)).encode(),literal)
        # A reference and a multibyte scalar straddle successive read buffers.
        data=b'x'*65534+b'&amp;amp;'+b'y'*(65535-7)+'é'.encode()+b'&#13;z'
        dump.write_bytes(data)
        self.assertEqual(source_at(dump,dict(offset=0,length=len(data),decode=True)).encode(),
                         data.replace(b'&amp;amp;',b'&amp;').replace(b'&#13;',b'\r'))

    def test_render_comparison_keeps_semantic_attributes_and_whitespace(self):
        def sig(text):
            return render_signature(dict(text=text))
        self.assertEqual(sig('<p a="1" b="2">A&amp;B</p><!--time-->'), sig('<p b="2" a="1">A&B</p>'))
        self.assertNotEqual(sig('<pre>a b</pre>'), sig('<pre>a  b</pre>'))
        self.assertNotEqual(sig('<a href="/a">a</a>'), sig('<a href="/b">a</a>'))
        self.assertNotEqual(sig('<p class="error">bad</p>'), sig('<p>bad</p>'))
        self.assertTrue(unresolved_syntax('{{x}}'))
        self.assertFalse(unresolved_syntax('<nowiki>{{literal}}</nowiki>'))

    def test_equal_body_compares_display_title_before_acceptance(self):
        case = dict(page=dict(title='cat', revision=42), source='source', independent=True, expected_error=False)
        for i, (local, properties, status) in enumerate([
            ('', {}, 'exact_match'),
            ('<i>cat</i>', {'displaytitle': '<i>cat</i>'}, 'exact_match'),
            ('', {'displaytitle': '<i>cat</i>'}, 'expansion_mismatch'),
            ('<i>cat</i>', {}, 'expansion_mismatch'),
            ('', {'displaytitle': ''}, 'expansion_mismatch'),
        ]):
            with self.subTest(local=local, properties=properties):
                worker, api = mock.Mock(), mock.Mock()
                worker.expand.return_value = ('body', local)
                api.call.return_value = {'expandtemplates': {'wikitext': 'body', 'properties': properties}}
                result = compare(case, worker, api, self.root / str(i), False)
                self.assertEqual(result['status'], status)
                self.assertEqual(result['oracle_display_title'], properties.get('displaytitle'))
                api.parse.assert_not_called()

    def test_different_title_markup_requires_render_comparison(self):
        case = dict(page=dict(title='cat', revision=42), source='source', independent=True, expected_error=False)
        worker, api = mock.Mock(), mock.Mock()
        worker.expand.return_value = ('body', "''cat''")
        api.call.return_value = {'expandtemplates': {'wikitext': 'body', 'properties': {'displaytitle': '<i>cat</i>'}}}
        for i, (rendered, status) in enumerate([('<i>cat</i>', 'render_equivalent'), ('cat', 'expansion_mismatch')]):
            api.parse.side_effect = [{'text': 'body', 'displaytitle': '<i>cat</i>'}, {'text': 'body', 'displaytitle': rendered}]
            result = compare(case, worker, api, self.root / str(i), True)
            self.assertEqual(result['status'], status)
            self.assertEqual(api.parse.call_args_list[-2:], [mock.call('cat', 'source'), mock.call('cat', "{{DISPLAYTITLE:''cat''}}\nbody")])

    def test_server_cannot_rescue_unexpanded_local_template(self):
        class Worker:
            def expand(self, page, source):
                return '{{unexpanded}}', ''
        class API:
            def call(self, **params):
                return {'expandtemplates': {'wikitext': 'answer'}}
            def parse(self, title, source):
                return {'text': '<p>answer</p>'}
        case = dict(name='probe', page=dict(title='cat', revision=42), source='source', independent=True, expected_error=False)
        result = compare(case, Worker(), API(), self.root / 'case', True)
        self.assertEqual(result['status'], 'expansion_mismatch')
        self.assertTrue(result['render_equal'])

    def test_drift_is_unresolved_not_passed(self):
        class API:
            def call(self, **params):
                return {'query': {'pages': [{'title': 'Module:A', 'revisions': [{'revid': 2}]}]}}
        results = [dict(status='expansion_mismatch', dependencies=['Module:A']),
                   dict(status='expansion_mismatch', dependencies=[])]
        dependency_revisions(API(), results, {'Module:A': 1})
        self.assertEqual(results[0]['status'], 'mismatch_with_dependency_drift')
        self.assertEqual(results[1]['status'], 'mismatch')


if __name__ == '__main__':
    unittest.main()

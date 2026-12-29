"""Whole-selected template inputs, independently of which entry the comparison samples."""
import hashlib
import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from page_index_audit import selected_index_census
from template_source_audit import TemplateInputs
from validate_corpus import validate
from verify_wikimedia import main as compare_main


class WriterReached(Exception):
    pass


def source_pair(root, selected, records, data):
    # Independent encoding of the producer's little-endian DTMPSR01 layout.
    rows=b''.join(struct.pack('<5Q',*r) for r in records)
    digest=lambda b:hashlib.sha256(b).digest()
    idx=(b'DTMPSR01'+struct.pack('<IIQ',1,40,len(selected))+digest(selected)+
         struct.pack('<QQ',len(data),len(records))+digest(data)+digest(rows)+bytes(24)+rows)
    (root/'template-source.idx').write_bytes(idx)
    (root/'template-source.bin').write_bytes(data)


class TemplateSourceAuditTest(unittest.TestCase):
    def test_all_retained_upper_sorbian_template_records_match_the_producer_index(self):
        root=Path(__file__).with_name('testdata')/'hsb-figure242'
        with TemplateInputs(root).open() as templates:
            seen=selected_index_census(root/'page-index.tsv',templates=templates)
        self.assertEqual(seen['page_index_sha256'],'bd4d46438ae01d1d97392d0b4026f66b0a735bca2f5fbdaed3720c87ad9ab0ce')
        self.assertEqual((seen['input_pages'],seen['namespace_rows']['10']),(7016,760))
        self.assertEqual(seen['template_source'],dict(rows=760,bytes=636709,raw_dump_rows_compared=0,
            data_sha256='a52e37f847ef5009293540b6e0ba1144d0b2e1ba75c867995680edf09275f5bd',
            record_sha256='7e65a1409e75aadd03d5418ac1945fa683f0c03b6f1d12679afcb6141543a213'))

    def test_streamed_template_store_cannot_seal_invalid_xml_text_outside_the_sample(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            header=b'# dict-page-index-v3\tmultistream-zstd\n'
            prefix=b'x'*65535
            # The first byte of a Han character or XML entity lands at the chunk boundary.
            for payload,escaped,problem in [
                (prefix+'字'.encode(),0,None),(prefix+b'&amp;lt;\r',1,None),
                (prefix+b'\xe5\xad',0,'Invalid XML'),(b'x\0y',0,'Invalid XML'),
                (b'&amp;'+prefix+b'&unknown;',1,'Invalid XML'),
                (b'x<!-- silently omitted -->y',0,'Unexpected XML markup'),
                (b'&amp;'+prefix+b'<child/>',1,'Unexpected XML markup'),
            ]:
                with self.subTest(escaped=escaped,tail=payload[-12:]):
                    # The sampled main page is unrelated. The paired data and record
                    # digests agree with the corrupt template, and its old index has no size proof.
                    selected=header+b'0\t0\t1\tA\t\t1\t21\tT\tu\twikitext\t0\t1\t0\n'+(
                        f'0\t30\t{len(payload)}\tTemplate:B\t\t2\t22\tT\tu\twikitext\t10\t1\t{escaped}\n'.encode())
                    index=root/'page-index.tsv';index.write_bytes(selected)
                    source_pair(root,selected,[(1,2,22,0,len(payload))],payload)
                    with TemplateInputs(root).open() as templates:
                        if problem:
                            with self.assertRaisesRegex(ValueError,problem+'.*template source at ordinal 1'):
                                selected_index_census(index,templates=templates)
                        else:
                            seen=selected_index_census(index,templates=templates)['template_source']
                            self.assertEqual((seen['rows'],seen['bytes'],seen['raw_dump_rows_compared']),(1,len(payload),0))

    def prepare(self):
        scratch=Path(__file__).resolve().parents[2]/'.tmp'
        scratch.mkdir(exist_ok=True)
        tmp=tempfile.TemporaryDirectory(dir=scratch)
        self.addCleanup(tmp.cleanup)
        self.root=root=Path(tmp.name)
        self.dump=root/'dump.xml'
        # Only A is requested. An unused, stored, empty template and a
        # long raw template with an escape in the FIRST chunk follow it.
        self.raw=b'a&amp;'+b'z'*65536
        xml=bytearray(b'<mediawiki><siteinfo><dbname>testwiki</dbname></siteinfo>')
        lines=[]
        for i,title,ns,raw in [(1,'A',0,b'x'),(2,'Template:Empty',10,b''),(3,'Template:Long',10,self.raw)]:
            xml.extend(b'<page><revision><text>')
            lines.append(f'{len(xml)}\t{len(raw)}\t{title}\t\t{i}\t{i+10}\tD\t\twikitext\t{ns}\t1\t{int(b"&" in raw)}\n'.encode())
            xml.extend(raw+b'</text></revision></page>')
        self.dump.write_bytes(xml+b'</mediawiki>')
        self.pages=b''.join(lines)
        (root/'page-index.tsv').write_bytes(self.pages)
        (root/'manifest.jsonl').write_bytes(b'')
        self.rows=[(1,2,12,0,0),(2,3,13,0,len(self.raw))]

    def write(self, mode):
        rows=list(self.rows); data=self.raw; pages=self.pages
        if mode=='sparse': rows.pop(0)
        if mode=='foreign-revision': rows[1]=(2,3,12,0,len(data))
        if mode=='ordinary-owner': rows[0]=(0,1,11,0,1)
        if mode=='orphan': rows[1]=(3,3,13,0,len(data))
        if mode=='different-bytes': data=data[:-1]+b'y'
        if mode=='wrong-index': pages=pages.replace(b'Empty',b'Other')
        source_pair(self.root,pages,rows,data)
        if mode=='partial': (self.root/'template-source.bin').unlink()
        if mode=='checksum':
            # Alter the stored hash, not the inputs or the visible length.
            p=self.root/'template-source.idx'; idx=bytearray(p.read_bytes());idx[72]^=1;p.write_bytes(idx)

    def test_unsampled_template_disagreement_stops_both_entry_points(self):
        self.prepare()
        root=self.root
        for mode in ('different-bytes','foreign-revision','ordinary-owner','orphan','checksum','wrong-index','partial','sparse','matched'):
            self.write(mode)
            ok=mode in ('matched','sparse')
            args=SimpleNamespace(builder='writer',verifier='verifier',expander_root=root,dump=self.dump,
                                 output=root/('edition-'+mode),report=root/('build-'+mode),workers=1)
            with self.subTest(route='writer',mode=mode), patch('validate_corpus.subprocess.run',side_effect=WriterReached) as writer:
                if ok:
                    with self.assertRaises(WriterReached):validate(args)
                    writer.assert_called_once()
                    evidence=json.loads((args.report/'status.json').read_bytes())['selected_template_source']
                    self.assertEqual(evidence['raw_dump_rows_compared'],2 if mode=='matched' else 1)
                else:
                    with self.assertRaisesRegex(ValueError,'(?i)template source'):validate(args)
                    writer.assert_not_called()
                self.assertFalse(args.output.exists())
            report=root/('compare-'+mode)
            argv=['verify_wikimedia','--corpus-only','--samples','0','--title','A','--no-render','--dump',str(self.dump),
                  '--root',str(root),'--worker',str(self.dump),'--report',str(report)]
            with self.subTest(route='comparison',mode=mode), patch.object(sys,'argv',argv), patch('builtins.print'), \
                    patch('verify_wikimedia.API') as api, patch('verify_wikimedia.NativeWorker') as worker:
                if ok:
                    api.return_value.call.side_effect=[{'query':{'general':{'wikiid':'testwiki'}}},{'expandtemplates':{'wikitext':'x'}}]
                    worker.return_value.expand.return_value=('x','')
                    self.assertEqual(compare_main(),0)
                    self.assertEqual(json.loads((report/'report.json').read_bytes())['selected_template_source'],evidence)
                else:
                    with self.assertRaisesRegex(ValueError,'(?i)template source'):compare_main()
                    worker.assert_not_called();api.assert_not_called()

    def test_writer_cannot_publish_after_its_template_input_appears_or_changes(self):
        self.prepare()
        for mode in ('appears','replaced'):
            if mode=='replaced': self.write('matched')
            root=self.root
            args=SimpleNamespace(builder='writer',verifier='verifier',expander_root=root,dump=self.dump,
                                 output=root/('edition-'+mode),report=root/mode,workers=1)
            def write_then_change(argv,**options):
                options['stdout'].write('pages=3 main_pages=1\n')
                self.write('different-bytes')
            with self.subTest(mode=mode),patch('validate_corpus.subprocess.run',side_effect=write_then_change) as spawn:
                with self.assertRaisesRegex(ValueError,'template source changed'):validate(args)
                spawn.assert_called_once()
                self.assertTrue((root/('.edition-'+mode+'.building')/'.incomplete').is_file())
                self.assertFalse(args.output.exists())

    def test_compressed_template_payload_is_not_just_its_declared_length(self):
        self.prepare()
        root=self.root
        rows=self.pages.splitlines()
        for mode in ('wrong-escape','wrong-decoded-size','correct'):
            fields=rows[2].split(b'\t')
            if mode=='wrong-escape':fields[11]=b'0'
            size=len(self.raw)-(3 if mode=='wrong-decoded-size' else 4)
            if mode!='wrong-escape': fields.extend([b'mw-export-0.11-single-main-wikitext-v1',str(size).encode()])
            selected=(b'# dict-page-index-v3\tmultistream-zstd\n'+
                      b''.join(b'0\t'+line+b'\n' for line in [*rows[:2],b'\t'.join(fields)]))
            (root/'page-index.tsv').write_bytes(selected)
            source_pair(root,selected,self.rows,self.raw)
            with self.subTest(mode=mode), TemplateInputs(root).open() as templates:
                if mode=='correct':
                    seen=selected_index_census(root/'page-index.tsv',templates=templates)
                    self.assertEqual(seen['template_source']['raw_dump_rows_compared'],0)
                    self.assertEqual(seen['template_source']['rows'],2)
                else:
                    with self.assertRaisesRegex(ValueError,'(decode flag|decoded revision size).*template source'):
                        selected_index_census(root/'page-index.tsv',templates=templates)

    def test_matched_differential_output_loses_credit_if_the_template_generation_changes(self):
        self.prepare()
        self.write('matched')
        root=self.root; report=root/'comparison'
        argv=['verify_wikimedia','--corpus-only','--samples','0','--title','A','--no-render',
              '--dump',str(self.dump),'--root',str(root),'--worker',str(self.dump),'--report',str(report)]
        def expand_then_replace(*_):
            self.write('different-bytes')
            return 'x',''
        with patch.object(sys,'argv',argv),patch('builtins.print'),patch('verify_wikimedia.API') as api, \
                patch('verify_wikimedia.NativeWorker') as worker:
            api.return_value.call.side_effect=[{'query':{'general':{'wikiid':'testwiki'}}},{'expandtemplates':{'wikitext':'x'}}]
            worker.return_value.expand.side_effect=expand_then_replace
            self.assertNotEqual(compare_main(),0)
        result=json.loads((report/'report.json').read_bytes())
        self.assertEqual(result['state'],'not_verified')
        self.assertEqual(result['counts'],{'exact_match':1})
        self.assertEqual(result['changed_inputs'],['template source'])

import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import iu_translation_tables
import edition_publication
from source_partition_review import load_inuktitut
import verify_presentation as audit
from test_verify_presentation import Fixture

WIKI, DATE = 'iuwiktionary', '20261001'
XML = [WIKI, DATE, f'{WIKI}-{DATE}-pages-meta-current.xml.bz2', 242457, 'e40726ef1c83694113cc86e49e37dac356dc64de']
LABEL = 'ᐃᓄᒃᑎᑐᑦ'


def manifest(*rows):
    return dict(edition=WIKI, date=DATE, build_inputs=dict(files=list(rows)))


def select(publication):
    return load_inuktitut(publication, edition_publication.reviewed_xml_member(publication))


class InuktitutPartitions(unittest.TestCase):
    def test_selection_is_by_source_not_heading_or_sql(self):
        sql = [WIKI, DATE, f'{WIKI}-{DATE}-page.sql.gz', 42, '1'*40]
        for pub in (manifest(XML), manifest(XML, sql)):
            plan = select(pub)
            self.assertEqual((plan.expected, plan.definition_count), (282, 278))
            self.assertNotIn('ᓂᓴ', plan.titles)  # Source has a plain H2, not the provider call.
            self.assertIsNone(plan.titles['inuktitut'][2]['iu'].proof)  # Interwiki action, outside flat-run proof.
            self.assertEqual(plan.titles['ᑰᒃ'][:2], (2081,10871))
        for pub in (manifest(), manifest(XML,XML), manifest(XML[:-1]+['a'*40]), dict(manifest(XML), date='20260901')):
            self.assertIsNone(select(pub))

    def test_source_code_body_and_inline_runs_are_independent(self):
        plan = select(manifest(XML))
        def observe(title, spans, *, direct=False, code='iu', label=LABEL):
            block = dict(kind='definition' if direct else 'indent', list_path='#' if direct else ':', depth=1, spans=spans)
            entry = dict(title=title, kind='language', language_code=code, sections=[dict(level=2,title=label,blocks=[block])])
            view = {}; plan.observe(view, entry)
            return view[plan.view_key][title][1]
        literal = [dict(kind='text',text='[1] ...')]
        self.assertIsNone(observe('kuuk',literal))
        self.assertEqual(observe('ᑰᒃ',literal),'different-definitions')
        self.assertEqual(observe('kuuk',literal,code='ike-cans'),'unexpected-owner')
        self.assertEqual(observe('kuuk',literal,label='Other'),'missing-section')
        self.assertEqual(observe('kuuk',literal,direct=True),'different-definitions')
        name = [dict(kind='text',text='[1] '),dict(kind='text',text='Canis lupus',italic=True)]
        self.assertIsNone(observe('amaruq',name))
        name[-1]['italic'] = False
        self.assertEqual(observe('amaruq',name),'different-definitions')
        same = [dict(kind='link',text=LABEL,target=LABEL)]
        self.assertIsNone(observe('Inuktitut',same,direct=True))
        same[0]['target'] = 'inuktitut'
        self.assertEqual(observe('Inuktitut',same,direct=True),'different-definitions')

    def test_same_word_and_sense_cannot_supply_two_source_languages(self):
        plan = select(manifest(XML))
        page, revision, owners = plan.titles['Inuktitut']
        self.assertEqual((page, revision, set(owners)), (2939, 11118, {'iu', 'en'}))
        self.assertEqual(set(plan.titles['libro'][2]), {'eo', 'es'})
        spans = [dict(kind='link', text=LABEL, target=LABEL)]
        views = []
        for code, missing in [('iu', ['en']), ('en', [])]:
            view = dict(language=code)
            plan.observe(view, dict(title='Inuktitut',kind='language',language_code=code,sections=[
                dict(title=owners[code].section,level=2,blocks=[dict(kind='definition',depth=1,list_path='#',spans=spans)])]))
            views.append(view)
            issues = []; result = plan.finish(views, issues)
            self.assertEqual(result['matched'], len(views))
            self.assertEqual([(i['language_code'],i['reason']) for i in issues if i['title']=='Inuktitut'],
                             [(c,'missing-owner') for c in missing])

    def test_nested_sense_requires_its_own_language_and_child(self):
        plan = select(manifest(XML))
        owner = dict(level=2,title='ᖃᓪᓗᓈᑎᑐᑦ',blocks=[])
        child = dict(level=3,title='ᐅᖃᐅᓯᖅ',blocks=[dict(kind='definition',depth=1,list_path='#',
                                                            spans=[dict(kind='text',text='ᓯᓇᖅᕈᑐᖅ')])])
        other = dict(level=2,title='Other',blocks=[])
        for sections, reason in (([owner,child],None), ([child,owner],'missing-subsection'),
                                 ([owner,other,child],'missing-subsection'), ([owner,child,child],'duplicate-subsection'),
                                 ([owner,dict(child,level=4)],'missing-subsection'),
                                 ([owner,dict(child,blocks=[])],'different-definitions')):
            view = {}
            plan.observe(view,dict(kind='language',title='triangular',language_code='en',sections=sections))
            self.assertEqual(view[plan.view_key]['triangular'][1],reason)

    def test_normal_sealed_audit_does_not_count_an_unrelated_entry(self):
        # Controlled CLI boundary, no generated IU artifact or native run.
        with Fixture() as fixture, tempfile.TemporaryDirectory() as d:
            fixture.language('Control',[Fixture.entry('other','unreviewed',language='Control')])
            pins = {p.relative_to(fixture.root).as_posix():dict(size=p.stat().st_size,sha256=audit.file_sha256(p))
                    for p in fixture.root.rglob('*') if p.is_file()}
            seal = fixture.root/'complete.json'
            seal.write_text(json.dumps(dict(manifest(XML),status='built',blobs=1,publication_files=pins)))
            report = Path(d)/'out.json'; binary = Path(d)/'mock'; binary.touch()
            args = ['audit','--root',str(fixture.root),'--binary',str(binary),'--report',str(report),
                    '--publication-sha256',audit.file_sha256(seal)]
            with mock.patch('sys.argv',args), mock.patch('builtins.print'), mock.patch.object(
                    audit,'cli_query',side_effect=lambda _,__,op,*parts:fixture.query(op,*parts)):
                self.assertEqual(audit.main(),1)
            result = json.loads(report.read_bytes())
            self.assertTrue(result['scan_complete'])
            self.assertEqual(result['dated_iu_source_partitions'],dict(status='different',expected=282,matched=0,
                             titles=273,direct_definitions=dict(expected=278,matched=0)))
            tables = result['dated_iu_translation_tables']
            self.assertEqual((tables['status'], tables['expected'], tables['matched']), ('different', 63, 0))
            issues = [x for x in result['issues'] if x['title']=='kuuk']
            self.assertCountEqual([x['categories'] for x in issues],
                                  [['dated-iu-source-partition'], ['dated-iu-translation-table']])
            for issue in issues:
                self.assertEqual((issue['source_page'],issue['source_revision'],issue['reason']),(2080,10055,'missing-owner'))

    def test_kuuk_requires_translation_actions_in_their_source_cells(self):
        def select_tables(pub):
            return iu_translation_tables.load(pub, edition_publication.reviewed_xml_member(pub))
        self.assertIsNone(select_tables(manifest(XML, XML)))
        self.assertIsNone(select_tables(manifest(XML[:-1] + ['a'*40])))
        plan = select_tables(manifest(XML))
        def link(t):
            return dict(kind='link', text=t, target=t)
        def text(t, **extra):
            return dict(kind='text', text=t, **extra)
        def row(label, *terms):
            return dict(kind='list_item', list_path='*', depth=1, spans=[link(label), text(': '), *terms])
        fr = row('ᐅᐃᒍᐃᕐᒥᐅᖅ', link('rivière'), text(' '), text('f', italic=True), text('., '),
                 link('fleuve'), text(' '), text('m', italic=True))
        ko = row('ᑯᕆᐊᑎᑐᑦ', link('내'), text(' (nae), '), link('수'), text(' ('), link('水'),
                 text(', su), '), link('강'), text(' ('), link('江'), text(', gang)  '))
        cols = [[row('ᐃᓯᐱᕋᓐᑐ', link('rivero')), fr, row('ᔅᕙᐦᐃᓕᑐᑦ', link('mto'))],
                [row('ᑮᓱᐊ', link('mayu')), ko, row('ᓯᐸᐃᓂᑎᑐᑦ', link('río')), row('ᖃᓪᓗᓈᑎᑐᑦ', link('river'))]]
        cells = [dict(header=False, rowspan=1, colspan=1, spans=[], blocks=col) for col in cols]
        grid = dict(kind='table', table=dict(rows=[dict(cells=cells)]))
        wrap = dict(kind='container', container=dict(blocks=[grid]))
        marker = dict(kind='indent', depth=1, list_path=':', spans=[dict(kind='text', text='[1] ...')])

        def reason(blocks, **fields):
            view = {}
            plan.observe(view, dict(title='kuuk', kind='language', language_code='iu', **fields,
                                    sections=[dict(level=2, title=LABEL, blocks=blocks)]))
            return view.get(plan.view_key, {}).get('kuuk', [None, 'not-observed'])[1]
        self.assertIsNone(reason([grid, marker, wrap]))  # Ignore the earlier orthography grid.
        self.assertEqual(reason([marker]), 'missing-translation-table')
        self.assertEqual(reason([grid, marker]), 'missing-translation-table')
        self.assertEqual(reason([marker, wrap, grid]), 'duplicate-translation-table')
        self.assertEqual(reason([marker, wrap], alias='kuuk'), 'not-observed')
        # Preserve all the targets while losing only the reading or its grammatical qualifier.
        for span, change in [(ko['spans'][3], dict(text=', ')), (fr['spans'][4], dict(italic=False))]:
            with mock.patch.dict(span, change):
                self.assertEqual(reason([marker, wrap]), 'different-translation-rows')
        hanja = ko['spans'][6]
        self.assertEqual(hanja['target'], '水')
        for key, value in [('text', 'su'), ('target', '수'), ('target_fragment', ''), ('font_scale', 0)]:
            with self.subTest(key=key), mock.patch.dict(hanja, {key:value}):
                self.assertEqual(reason([marker, wrap]), 'different-translation-rows')
        cells.reverse()
        self.assertEqual(reason([marker, grid]), 'different-translation-rows')

    def test_unqualified_self_is_bold_text_only_on_its_own_page(self):
        pub = manifest(XML)
        plan = iu_translation_tables.load(pub, edition_publication.reviewed_xml_member(pub))
        def cell(spans):
            return dict(header=False, rowspan=1, colspan=1, spans=spans)
        def proof(title):
            return plan.titles[title][2]['iu'].proof[1][0][3]  # Swahili row in either June table
        def link(word):
            return dict(kind='link', text=word, target=word)
        head = link('ᔅᕙᐦᐃᓕᑐᑦ')
        sp = dict(kind='text', text=': ')
        first = dict(kind='text', text='ju', classes='mw-selflink selflink', bold=True)
        last = dict(first, text='ni')
        check = iu_translation_tables.cell_matches
        self.assertTrue(check(cell([head, sp, first, last]), [proof('juni')]))
        self.assertFalse(check(cell([head, sp, first, last]), [proof('ᔪᓂ')]))
        for label in [link('juni'), dict(first,text='juni',bold=False), dict(first,text='juni',target='juni'),
                      dict(first,text='juni',classes='imitation-selflink'), dict(first,text='juni',target_fragment='Norsk')]:
            with self.subTest(label=label):
                self.assertFalse(check(cell([head, sp, label]), [proof('juni')]))
        self.assertTrue(check(cell([head, sp, link('juni')]), [proof('ᔪᓂ')]))
        self.assertFalse(check(cell([head, dict(sp,text='; '), first,last]), [proof('juni')]))

    def test_grid_can_belong_to_the_iu_section_without_an_invented_sense(self):
        pub = manifest(XML)
        plan = iu_translation_tables.load(pub, edition_publication.reviewed_xml_member(pub))
        title = 'ᐅᐃᒍᐃᕐᒥᐅᖅ'
        def link(w):
            return dict(kind='link', text=w, target=w)
        def row(label, *terms):
            spans = [label]
            for i, term in enumerate(terms):
                spans.extend([dict(kind='text',text=', ' if i else ': '), link(term)])
            return dict(kind='list_item',list_path='*',depth=1,spans=spans)
        label = dict(kind='text',text=title,target='',bold=True,classes='mw-selflink selflink')
        cols = [[row(link('ᖃᓪᓗᓈᑎᑐᑦ'),'French'),row(link('ᓯᐸᐃᓂᑎᑐᑦ'),'francés','lengua francesa')], [row(label,'français')]]
        cells = [dict(rowspan=1,colspan=1,header=False,spans=[],blocks=c) for c in cols]
        grid = dict(kind='table',table=dict(rows=[dict(cells=cells)]))
        expected = plan.titles[title][2]['iu'].proof
        def check(*blocks):
            return iu_translation_tables.check({},dict(blocks=blocks),expected)
        self.assertIsNone(check(grid))
        with mock.patch.dict(label,link(title)):
            self.assertEqual(check(grid),'different-translation-rows')
        self.assertEqual(check(grid,grid),'duplicate-translation-table')
        for kind in ('indent','definition'):
            extra = dict(kind=kind,spans=[dict(kind='text',text='[2] ...')])
            self.assertEqual(check(dict(kind='container',container=dict(blocks=[extra,grid]))),'different-translation-marker')
        view = {}
        plan.observe(view,dict(title=title,kind='language',language_code='iu',sections=[
            dict(level=2,title=LABEL,blocks=[]),dict(level=2,title='Other',blocks=[grid])]))
        self.assertEqual(view[plan.view_key][title][1],'missing-translation-table')

    def test_translation_table_must_follow_the_same_authored_sense(self):
        pub = manifest(XML)
        plan = iu_translation_tables.load(pub, edition_publication.reviewed_xml_member(pub))
        def observe(title, block):
            view = {}
            plan.observe(view, dict(kind='language', title=title, language_code='iu',
                         sections=[dict(title=LABEL, level=2, blocks=[block])]))
            return view[plan.view_key][title][1]
        direct = dict(kind='definition', depth=1, list_path='#', spans=[dict(kind='text', text='...')])
        self.assertEqual(observe('qallunaatitut', direct), 'missing-translation-table')
        self.assertEqual(observe('kuuk', direct), 'different-translation-marker')
        species = dict(kind='text', text='Canis lupus', italic=True)
        wolf = dict(kind='indent', depth=1, list_path=':', spans=[dict(kind='text', text='[1] '), species])
        self.assertEqual(observe('amaruq', wolf), 'missing-translation-table')
        species['italic'] = False
        self.assertEqual(observe('amaruq', wolf), 'different-translation-marker')

    def test_sun_grid_does_not_require_or_allow_a_synthetic_second_column(self):
        pub = manifest(XML)
        plan = iu_translation_tables.load(pub, edition_publication.reviewed_xml_member(pub))
        def link(t):
            return dict(kind='link', text=t, target=t)
        def row(label, term, gender=None):
            spans = [link(label), dict(kind='text', text=' : '), link(term)]
            if gender:
                spans += [dict(kind='text', text=' '), dict(kind='text', text=gender, italic=True)]
            return dict(kind='list_item', depth=1, list_path='*', spans=spans)
        blocks = [row('ᐊᑕᖐᔪᖅ', '☉'), row('ᓯᐸᐃᓂᑎᑐᑦ', 'sol', 'm'), row('ᐅᐃᒍᐃᕐᒥᐅᖅ', 'soleil', 'm'),
                  row('ᖃᓪᓗᓈᑎᑐᑦ', 'sun')]
        cell = dict(header=False, colspan=1, rowspan=1, spans=[], blocks=blocks)
        cells = [cell]
        section = dict(level=2, title=LABEL, blocks=[
            dict(kind='definition', depth=1, list_path='#', spans=[dict(kind='text', text='...')]),
            dict(kind='table', table=dict(rows=[dict(cells=cells)]))])
        entry = dict(kind='language', language_code='iu', title='siqiniq', sections=[section])
        view = {}
        plan.observe(view, entry)
        self.assertIsNone(view[plan.view_key]['siqiniq'][1])
        cells.append(dict(cell, blocks=[]))
        plan.observe(view, entry)
        self.assertEqual(view[plan.view_key]['siqiniq'][1], 'different-translation-rows')

    def test_distinct_language_destinations_keep_their_own_return_senses(self):
        plan = select(manifest(XML))
        label = 'ᑮᓱᐊ'
        def check(title, spans):
            view = {}
            section = dict(title=label, level=2, blocks=[dict(kind='indent', depth=1, list_path=':', spans=spans)])
            plan.observe(view, dict(kind='language', title=title, language_code='qu', sections=[section]))
            return view[plan.view_key][title][1]
        spans = [dict(kind='text', text='[1] ')]
        for target, separator in [('ᐃᓄᒃ', ', '), ('inuk', '; '), ('ᐃᓄᐃᑦ', ', '), ('inuit', '')]:
            spans.append(dict(kind='link', text=target, target=target))
            if separator:
                spans.append(dict(kind='text', text=separator))
        self.assertIsNone(check('runa', spans))
        # Keep the exact label and the other script; change only one destination.
        spans[1]['target'] = 'inuk'
        self.assertEqual(check('runa', spans), 'different-definitions')

    def test_compound_provider_heading_and_bulleted_body_keep_their_own_roles(self):
        plan = select(manifest(XML))
        def observe(title, code, label, *blocks):
            view = {}
            entry = dict(title=title, kind='language', language_code=code,
                         sections=[dict(title=label, level=2, blocks=list(blocks))])
            plan.observe(view, entry)
            return view[plan.view_key][title][1]
        label = 'Greenlandic ᐊᑯᑭᑦᑐᑦ / akukittut'
        block = dict(kind='definition', depth=1, list_path='#', spans=[dict(kind='link', text='ᐋᓯᕙᖅ', target='ᐋᓯᕙᖅ'),
                     dict(kind='text', text=', '), dict(kind='link', text='aasivaq', target='aasivaq')])
        self.assertIsNone(observe('aasiak', 'kl', label, block))
        self.assertEqual(observe('aasiak', 'kl', 'Greenlandic', block), 'missing-section')
        self.assertEqual(observe('aasiak', 'kl', label.split(' ', 1)[1], block), 'missing-section')
        label = 'ᑦᓰᑭᐊ / tsiikia'
        bullet = dict(kind='list_item', depth=1, list_path='*', spans=[dict(kind='link', text='ᕿᖕᒥᖅ', target='ᕿᖕᒥᖅ')])
        self.assertIsNone(observe('pes', 'cs', label, bullet))
        self.assertEqual(observe('pes', 'cs', label, dict(bullet, kind='definition', list_path='#')), 'different-list-items')
        self.assertEqual(observe('pes', 'cs', label, bullet, dict(bullet, kind='definition', list_path='#')), 'different-list-items')
        extra = dict(kind='indent', depth=1, list_path=':', spans=[dict(kind='text', text='[1] ...')])
        self.assertEqual(observe('pes', 'cs', label, bullet, extra), 'different-list-items')
        self.assertEqual(plan.titles['pes'][2]['cs'].senses, 0)

    def test_language_siblings_cannot_borrow_each_others_fragment_definitions(self):
        plan = select(manifest(XML))
        fragment = 'ᐃᓄᒃᑎᑐᑦ / inuktitut'
        owners = plan.titles['juni'][2]
        self.assertEqual(set(owners), {'iu', 'no', 'sv', 'sw'})
        def result(code, split, wrong=False):
            spans = []
            for title in ('ᔪᓂ', 'juni'):
                if spans:
                    spans.append(dict(kind='text', text=', '))
                s = dict(kind='link', text=title, target=title)
                address = fragment if not wrong or title!='juni' else 'ᐃᓄᒃᑎᑐᑦ'
                if split:
                    s['target_fragment'] = address
                else:
                    s['target'] += '#' + address
                spans.append(s)
            section = dict(level=2, title=owners[code].section,
                           blocks=[dict(kind='definition', depth=1, list_path='#', spans=spans)])
            view = {}; plan.observe(view, dict(kind='language', title='juni', language_code=code, sections=[section]))
            return view[plan.view_key]['juni'][1]
        for code in ('no', 'sv', 'sw'):
            for split in (True, False):
                self.assertIsNone(result(code, split))
                self.assertEqual(result(code, split, True), 'different-definitions')
        self.assertEqual(result('iu', True), 'different-definitions')  # Its original definition is a literal ellipsis.

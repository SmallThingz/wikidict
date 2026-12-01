"""Exact EL p869 source-role controls; fixture bytes are retained observations."""
import copy
import json
from pathlib import Path
import unittest
import prepare_figure_metadata as f

ROOT = Path(__file__).parent / 'testdata/el-arsen-selected'

class ElSelectedJpegTests(unittest.TestCase):
    def setUp(self):
        self.ns = (ROOT / 'namespace-registry.tsv').read_bytes()
        self.defaults = (ROOT / 'figure-siteinfo.raw.json').read_bytes()
        self.response = (ROOT / 'figure-sizing.site.json').read_bytes()
        self.page = json.loads((ROOT / 'selected-page.json').read_bytes())
        e = f.SELECTED_JPEG_EDITIONS['elwiktionary']
        # Binding-only envelope: SQL replay is independently exercised by the
        # real role invocation and the existing selected-page inventory suite.
        self.inventory = dict(schema=f.SELECTED_PAGE_INVENTORY_SCHEMA,
            wiki='elwiktionary',date='20261001',namespace_registry_sha256=e.namespace,
            dumpstatus_sha256=e.dumpstatus,titles=['Αρχείο:Arsen 11.jpg'],selected_page=self.page)

    def reduce(self, response=None, wiki='elwiktionary', date='20261001', ns=None):
        response = self.response if response is None else response
        return f.file_records([dict(requests=['Αρχείο:Arsen 11.jpg'],response=response.decode())],
            self.ns if ns is None else ns,wiki,date,response,has_batches=True,record_limit=1,
            profile_kind=f.FIGURE_PROFILE_V4,allow_compatible_epochs=True,current_file_supplements=True)

    def test_actual_response_has_one_unrotated_jpeg_without_other_handler_credit(self):
        result=self.reduce(); self.assertEqual(len(result['records']),1)
        row=result['records'][0]
        self.assertEqual((row['state'],row['original_width'],row['original_height']),('eligible',2760,1296))
        self.assertEqual(row['file_sha1'],'a79202bcc7fcde5e808a5f865b453ff22a8a3aca')
        self.assertEqual(set(result['source_profile']['handler_families']),{'image/jpeg'})
        self.assertEqual(result['source_profile']['deployed_jpeg_sources_sha256'],
                         f.digest((ROOT/'deployed-sources.json').read_bytes()))
        self.assertEqual(f.selected_jpeg_page_binding(self.inventory,self.ns,self.defaults,self.response),
                         'Αρχείο:Arsen 11.jpg')

    def test_exact_page_namespace_defaults_response_and_inventory_are_bound(self):
        for key,value in [('page_id',870),('revision_id',7319984),('source_sha256','0'*64),
                          ('source_wikitext',self.page['source_wikitext']+' '),('occurrences',[])]:
            inventory=copy.deepcopy(self.inventory);inventory['selected_page'][key]=value
            with self.subTest(key=key),self.assertRaises(ValueError):
                f.selected_jpeg_page_binding(inventory,self.ns,self.defaults,self.response)
        for key,value in [('titles',['Αρχείο:Other.jpg']),('dumpstatus_sha256','0'*64),
                          ('schema',f.INVENTORY_SCHEMA),('date','20261002')]:
            inventory={**self.inventory,key:value}
            with self.subTest(key=key),self.assertRaises(ValueError):
                f.selected_jpeg_page_binding(inventory,self.ns,self.defaults,self.response)
        for ns,defaults,response in [(self.ns+b' ',self.defaults,self.response),
                                    (self.ns,self.defaults+b' ',self.response),
                                    (self.ns,self.defaults,self.response+b' ')]:
            with self.assertRaises(ValueError):f.selected_jpeg_page_binding(self.inventory,ns,defaults,response)

    def test_changed_response_registration_identity_or_geometry_refuses(self):
        data=json.loads(self.response)
        mutations=[]
        for key,value in [('width',2761),('height',1297),('mime','image/png'),('canonicaltitle','Αρχείο:Other.jpg'),('sha1','0'*40)]:
            d=copy.deepcopy(data);d['query']['pages'][0]['imageinfo'][0][key]=value;mutations.append(d)
        d=copy.deepcopy(data);d['query']['general']['git-hash']=f.site_info.SELECTED_JPEG_CORE;mutations.append(d)
        d=copy.deepcopy(data)
        for ext in d['query']['extensions']:
            if ext.get('name')=='TimedMediaHandler':ext['vcs-version']=f.SELECTED_JPEG_REGISTRATION['TimedMediaHandler']
        mutations.append(d)
        d=copy.deepcopy(data)
        for item in d['query']['pages'][0]['imageinfo'][0]['metadata']:
            if item.get('name')=='Orientation':item['value']=6
        mutations.append(d)
        for d in mutations:
            with self.assertRaises(ValueError):self.reduce(f.encoded(d))
        with self.assertRaises(ValueError):self.reduce(date='20261002')
        with self.assertRaises(ValueError):self.reduce(ns=self.ns+b' ')

    def test_new_deployment_is_not_a_general_or_cross_edition_profile(self):
        for wiki in ('nnwiktionary','nahwiktionary','sdwiktionary','enwiktionary',None):
            with self.subTest(wiki=wiki),self.assertRaises(ValueError):
                f.figure_profile(f.EL_SELECTED_JPEG_CORE,f.FIGURE_PROFILE_V4,f.EL_SELECTED_JPEG_REGISTRATION,wiki=wiki)
        with self.assertRaises(ValueError):
            f.figure_profile(f.EL_SELECTED_JPEG_CORE,f.FIGURE_PROFILE_V5,f.EL_SELECTED_JPEG_REGISTRATION,wiki='elwiktionary')
        self.assertTrue(f.bound_file_core(f.EL_SELECTED_JPEG_CORE,f.FIGURE_CURRENT_CORE,None,wiki='elwiktionary'))
        self.assertFalse(f.bound_file_core(f.EL_SELECTED_JPEG_CORE,f.EL_SELECTED_JPEG_CORE,None,wiki='elwiktionary'))
        self.assertFalse(f.bound_file_core(f.EL_SELECTED_JPEG_CORE,f.FIGURE_CURRENT_CORE,None,wiki='nnwiktionary'))

    def test_two_original_pea_images_share_one_ordered_response(self):
        root = ROOT.parent / 'el-pea-selected'
        response = (root / 'figure-sizing.site.json').read_bytes()
        page = json.loads((root / 'selected-page.json').read_bytes())
        titles = [occurrence['file'] for occurrence in page['occurrences']]
        inventory = {**self.inventory, 'selected_page': page, 'titles': titles}
        self.assertEqual(list(f.selected_jpeg_page_titles(inventory, self.ns, self.defaults, response)), titles)
        batch = {'requests': titles, 'response': response.decode()}

        def reduce(requests):
            return f.file_records([{**batch, 'requests': requests}], self.ns, 'elwiktionary', '20261001',
                response, has_batches=True, record_limit=2, profile_kind=f.FIGURE_PROFILE_V4,
                allow_compatible_epochs=True, current_file_supplements=True)

        records = reduce(titles)['records']
        self.assertEqual([(row['requested_file'], row['original_width'], row['original_height']) for row in records],
                         [(titles[0], 2736, 3648), (titles[1], 3888, 2600)])
        for changed in (titles[:1], titles[::-1], [titles[0], titles[0]], [*titles, 'Αρχείο:Arsen 11.jpg']):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                reduce(changed)
            with self.assertRaises(ValueError):
                f.selected_jpeg_page_titles({**inventory, 'titles': changed}, self.ns, self.defaults, response)

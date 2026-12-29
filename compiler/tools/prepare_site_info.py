#!/usr/bin/env python3
"""Capture v2 site-info with seven current Scribunto counters from one response.

The existing namespace capture is immutable. This profile creates a separate
generation and preserves the complete API response, including failed retries.
The historical installed filename namespace-siteinfo.raw.json now carries an
explicit v2 envelope; the original HTTP bytes have their own receipt-bound file.
"""
import argparse
from datetime import datetime
import json
from pathlib import Path
import re
import sys
import time
import urllib.parse

sys.dont_write_bytecode = True
import prepare_file_metadata as evidence
import site_info_snapshot as legacy

SCHEMA = 'wikidict.site-info-capture.v2'
HEADER = 'wikidict.site-info.v2'
PROFILE = 'general-and-seven-scribunto-statistics'
FIGURE_PROFILE = 'general-statistics-and-figure-default-options'
SNAPSHOT = 'namespace-siteinfo.raw.json'
MANIFEST = 'site-info.manifest.json'
COMPLETE = 'site-info.complete.json'
PREFIX = 'site-info.'
CORE = '0d3b507d19ae860ed8a1d22c73fa4bc5abf8dfcc'
# Exact deployment revisions whose complete ApiQuerySiteinfo.php is byte-identical
# to SOURCE_PINS below; other revisions require another explicit source review.
CORE_PROFILES = (CORE, '79b81ba96674efc8a803fc956bc501d347d440d2',
                 '0470f6c99a6456a366635bf25a517a1f951de6f5',
                 'ead780177c5a02aa63ac6fd3a50977df9719fe63',
                 'f45897451256aa3799aecc5d7ee320ade22beaec',
                 '992ad5e3679f848254828e823860ba8b3ad3b39b',
                 'bfe24921d500b20f2938fb8fe2a09cf5cac80161',
                 '6e76237de1cf29c08427d191f110a2c38c2b4cf9',
                 'd1919ec5e4ebd7b0dea1ff6ea1cb4347a9349ca2')
SCRIBUNTO = 'b109cb6e5866c13871e308859ef78249b1bd3ea2'
# WMF9 uses the complete WMF6 API source and unchanged Scribunto leaves.
# This reviews site-info only. HTTP observations retain their own identities.
WMF9_SITEINFO_CORE = '1926376d4a1eb25801d603d6df59268826efd4bb'
WMF9_SITEINFO_SCRIBUNTO = 'cd605dc74041faedf9658e913a0b9c1d4e0ae39f'
# Abkhazian general/statistics, exact deployment and HTTP observation only.
AB_STATISTICS_CORE = '1890c5f500f06eb212a67a0588cb36fdbe010f61'
AB_STATISTICS_SCRIBUNTO = '0d67cf3d21d01c6a1defd4e38848daec1a13fe08'
AB_STATISTICS = ('20261001', 'b748a3e094785ec9659fd088a246919b3fac1415673f7051257d7090cf93faff')
AB_STATISTICS_NAMESPACE = '4f8a585c914a34da689ca5dff08fe536d936ab3e1323278d5f56b8e3d261a3ab'
# Divehi general/statistics from one exact retained f74 observation.
DV_STATISTICS_CORE = 'f74cd9c2a46b176e91f3d374c5860a1cc7942974'
DV_STATISTICS_SCRIBUNTO = '950d27e5449c1197a4728ec7984441a2ec9cd0d8'
DV_STATISTICS = ('20261001', '9df2df5e4410dde87bab3767fcd64194a90e782ef505abfb1f64a7cc4a5309a8')
DV_STATISTICS_NAMESPACE = '205dc3bcccdc8cb2a040af07ecc995bd809161555c70efe72c00caf855b62d3a'
# The Manx home page requests formatted NUMBEROFARTICLES. This is the
# general/statistics response bound to its own dated namespace and API source.
GV_STATISTICS_CORE = '0ca27e58618afe45066256427f91569185fcb1b4'
GV_STATISTICS_SCRIBUNTO = '0d67cf3d21d01c6a1defd4e38848daec1a13fe08'
GV_STATISTICS = ('20261001', '5e617ab0ddf0a6a13e089fab51062e7b7844aebca57a138411074b6b8a3b6e3d')
GV_STATISTICS_NAMESPACE = '0108c61ae876d73ab9ae01a63e448f83441eb9ed595b536c038726dae00bd464'
# Manx Figure defaults from the retained 6f6f13e HTTP 200.
GV_FIGURE_CORE = '6f6f13ea53ad573e23fd4b1bad51773039f18b5a'
GV_FIGURE_SCRIBUNTO = '950d27e5449c1197a4728ec7984441a2ec9cd0d8'
GV_FIGURE_DEFAULTS = ('20261001', 'c57e8a8a2acddb523cced2a4978b53314e632e7f35822cae22e1c4b8e2d11ace')
# Both deployed core trees contain the same complete ApiQuerySiteinfo.php.
# The WMF7 core selects the same Scribunto gitlink as GV_STATISTICS_CORE.
GV_WMF7_FIGURE_CORE = '63cbcf82d7cb2a8a7e14a57c42c5fc952ff75e94'
GV_FIGURE_EPOCHS = {
    GV_FIGURE_CORE: ('MediaWiki 1.48.0-wmf.6', GV_FIGURE_DEFAULTS),
    GV_WMF7_FIGURE_CORE: ('MediaWiki 1.48.0-wmf.7',
                          ('20261001', '9cc87dd57bf591f3a19c217cd72b6ecf69b65fb09af57d6556f93b1eb456d688')),
}
GV_FIGURE_NAMESPACE = '0108c61ae876d73ab9ae01a63e448f83441eb9ed595b536c038726dae00bd464'
# Igbo Figure defaults from one retained observation of the f74 deployment.
IG_FIGURE_CORE = 'f74cd9c2a46b176e91f3d374c5860a1cc7942974'
IG_FIGURE_DEFAULTS = ('20261001', '93ec51f8737772be446b9cc8a9c1a55f540ae0b30e9fd325db311ecc5e3586c5')
IG_FIGURE_NAMESPACE = '9c0238cd44e1e760345cb2052e090c45f958c43e76d8abb0833eb10f15a1e219'
# This source changed appendNamespaces(), not the queried general, statistics
# or defaultoptions methods. Keep its actual source bundle and Scribunto ID;
# it is not a byte-identical CORE_PROFILES entry or a Figure-handler grant.
WMF6_SITEINFO_CORE = '901a9d48bec3e17bdde40049604019ff62aa4491'
WMF6_SITEINFO_API_SHA256 = 'c940c5a88f83d8c18e2844ff5886095c34c8f9b5dc6db657e1963b1d9723d38f'
WMF6_SITEINFO_SCRIBUNTO = 'ce115abd8ef15beb000c375d54a3137b4e56c52b'
# Exact current SD Figure defaults. This core uses the reviewed WMF6 site-info leaves.
SD_FIGURE_CORE = '6b357ea5fbbafe4bde3dcc705aa129afb392fdb2'
SD_FIGURE_DEFAULTS = ('20261001', '2a943323f1f52c63f4665d42ce62faca3e33fdfe0da53c3e9dc5ca8bef5b0b46')
SD_FIGURE_NAMESPACE = '1a335a658db305317b17e342af9a38fdfd12cf306244ba5e35fe102b703f1ff2'
# Selected JPEG observations share the reviewed site-info and Scribunto leaves.
SELECTED_JPEG_CORE = '6b357ea5fbbafe4bde3dcc705aa129afb392fdb2'
SELECTED_JPEG_DEFAULTS = {
    'nnwiktionary': ('20261001', 'd018de55d0920199f0e5e613209f7961500ac0fce8b0b77169e32cd28f54c669'),
    'nahwiktionary': ('20261001', '17597ebbbbeba585bf938cf661879f16b3e13237bcc80e09c6c7e084fd4673fa'),
}
# Exact current Odia Figure defaults using the reviewed WMF6 source leaves.
OR_FIGURE_DEFAULTS_CORE = '6b357ea5fbbafe4bde3dcc705aa129afb392fdb2'
OR_FIGURE_DEFAULTS = ('20261001', 'db3b0a09923e7f718234cf8b830da3905b3b4667b67b0d2b7bf008b57f3006b7')
# Exact Indonesian Figure defaults from one reviewed, complete HTTP observation.
ID_FIGURE_CORE = '2cc57e980dd9a87e4317e8bc149645123deaaed3'
ID_FIGURE_DEFAULTS = ('20261001', 'b2463930ee8fb0c49890ef5ad8a7b5a7b5b39c1d01ac2425b53cff6817147960')
ID_FIGURE_NAMESPACE = 'cffb635401039a36753b9e11d7c101631f238460578c5d6ca6bcabda8c54e082'
# The Tatar statistics capture observed the same core and Scribunto leaves.
TT_STATISTICS_CORE = '2cc57e980dd9a87e4317e8bc149645123deaaed3'
TT_STATISTICS = ('20261001', '148091dfe37b45cea32f11d37caedeb3abb3d1da05791339ba9c481a865ab146')
TT_STATISTICS_NAMESPACE = '3fc3fced067d56b1189b30365748b7282d5e773c11b8bfe2a6ae6ae421388de0'
ID_FIGURE_SNAPSHOT = '9c6c1c15ab73bdc67d818e1d6f6c0d8572518b7cd3e08f6d34f33f7dcde33254'
# Exact retained Vietnamese defaults; no ImageInfo registration grant.
VI_FIGURE_CORE = '2cc57e980dd9a87e4317e8bc149645123deaaed3'
VI_FIGURE_DEFAULTS = ('20261001', 'bde89ea61b54962848608e9380434b2717482199182fcf985db2410a26d4ef2e')
VI_FIGURE_NAMESPACE = 'a574bc96b85652b6df6462f70bf90b142e3c15369e26041f8eb8e04b9bae562d'
# Current West Frisian site defaults, bound to the retained same-response capture.
FY_FIGURE_CORE = '2cc57e980dd9a87e4317e8bc149645123deaaed3'
FY_FIGURE_DEFAULTS = ('20261001', '623b01b6b9c8df71794d3ac216f7351c1df9e0097b4eade4095ee640a6831781')
FY_FIGURE_NAMESPACE = 'eac91b6cef25cd84d6479ea4a0061ca26c0d1a1154ffa1df7194a1dda50ea651'
# Tigrinya uses the reviewed WMF6 defaults and its own dated namespace.
TI_FIGURE_DEFAULTS = ('20261001', '0a71428209112d0428962e2523cff95d0e0690e8461bb382dbac07e9781914e1')
TI_FIGURE_NAMESPACE = '6c11b2e1915001bdec98888f5cc135033994c5aad74090ed76abe61de1025d29'
# Exact Aromanian defaults from one retained current observation. The dated
# namespace and body remain independent of this Figure-only source role.
ROA_FIGURE_NAMESPACE = '63ca4ebafa2b121d758c65092c12bbff728d9fc0f9fcce77e521421954f298c8'
ROA_FIGURE_DEFAULTS = ('20261001', 'fde61e7f00c6a1db92f8a80331b6fe08fffc157b9500313be27f725a65d5f97d')
# Frozen Fijian Figure defaults, observed with the dated namespace registry.
FJ_FIGURE_CORE = 'd982e4b2e593940227678d8197e09fd708ef09b4'
FJ_FIGURE_SCRIBUNTO = '950d27e5449c1197a4728ec7984441a2ec9cd0d8'
FJ_FIGURE_DEFAULTS = ('20261001', '629fb2a0deeb31798acb2811cef0f75da8c984f6b00c83116dd3bfb2dfeb31e3')
FJ_SITE_STATISTICS = ('20261001', '5c788a152cd399a1f55c8d4b32915260503360553a31a7cc45bd843f91ec033c')
FJ_FIGURE_NAMESPACE = '754e3527169b7eeb2cbb7a55df940938da00130ab8a8dc9c0584e009e03104a5'
# RW's exact retained default-options observation and own deployment identity.
# Its API/Scribunto leaves equal the reviewed WMF6 bytes; its core is not an alias.
RW_FIGURE_CORE = '254d63631a948d3b0cdc0cb4646fe1e886703410'
RW_FIGURE_NAMESPACE = '8c3d910d6417b931ac8031f0b8e4a6a770a8d0092b8678c977b57d5c2fa3dda6'
RW_SITE_STATISTICS = ('20261001', 'ac6f403ea0e300fd7886ef0487e16b455bc980b9a92c9d94b01476d794f3a0dd')
RW_FIGURE_DEFAULTS = ('20261001', 'c4d576e7b20e7d62c86724e74e4b3c5c1544b1425229e32178f35e78c2444d65')
# These two general/statistics observations use the same deployment. Its
# API and Scribunto source files match the reviewed Fijian files.
# The observation and namespace digests belong to each individual edition.
GD_CHR_STATISTICS_CORE = '0166e5e0b2b36580c0e973edc627ca5436b8d51f'
CHR_FIGURE_DEFAULTS = ('20261001', 'a4de801bb69c30230c9f7c2b0fe0cfdb2e2441db93bf1ca5fc4cd73a2876e662')
GD_CHR_SITE_STATISTICS = {
    'gdwiktionary': ('gd', 'd8af562d8ac8eb418f7236af9d551071f09c18ef7737f4b1afedf525b864068f',
                     '58c03ee3fb3576a76829bf8905184005495aa72fe085e03857471c5cb89fbf0c'),
    'chrwiktionary': ('chr', 'b94531472b169c37e985ea36a4fc5b6d11e87c22c9fbca2d0088652bdfac7182',
                      '283f71fd3348c3dc9d2b670f17963dc5dbf30b94d61eb325c8671a83b363137b'),
}
FIGURE_WMF5_CORE = '87f311882d8c84ec21e288d0bde8aa289df8dc56'
FIGURE_WMF5_SCRIBUNTO = '25f7cdefa45a3b8417d7fa296f86b76537927f43'
# Retained CSB response: current Figure defaults only, never main site-info.
# This core changes only DatabaseMySQL.php from the reviewed EN core;
# the complete ApiQuerySiteinfo source remains SOURCE_PINS-identical.
FIGURE_CSB_CORE = '7fb9c913ca612a2e6176762b3eb4d0301166e88e'
FIGURE_CSB_DEFAULTS = ('20261001', '862b5a0e908b6fba2236583698a9606c53f692090c0aff1ccbe47a87e26269b7')
FIGURE_MON_CORE = '57f2a6bfacc3c5cecc269214a8d726b0b6faa596'
FIGURE_MON_DEFAULTS = ('20261001', 'da834f0e0f84cc57b24bfc1ca633fb0969f8c046cd99d8837fbcb91dcf53394a')
SEPTEMBER_EN_CORE = 'db332802a5f05525b779baadbf8d3394bc7d989e'
# The deployed English core and Scribunto leaves match SOURCE_PINS. Bind only
# the two retained HTTP observations reviewed against the September namespace.
SEPTEMBER_EN_OBSERVATIONS = {
    PROFILE: ('20260901', '83fcd31286d6be77e11d199c5e1615078a1b4c0b2bf3b08b11508c55e103f976'),
    FIGURE_PROFILE: ('20260901', 'bdfe398945abd372cdb7d12df74c586c4843f1711786949bc1478889967693d5'),
}
FIGURE_CURRENT_DEFAULTS = {
    'mnwwiktionary': FIGURE_MON_DEFAULTS,
    'sawiktionary': ('20261001', '6a84129b4f0ccfb7f4909e3b3e19303718715fe204b3ead69172379e1513d4ec'),
    'shwiktionary': ('20261001', '7d2c6464848edc6a27d77d9267d96d5b263ef4cc6429b9444d7fa49bc8894d2d'),
}
FIGURE_WMF5_SR_RAW = '9755bd766754d1d6e0ede764ca11eb351c4da75363cb6297c70668dba657b31f'
FIGURE_WMF5_DEFAULTS = {
    'thwiktionary': ('20261001', '424f330eb29ae006d684238cf2d8dedc254af22f49d4a01e2224224212e85ac2'),
    'itwiktionary': ('20261001', 'd99f3db235d0de81adc47a2951306c4d534c38d7e97bb67ebfa4dfe4ab560b93'),
    'dewiktionary': ('20261001', 'fcec36637c8e8422b07a70996c64f9f9a12eba3259c902e737d304a834319357'),
    'ruwiktionary': ('20261001', '271ab18b8e25afe3e1c5e7fcda9514c6b5f5bfbcc04bc38c93434201db514b50'),
    'srwiktionary': ('20261001', FIGURE_WMF5_SR_RAW),
    'viwiktionary': ('20261001', '36f91d60b106a4cd26045775717de845d267faa5e76b4a801682db2dcd497ad4'),
}
MAX_RESPONSE = 2 * 1024 * 1024
MAX_MANIFEST = 64 * 1024
MAX_INTEGER = 2**53 - 1
PRODUCER_DEPENDENCIES = ('prepare_file_metadata.py', 'download_wiktionaries.py',
                         'site_info_snapshot.py', 'namespace_registry_snapshot.py')
FIELDS = {'pages': 'pages', 'articles': 'articles', 'files': 'images',
          'edits': 'edits', 'users': 'users', 'activeUsers': 'activeusers', 'admins': 'admins'}
SOURCE_PINS = {
    'ApiQuerySiteinfo.php': 'a318da6f2cae4275a15595a93aa324bcbeb433381b29bd356fc577f72d5c2ced',
    'SiteLibrary.php': '564db2fbec6c5e9bb46e02eccf1d1b9cde9fac7f5e02efaccf185b2f7c69e60d',
    'mw.site.lua': '97555f7f9c575fd098f78a72ad590ef753b7389c5715d521168635c63dabbab8',
}


def stamp(value):
    if not isinstance(value, str):
        raise ValueError('Missing observation timestamp')
    result = datetime.fromisoformat(value.replace('Z', '+00:00'))
    if result.tzinfo is None:
        raise ValueError('Observation timestamp lacks timezone')
    return result


def namespace_identity(raw, wiki, date):
    evidence.wiktionary_api(wiki)
    if not isinstance(date, str) or not re.fullmatch('[0-9]{8}', date):
        raise ValueError('Invalid dump date')
    datetime.strptime(date, '%Y%m%d')
    lines = raw.decode().splitlines()
    if len(lines) < 4 or lines[:3] != ['# wikidict-namespace-registry-v1',
            '# wiki\t' + wiki, '# dump-date\t' + date] or not lines[3].startswith('# content-language\t'):
        raise ValueError('Namespace edition/date mismatch')
    language = lines[3].split('\t', 1)[1]
    if not re.fullmatch('[a-z0-9-]{2,128}', language):
        raise ValueError('Invalid namespace content language')
    return language


def producer():
    return {'generator_sha256': evidence.digest(evidence.small(Path(__file__))),
            'dependency_sha256': {name: evidence.digest(evidence.small(Path(evidence.__file__).with_name(name)))
                for name in PRODUCER_DEPENDENCIES}}



def validate_producer_provenance(manifest):
    # Retain the original producer identity as provenance, not executable trust.
    # verify() always replays the complete capture using the current verifier.
    generator = manifest.get('generator_sha256')
    dependencies = manifest.get('dependency_sha256')
    if (not isinstance(generator, str) or re.fullmatch('[0-9a-f]{64}', generator) is None
            or not isinstance(dependencies, dict) or set(dependencies) != set(PRODUCER_DEPENDENCIES)
            or any(not isinstance(value, str) or re.fullmatch('[0-9a-f]{64}', value) is None
                   for value in dependencies.values())):
        raise ValueError('Invalid recorded site-info producer provenance')


def source_pins(core):
    if core in (
            WMF6_SITEINFO_CORE, SELECTED_JPEG_CORE, SD_FIGURE_CORE, ID_FIGURE_CORE, FJ_FIGURE_CORE,
            GD_CHR_STATISTICS_CORE, RW_FIGURE_CORE, AB_STATISTICS_CORE, DV_STATISTICS_CORE,
            GV_STATISTICS_CORE, GV_FIGURE_CORE, GV_WMF7_FIGURE_CORE, WMF9_SITEINFO_CORE):
        return {**SOURCE_PINS, 'ApiQuerySiteinfo.php': WMF6_SITEINFO_API_SHA256}
    return SOURCE_PINS


def primary_sources(root, prefix='', *, core=None):
    result = {}
    for name in SOURCE_PINS:
        raw = evidence.small(Path(root) / (prefix + name), MAX_RESPONSE)
        result[name] = raw
    observed = {name: evidence.digest(raw) for name, raw in result.items()}
    # Before HTTP, accept only a complete reviewed bundle. Once the response
    # identifies the core, capture and verify require that core's exact bundle.
    allowed = (SOURCE_PINS, source_pins(WMF6_SITEINFO_CORE)) if core is None else (source_pins(core),)
    if observed not in allowed:
        raise ValueError('Unreviewed primary source bundle for selected core')
    return result


def query(profile=PROFILE):
    if profile not in (PROFILE, FIGURE_PROFILE):
        raise ValueError('Unreviewed site-info query profile')
    return {'action': 'query', 'meta': 'siteinfo',
            'siprop': 'general|statistics|defaultoptions' if profile == FIGURE_PROFILE else 'general|statistics',
            'format': 'json', 'formatversion': '2', 'maxlag': '5'}


def figure_thumbnail_width(result):
    # ApiQuerySiteinfo compacts ThumbLimits and remaps the configured default
    # index in the same response. Do not interpret it as the original PHP key.
    general = result.get('general')
    limits = general.get('thumblimits') if isinstance(general, dict) else None
    if isinstance(limits, dict):
        if set(limits) != {str(index) for index in range(len(limits))}:
            raise ValueError('Noncompact figure thumbnail limits')
        limits = [limits[str(index)] for index in range(len(limits))]
    options = result.get('defaultoptions')
    index = options.get('thumbsize') if isinstance(options, dict) else None
    if (not isinstance(limits, list) or not limits
            or any(type(width) is not int or not 1 <= width <= 2**32-1 for width in limits)
            or type(index) is not int or not 0 <= index < len(limits)):
        raise ValueError('Missing or invalid same-response figure thumbnail default')
    return limits[index]


def response(data, wiki, language, profile=PROFILE, *, raw_sha=None, date=None):
    if not isinstance(data, dict) or any(key in data for key in ('error', 'errors', 'warnings', 'continue')):
        raise ValueError('Unsuccessful or incomplete site-info API response')
    result = data.get('query')
    general = result.get('general') if isinstance(result, dict) else None
    if (not isinstance(general, dict) or general.get('wikiid') != wiki
            or general.get('lang') != language or not reviewed_source(general.get('git-hash'), profile, wiki)):
        raise ValueError('Site-info edition/language/source mismatch')
    core = general.get('git-hash')
    if core == WMF9_SITEINFO_CORE and (
            general.get('generator') != 'MediaWiki 1.48.0-wmf.9'
            or set(result) != set(query(profile)['siprop'].split('|'))
            or general.get('server') != '//' + urllib.parse.urlsplit(evidence.wiktionary_api(wiki)).netloc
            or type(general.get('rtl')) is not bool or general.get('case') not in ('case-sensitive', 'first-letter')
            or not isinstance(raw_sha, str) or not re.fullmatch('[0-9a-f]{64}', raw_sha)
            or not isinstance(date, str) or not re.fullmatch('[0-9]{8}', date)):
        raise ValueError('Unreviewed WMF9 site-info observation')
    if core == TT_STATISTICS_CORE and wiki == 'ttwiktionary' and (
            language != 'tt' or profile != PROFILE or (date, raw_sha) != TT_STATISTICS
            or set(result) != {'general', 'statistics'} or general.get('server') != '//tt.wiktionary.org'):
        raise ValueError('Unreviewed Tatar site statistics observation')
    if core == GV_STATISTICS_CORE and (
            wiki != 'gvwiktionary' or language != 'gv' or profile != PROFILE
            or (date, raw_sha) != GV_STATISTICS or set(result) != {'general', 'statistics'}
            or general.get('server') != '//gv.wiktionary.org' or general.get('rtl') is not False
            or general.get('case') != 'case-sensitive' or general.get('generator') != 'MediaWiki 1.48.0-wmf.7'):
        raise ValueError('Unreviewed Manx site statistics observation')
    if core == AB_STATISTICS_CORE and (
            wiki != 'abwiktionary' or language != 'ab' or profile != PROFILE
            or (date, raw_sha) != AB_STATISTICS or set(result) != {'general', 'statistics'}
            or general.get('server') != '//ab.wiktionary.org'
            or general.get('generator') != 'MediaWiki 1.48.0-wmf.7'):
        raise ValueError('Unreviewed Abkhazian site statistics observation')
    if core == DV_STATISTICS_CORE and wiki == 'dvwiktionary' and (
            language != 'dv' or profile != PROFILE
            or (date, raw_sha) != DV_STATISTICS or set(result) != {'general', 'statistics'}
            or general.get('server') != '//dv.wiktionary.org' or general.get('rtl') is not True
            or general.get('case') != 'case-sensitive' or general.get('generator') != 'MediaWiki 1.48.0-wmf.6'):
        raise ValueError('Unreviewed Divehi site statistics observation')
    gv_defaults = GV_FIGURE_EPOCHS.get(core)
    if gv_defaults is not None and (
            wiki != 'gvwiktionary' or language != 'gv' or profile != FIGURE_PROFILE
            or (date, raw_sha) != gv_defaults[1]
            or set(result) != {'general', 'statistics', 'defaultoptions'}
            or general.get('server') != '//gv.wiktionary.org' or general.get('rtl') is not False
            or general.get('case') != 'case-sensitive' or general.get('generator') != gv_defaults[0]
            or general.get('thumblimits') != {'0': 180, '1': 250, '2': 400}
            or figure_thumbnail_width(result) != 250):
        raise ValueError('Unreviewed Manx Figure defaults observation')
    if core == IG_FIGURE_CORE and wiki == 'igwiktionary' and (
            language != 'ig' or profile != FIGURE_PROFILE or (date, raw_sha) != IG_FIGURE_DEFAULTS
            or set(result) != {'general', 'statistics', 'defaultoptions'}
            or general.get('server') != '//ig.wiktionary.org' or general.get('rtl') is not False
            or general.get('case') != 'case-sensitive' or general.get('generator') != 'MediaWiki 1.48.0-wmf.6'
            or general.get('thumblimits') != {'0': 180, '1': 250, '2': 400}
            or figure_thumbnail_width(result) != 250):
        raise ValueError('Unreviewed Igbo Figure defaults observation')
    if core == GD_CHR_STATISTICS_CORE and profile == PROFILE:
        expected_language, digest, _ = GD_CHR_SITE_STATISTICS[wiki]
        if (language != expected_language or date != '20261001' or raw_sha != digest
                or set(result) != {'general', 'statistics'}):
            raise ValueError('Unreviewed site statistics observation')
    if core == GD_CHR_STATISTICS_CORE and profile == FIGURE_PROFILE:
        if (wiki != 'chrwiktionary' or language != 'chr' or (date, raw_sha) != CHR_FIGURE_DEFAULTS
                or general.get('rtl') is not False or general.get('server') != '//chr.wiktionary.org'
                or general.get('thumblimits') != {'0': 180, '1': 250, '2': 400}
                or figure_thumbnail_width(result) != 250):
            raise ValueError('Unreviewed Cherokee Figure defaults')
    if core == SEPTEMBER_EN_CORE and (date, raw_sha) != SEPTEMBER_EN_OBSERVATIONS[profile]:
        raise ValueError('Unreviewed September English site-info observation')
    if core == FJ_FIGURE_CORE:
        observation = FJ_FIGURE_DEFAULTS if profile == FIGURE_PROFILE else FJ_SITE_STATISTICS
        if (language != 'fj' or (date, raw_sha) != observation or general.get('rtl') is not False
                or general.get('server') != '//fj.wiktionary.org' or general.get('case') != 'case-sensitive'
                or general.get('generator') != 'MediaWiki 1.48.0-wmf.6'
                or general.get('thumblimits') != {'0': 180, '1': 250, '2': 400}):
            raise ValueError('Unreviewed Fijian site-info observation')
        if profile == FIGURE_PROFILE:
            options = result.get('defaultoptions')
            if not isinstance(options, dict) or type(options.get('thumbsize')) is not int or options['thumbsize'] != 1:
                raise ValueError('Unreviewed Fijian Figure defaults')
        elif 'defaultoptions' in result:
            raise ValueError('Unexpected default options in the Fijian statistics response')
    if core == RW_FIGURE_CORE:
        observation = RW_FIGURE_DEFAULTS if profile == FIGURE_PROFILE else RW_SITE_STATISTICS
        if (wiki != 'rwwiktionary' or language != 'rw' or (date, raw_sha) != observation or
                general.get('rtl') is not False or general.get('server') != '//rw.wiktionary.org' or
                general.get('case') != 'case-sensitive' or general.get('generator') != 'MediaWiki 1.48.0-wmf.6'):
            raise ValueError('Unreviewed Rwandan site-info observation')
        if profile == FIGURE_PROFILE:
            options = result.get('defaultoptions')
            if (general.get('thumblimits') != {'0': 180, '1': 250, '2': 400} or
                    not isinstance(options, dict) or type(options.get('thumbsize')) is not int or options['thumbsize'] != 1):
                raise ValueError('Unreviewed Rwandan Figure defaults')
        elif set(result) != {'general', 'statistics'} or general.get('mainpage') != 'Main Page':
            raise ValueError('Unreviewed Rwandan site statistics')
    if core == ID_FIGURE_CORE and wiki == 'idwiktionary' and (language != 'id' or
            (date, raw_sha) != ID_FIGURE_DEFAULTS or general.get('rtl') is not False or
            general.get('server') != '//id.wiktionary.org' or general.get('case') != 'case-sensitive' or
            general.get('generator') != 'MediaWiki 1.48.0-wmf.6' or
            general.get('thumblimits') != {'0': 180, '1': 250, '2': 400} or
            not isinstance(result.get('defaultoptions'), dict) or
            result['defaultoptions'].get('thumbsize') != 1):
        raise ValueError('Unreviewed Indonesian Figure defaults')
    if core == VI_FIGURE_CORE and wiki in ('viwiktionary', 'fywiktionary', 'tiwiktionary') and (
            language != wiki[:-len('wiktionary')] or (date, raw_sha) != file_defaults_observation(core, wiki) or
            general.get('rtl') is not False or general.get('server') != f'//{language}.wiktionary.org' or
            general.get('case') != 'case-sensitive' or
            general.get('generator') != 'MediaWiki 1.48.0-wmf.6' or
            general.get('thumblimits') != {'0': 180, '1': 250, '2': 400} or
            not isinstance(result.get('defaultoptions'), dict) or
            result['defaultoptions'].get('thumbsize') != 1):
        raise ValueError(f'Unreviewed Figure defaults for {wiki}')
    if core == ID_FIGURE_CORE and wiki == 'roa_rupwiktionary' and (
            language != 'rup' or profile != FIGURE_PROFILE or
            (date, raw_sha) != ROA_FIGURE_DEFAULTS or general.get('rtl') is not False or
            general.get('server') != '//roa-rup.wiktionary.org' or general.get('case') != 'case-sensitive' or
            general.get('generator') != 'MediaWiki 1.48.0-wmf.6' or
            general.get('thumblimits') != {'0': 180, '1': 250, '2': 400} or
            not isinstance(result.get('defaultoptions'), dict) or
            result['defaultoptions'].get('thumbsize') != 1):
        raise ValueError('Unreviewed Aromanian Figure defaults')
    binding = file_defaults_observation(core, wiki, profile)
    if binding is not None:
        reviewed_date, reviewed_sha = binding
        if (raw_sha != reviewed_sha or (date is not None and date != reviewed_date)
                or (core in (FIGURE_CSB_CORE, SELECTED_JPEG_CORE, SD_FIGURE_CORE) and date is None)):
            raise ValueError('Unreviewed Figure default-options observation')
    legacy.validate_server(general.get('server'))
    stamp(general.get('time'))
    counters = result.get('statistics')
    if not isinstance(counters, dict) or any(type(counters.get(key)) is not int
            or not 0 <= counters[key] <= MAX_INTEGER for key in FIELDS.values()):
        raise ValueError('Missing or invalid complete site statistics')
    query(profile)
    if profile == FIGURE_PROFILE:
        figure_thumbnail_width(result)
        if core == SD_FIGURE_CORE and wiki == 'sdwiktionary' and general.get('rtl') is not True:
            raise ValueError('Missing reviewed Sindhi Figure direction')
    return result


def file_defaults_observation(core, wiki, profile=FIGURE_PROFILE):
    if wiki == 'gvwiktionary' and profile == FIGURE_PROFILE and isinstance(core, str) and core in GV_FIGURE_EPOCHS:
        return GV_FIGURE_EPOCHS[core][1]
    if core == IG_FIGURE_CORE and wiki == 'igwiktionary' and profile == FIGURE_PROFILE:
        return IG_FIGURE_DEFAULTS
    if core == RW_FIGURE_CORE and wiki == 'rwwiktionary' and profile == FIGURE_PROFILE:
        return RW_FIGURE_DEFAULTS
    if core == GD_CHR_STATISTICS_CORE and wiki == 'chrwiktionary' and profile == FIGURE_PROFILE:
        return CHR_FIGURE_DEFAULTS
    if core == FJ_FIGURE_CORE and wiki == 'fjwiktionary' and profile == FIGURE_PROFILE:
        return FJ_FIGURE_DEFAULTS
    if core == ID_FIGURE_CORE and wiki == 'roa_rupwiktionary':
        return ROA_FIGURE_DEFAULTS
    if core == ID_FIGURE_CORE and wiki == 'tiwiktionary':
        return TI_FIGURE_DEFAULTS
    if core == FY_FIGURE_CORE and wiki == 'fywiktionary':
        return FY_FIGURE_DEFAULTS
    if core == VI_FIGURE_CORE and wiki == 'viwiktionary':
        return VI_FIGURE_DEFAULTS
    if core == ID_FIGURE_CORE and wiki == 'idwiktionary':
        return ID_FIGURE_DEFAULTS
    if core == OR_FIGURE_DEFAULTS_CORE and wiki == 'orwiktionary':
        return OR_FIGURE_DEFAULTS
    if core == SELECTED_JPEG_CORE and isinstance(wiki, str) and wiki in SELECTED_JPEG_DEFAULTS:
        return SELECTED_JPEG_DEFAULTS[wiki]
    if core == SD_FIGURE_CORE and wiki == 'sdwiktionary':
        return SD_FIGURE_DEFAULTS
    if core == FIGURE_CSB_CORE and wiki == 'csbwiktionary':
        return FIGURE_CSB_DEFAULTS
    if core == FIGURE_WMF5_CORE and isinstance(wiki, str):
        return FIGURE_WMF5_DEFAULTS.get(wiki)
    if core == FIGURE_MON_CORE and isinstance(wiki, str):
        return FIGURE_CURRENT_DEFAULTS.get(wiki)
    return None


def reviewed_source(core, profile, wiki):
    return (core in CORE_PROFILES or core == WMF6_SITEINFO_CORE
            or (core == WMF9_SITEINFO_CORE and profile in (PROFILE, FIGURE_PROFILE))
            or (core == GD_CHR_STATISTICS_CORE and profile == PROFILE
                and isinstance(wiki, str) and wiki in GD_CHR_SITE_STATISTICS)
            or (core == FJ_FIGURE_CORE and wiki == 'fjwiktionary' and profile == PROFILE)
            or (core == TT_STATISTICS_CORE and wiki == 'ttwiktionary' and profile == PROFILE)
            or (core == RW_FIGURE_CORE and wiki == 'rwwiktionary' and profile == PROFILE)
            or (core == GV_STATISTICS_CORE and wiki == 'gvwiktionary' and profile == PROFILE)
            or (core == AB_STATISTICS_CORE and wiki == 'abwiktionary' and profile == PROFILE)
            or (core == DV_STATISTICS_CORE and wiki == 'dvwiktionary' and profile == PROFILE)
            or (core == SEPTEMBER_EN_CORE and wiki == 'enwiktionary' and profile in SEPTEMBER_EN_OBSERVATIONS)
            or (profile == FIGURE_PROFILE and file_defaults_observation(core, wiki) is not None))


def scribunto_reference(core):
    if core == WMF9_SITEINFO_CORE:
        return WMF9_SITEINFO_SCRIBUNTO
    if core in (GV_STATISTICS_CORE, GV_WMF7_FIGURE_CORE):
        return GV_STATISTICS_SCRIBUNTO
    if core == GV_FIGURE_CORE:
        return GV_FIGURE_SCRIBUNTO
    if core == AB_STATISTICS_CORE:
        return AB_STATISTICS_SCRIBUNTO
    if core == DV_STATISTICS_CORE:
        return DV_STATISTICS_SCRIBUNTO
    if core in (FJ_FIGURE_CORE, GD_CHR_STATISTICS_CORE, RW_FIGURE_CORE):
        return FJ_FIGURE_SCRIBUNTO
    if core in (WMF6_SITEINFO_CORE, SELECTED_JPEG_CORE, SD_FIGURE_CORE, ID_FIGURE_CORE):
        return WMF6_SITEINFO_SCRIBUNTO
    # These observed core revisions select Scribunto with the same pinned library leaves.
    return FIGURE_WMF5_SCRIBUNTO if core in (FIGURE_WMF5_CORE, FIGURE_MON_CORE, SEPTEMBER_EN_CORE, FIGURE_CSB_CORE) else SCRIBUNTO


def render(data, config, retrieved, raw_sha):
    result = response(data, config['wiki'], config['content_language'], config['profile'], raw_sha=raw_sha, date=config['date'])
    if (result['general']['git-hash'] == GV_STATISTICS_CORE
            and config['namespace_registry_sha256'] != GV_STATISTICS_NAMESPACE):
        raise ValueError('Unreviewed Manx statistics namespace registry')
    if (result['general']['git-hash'] == TT_STATISTICS_CORE and config['wiki'] == 'ttwiktionary'
            and config['namespace_registry_sha256'] != TT_STATISTICS_NAMESPACE):
        raise ValueError('Unreviewed Tatar statistics namespace registry')
    if (result['general']['git-hash'] == AB_STATISTICS_CORE
            and config['namespace_registry_sha256'] != AB_STATISTICS_NAMESPACE):
        raise ValueError('Unreviewed Abkhazian statistics namespace registry')
    if (result['general']['git-hash'] == DV_STATISTICS_CORE and config['wiki'] == 'dvwiktionary'
            and config['namespace_registry_sha256'] != DV_STATISTICS_NAMESPACE):
        raise ValueError('Unreviewed Divehi statistics namespace registry')
    if (result['general']['git-hash'] in GV_FIGURE_EPOCHS
            and config['namespace_registry_sha256'] != GV_FIGURE_NAMESPACE):
        raise ValueError('Unreviewed Manx Figure namespace registry')
    if (result['general']['git-hash'] == IG_FIGURE_CORE and config['wiki'] == 'igwiktionary'
            and config['namespace_registry_sha256'] != IG_FIGURE_NAMESPACE):
        raise ValueError('Unreviewed Igbo Figure defaults namespace registry')
    if (result['general']['git-hash'] == GD_CHR_STATISTICS_CORE
            and config['namespace_registry_sha256'] != GD_CHR_SITE_STATISTICS[config['wiki']][2]):
        raise ValueError('Unreviewed site statistics namespace registry')
    if result['general']['git-hash'] == RW_FIGURE_CORE and config['namespace_registry_sha256'] != RW_FIGURE_NAMESPACE:
        raise ValueError('Unreviewed Rwandan Figure namespace registry')
    if result['general']['git-hash'] == FJ_FIGURE_CORE and config['namespace_registry_sha256'] != FJ_FIGURE_NAMESPACE:
        raise ValueError('Unreviewed Fijian Figure namespace registry')
    if (config['wiki'] == 'sdwiktionary' and config['profile'] == FIGURE_PROFILE
            and result['general']['git-hash'] == SD_FIGURE_CORE
            and config['namespace_registry_sha256'] != SD_FIGURE_NAMESPACE):
        raise ValueError('Unreviewed Sindhi Figure namespace registry')
    if result['general']['git-hash'] == ID_FIGURE_CORE and config['wiki'] == 'idwiktionary' and (
            config['namespace_registry_sha256'] != ID_FIGURE_NAMESPACE):
        raise ValueError('Unreviewed Indonesian Figure namespace registry')
    if result['general']['git-hash'] == VI_FIGURE_CORE and config['wiki'] == 'viwiktionary' and (
            config['namespace_registry_sha256'] != VI_FIGURE_NAMESPACE):
        raise ValueError('Unreviewed Vietnamese Figure namespace registry')
    if result['general']['git-hash'] == FY_FIGURE_CORE and config['wiki'] == 'fywiktionary' and (
            config['namespace_registry_sha256'] != FY_FIGURE_NAMESPACE):
        raise ValueError('Unreviewed West Frisian Figure namespace registry')
    if (config['wiki'] == 'tiwiktionary' and result['general']['git-hash'] == ID_FIGURE_CORE
            and config['namespace_registry_sha256'] != TI_FIGURE_NAMESPACE):
        raise ValueError('Unreviewed Tigrinya Figure namespace registry')
    if (config['wiki'] == 'roa_rupwiktionary' and result['general']['git-hash'] == ID_FIGURE_CORE
            and config['namespace_registry_sha256'] != ROA_FIGURE_NAMESPACE):
        raise ValueError('Unreviewed Aromanian Figure namespace registry')
    return evidence.encoded({'schema': HEADER, **config, 'temporal_scope': 'current-api-observation',
        'retrieved_utc': retrieved, 'raw_response_sha256': raw_sha, 'query': result})


def payload(root, *, embedded=False):
    rows = {}
    for path in root.iterdir():
        if path.name in (MANIFEST, COMPLETE):
            continue
        if path.name != SNAPSHOT and not path.name.startswith(PREFIX):
            # An outer Figure capture verifies its own complete inventory. Its
            # site-info component still has this exact independently replayed
            # manifest, HTTP history and original projection.
            if embedded:
                continue
            raise ValueError('Unexpected capture artifact: ' + path.name)
        raw = evidence.small(path, MAX_RESPONSE)
        rows[path.name] = {'size': len(raw), 'sha256': evidence.digest(raw)}
    return dict(sorted(rows.items()))


def capture(args, transport=None, sleep=time.sleep):
    if not 0 <= args.delay <= 60 or not 1 <= args.wall_seconds <= 3600:
        raise ValueError('Invalid capture bounds')
    namespace = evidence.small(args.namespace_registry, MAX_RESPONSE)
    language = namespace_identity(namespace, args.wiki, args.date)
    sources = primary_sources(args.primary_sources, getattr(args, 'primary_sources_prefix', ''))
    profile = FIGURE_PROFILE if getattr(args, 'figure_defaults', False) else PROFILE
    config = {'wiki': args.wiki, 'date': args.date, 'content_language': language,
              'namespace_registry_sha256': evidence.digest(namespace), 'profile': profile}
    identity = producer()
    root = Path(args.output)
    root.mkdir(parents=True, exist_ok=False)
    started, deadline = evidence.utc(), time.monotonic() + args.wall_seconds
    try:
        evidence.put(root / (PREFIX + 'namespace-registry.tsv'), namespace)
        for name, raw in sources.items():
            evidence.put(root / (PREFIX + 'source-' + name), raw)
        url = evidence.wiktionary_api(args.wiki) + '?' + urllib.parse.urlencode(sorted(query(profile).items()))
        request = {'url': url, 'query': query(profile), **config}
        evidence.document(root / (PREFIX + 'request.json'), request)
        accepted = None
        for attempt in range(1, 5):
            if time.monotonic() >= deadline:
                raise ValueError('Capture deadline reached')
            name = PREFIX + f'{attempt:02d}'
            receipt = {'request': PREFIX + 'request.json', 'started_utc': evidence.utc()}
            retry, headers = False, {}
            try:
                status, headers, raw = (transport or evidence.get_response)(url, min(30, deadline - time.monotonic()))
                receipt.update(status=status, response=name + '.raw.json', response_bytes=len(raw),
                    response_sha256=evidence.digest(raw), headers={k.lower(): v for k, v in headers.items()
                    if k.lower() in ('date', 'content-type', 'retry-after', 'etag')})
                evidence.put(root / receipt['response'], raw)
                if len(raw) > MAX_RESPONSE:
                    raise ValueError('Oversized API response')
                if status != 200:
                    retry = status in (429, 500, 502, 503, 504)
                    raise ValueError('HTTP status ' + str(status))
                data = evidence.decode(raw)
                if isinstance(data, dict) and isinstance(data.get('error'), dict):
                    retry = data['error'].get('code') in ('maxlag', 'ratelimited', 'readonly')
                response(data, args.wiki, language, profile, raw_sha=receipt['response_sha256'], date=args.date)
                primary_sources(root, PREFIX + 'source-', core=data['query']['general']['git-hash'])
                receipt.update(accepted=True, ended_utc=evidence.utc())
                evidence.document(root / (name + '.receipt.json'), receipt)
                accepted = name + '.receipt.json'
                break
            except (ValueError, OSError) as error:
                receipt.update(accepted=False, ended_utc=evidence.utc(), error=str(error))
                evidence.document(root / (name + '.receipt.json'), receipt)
                if not (retry or isinstance(error, OSError)) or attempt == 4:
                    raise
                retry_after = next((str(v) for k, v in headers.items() if k.lower() == 'retry-after'), '')
                if retry_after and not retry_after.isdigit():
                    raise ValueError('Unsupported Retry-After') from error
                wait = max(args.delay, 2**(attempt-1), int(retry_after or 0))
                if wait > 60 or time.monotonic() + wait >= deadline:
                    raise ValueError('Retry exceeds bounded deadline') from error
                sleep(wait)
        output = render(data, config, receipt['ended_utc'], evidence.digest(raw))
        if producer() != identity or evidence.small(args.namespace_registry, MAX_RESPONSE) != namespace:
            raise ValueError('Capture producer or namespace changed')
        evidence.put(root / SNAPSHOT, output)
        core = data['query']['general']['git-hash']
        manifest = {'schema': SCHEMA, **config, **identity, 'core': core, 'scribunto': scribunto_reference(core),
            'temporal_scope': 'current-api-observation', 'dump_date': None,
            'started_utc': started, 'retrieved_utc': receipt['ended_utc'], 'accepted_receipt': accepted,
            'source_url': url, 'output_sha256': evidence.digest(output), 'output_bytes': len(output),
            'artifacts': payload(root)}
        evidence.document(root / MANIFEST, manifest)
        verify(root, require_complete=False)
        evidence.document(root / COMPLETE, {'schema': SCHEMA, 'manifest_sha256': evidence.digest(evidence.small(root / MANIFEST, MAX_MANIFEST))})
        return manifest
    except BaseException as error:
        for name in (SNAPSHOT, MANIFEST, COMPLETE):
            path = root / name
            if path.exists():
                path.rename(root / (name + '.unverified'))
        evidence.document(root / (PREFIX + 'failure.json'), {'ended_utc': evidence.utc(), 'error': str(error)})
        raise


def revalidate(root, failure_sha256):
    """Qualify one retained HTTP 200 after a source-profile review, without HTTP.

    The failed receipt and failure record remain immutable. Acceptance belongs to
    this verifier and is explicit in the new manifest, not the original receipt.
    """
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        raise ValueError('Unsafe capture directory')
    expected_files = {PREFIX+'request.json', PREFIX+'namespace-registry.tsv',
                      *(PREFIX+'source-'+name for name in SOURCE_PINS),
                      PREFIX+'01.raw.json', PREFIX+'01.receipt.json', PREFIX+'failure.json'}
    if {p.name for p in root.iterdir()} != expected_files:
        raise ValueError('Revalidation requires an untouched first-attempt source refusal')
    before = payload(root)
    failure_raw = evidence.small(root/(PREFIX+'failure.json'), MAX_MANIFEST)
    if evidence.digest(failure_raw) != failure_sha256:
        raise ValueError('Retained failure identity mismatch')
    receipt_raw = evidence.small(root/(PREFIX+'01.receipt.json'), MAX_MANIFEST)
    receipt = evidence.decode(receipt_raw)
    failure = evidence.decode(failure_raw)
    if (receipt.get('accepted') is not False or receipt.get('status') != 200
            or receipt.get('error') != 'Site-info edition/language/source mismatch'
            or failure.get('error') != receipt['error']):
        raise ValueError('Only a retained HTTP 200 source-profile refusal may be revalidated')
    request = evidence.decode(evidence.small(root/(PREFIX+'request.json'), MAX_MANIFEST))
    config = {key: request[key] for key in ('wiki', 'date', 'content_language', 'namespace_registry_sha256', 'profile')}
    namespace = evidence.small(root/(PREFIX+'namespace-registry.tsv'), MAX_RESPONSE)
    if (namespace_identity(namespace, config['wiki'], config['date']) != config['content_language']
            or evidence.digest(namespace) != config['namespace_registry_sha256']):
        raise ValueError('Revalidation namespace binding mismatch')
    primary_sources(root, PREFIX+'source-')
    url = evidence.wiktionary_api(config['wiki'])+'?'+urllib.parse.urlencode(sorted(query(config['profile']).items()))
    if request != {'url': url, 'query': query(config['profile']), **config}:
        raise ValueError('Unrequested site-info query')
    if receipt.get('request') != PREFIX+'request.json' or receipt.get('response') != PREFIX+'01.raw.json':
        raise ValueError('Revalidation receipt path mismatch')
    raw = evidence.small(root/receipt['response'], MAX_RESPONSE)
    if receipt.get('response_bytes') != len(raw) or receipt.get('response_sha256') != evidence.digest(raw):
        raise ValueError('Response receipt hash mismatch')
    if not stamp(receipt['started_utc']) <= stamp(receipt['ended_utc']) <= stamp(failure['ended_utc']):
        raise ValueError('Invalid retained refusal chronology')
    data = evidence.decode(raw)
    output = render(data, config, receipt['ended_utc'], evidence.digest(raw))
    primary_sources(root, PREFIX + 'source-', core=data['query']['general']['git-hash'])
    reviewed = evidence.utc()
    if stamp(reviewed) < stamp(failure['ended_utc']):
        raise ValueError('Revalidation predates retained refusal')
    identity = producer()
    core = data['query']['general']['git-hash']
    manifest = {'schema': SCHEMA, **config, **identity, 'core': core, 'scribunto': scribunto_reference(core),
        'temporal_scope': 'current-api-observation', 'dump_date': None,
        'started_utc': receipt['started_utc'], 'retrieved_utc': receipt['ended_utc'],
        'accepted_receipt': PREFIX+'01.receipt.json',
        'revalidation': {'kind': 'retained-source-profile-refusal', 'reviewed_utc': reviewed,
            'receipt_sha256': evidence.digest(receipt_raw), 'failure_sha256': failure_sha256},
        'source_url': url, 'output_sha256': evidence.digest(output), 'output_bytes': len(output)}
    if payload(root) != before or producer() != identity:
        raise ValueError('Retained capture or revalidation producer changed')
    evidence.put(root/SNAPSHOT, output)
    manifest['artifacts'] = payload(root)
    evidence.document(root/MANIFEST, manifest)
    verify(root, require_complete=False)
    evidence.document(root/COMPLETE, {'schema': SCHEMA,
        'manifest_sha256': evidence.digest(evidence.small(root/MANIFEST, MAX_MANIFEST))})
    return manifest


def separate_writer_defaults(manifest):
    return ((manifest['wiki'] == 'sdwiktionary' and manifest['core'] == SD_FIGURE_CORE)
            or (manifest['wiki'] == 'fywiktionary' and manifest['core'] == FY_FIGURE_CORE))


def verify(root, require_complete=True, *, embedded=False):
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        raise ValueError('Unsafe capture directory')
    raw_manifest = evidence.small(root / MANIFEST, MAX_MANIFEST)
    manifest = evidence.decode(raw_manifest)
    if (not isinstance(manifest, dict) or manifest.get('schema') != SCHEMA or manifest.get('profile') not in (PROFILE, FIGURE_PROFILE)
            or not reviewed_source(manifest.get('core'), manifest.get('profile'), manifest.get('wiki'))
            or manifest.get('scribunto') != scribunto_reference(manifest.get('core'))
            or manifest.get('temporal_scope') != 'current-api-observation' or manifest.get('dump_date') is not None):
        raise ValueError('Unreviewed site-info capture profile or producer')
    if embedded and separate_writer_defaults(manifest):
        raise ValueError('Figure defaults are scoped to the separate Writer defaults input')
    validate_producer_provenance(manifest)
    if require_complete and evidence.decode(evidence.small(root / COMPLETE, MAX_MANIFEST)) != {
            'schema': SCHEMA, 'manifest_sha256': evidence.digest(raw_manifest)}:
        raise ValueError('Capture completion mismatch')
    if manifest.get('artifacts') != payload(root, embedded=embedded):
        raise ValueError('Capture evidence inventory mismatch')
    primary_sources(root, PREFIX + 'source-', core=manifest['core'])
    namespace = evidence.small(root / (PREFIX + 'namespace-registry.tsv'), MAX_RESPONSE)
    language = namespace_identity(namespace, manifest['wiki'], manifest['date'])
    config = {k: manifest[k] for k in ('wiki', 'date', 'content_language', 'namespace_registry_sha256', 'profile')}
    if language != config['content_language'] or evidence.digest(namespace) != config['namespace_registry_sha256']:
        raise ValueError('Capture namespace binding mismatch')
    request = evidence.decode(evidence.small(root / (PREFIX + 'request.json'), MAX_MANIFEST))
    url = evidence.wiktionary_api(config['wiki']) + '?' + urllib.parse.urlencode(sorted(query(config['profile']).items()))
    if request != {'url': url, 'query': query(config['profile']), **config} or manifest.get('source_url') != url:
        raise ValueError('Unrequested site-info query')
    accepted = manifest.get('accepted_receipt')
    if not isinstance(accepted, str) or not re.fullmatch(r'site-info\.0[1-4]\.receipt\.json', accepted):
        raise ValueError('Invalid accepted receipt')
    number = int(accepted.split('.')[1])
    revalidation = manifest.get('revalidation')
    if revalidation is not None:
        if (not isinstance(revalidation, dict) or set(revalidation) != {
                'kind', 'reviewed_utc', 'receipt_sha256', 'failure_sha256'}
                or revalidation.get('kind') != 'retained-source-profile-refusal' or number != 1):
            raise ValueError('Invalid retained-response revalidation')
        failure_raw = evidence.small(root/(PREFIX+'failure.json'), MAX_MANIFEST)
        failure = evidence.decode(failure_raw)
        original_receipt = evidence.small(root/accepted, MAX_MANIFEST)
        if (evidence.digest(failure_raw) != revalidation['failure_sha256']
                or evidence.digest(original_receipt) != revalidation['receipt_sha256']
                or failure.get('error') != 'Site-info edition/language/source mismatch'
                or not stamp(manifest['retrieved_utc']) <= stamp(failure['ended_utc']) <= stamp(revalidation['reviewed_utc'])):
            raise ValueError('Revalidation differs from original refusal')
    expected_files = {SNAPSHOT, PREFIX+'request.json', PREFIX+'namespace-registry.tsv',
                      *(PREFIX+'source-'+name for name in SOURCE_PINS)}
    if revalidation is not None:
        expected_files.add(PREFIX+'failure.json')
    previous = stamp(manifest['started_utc'])
    for attempt in range(1, number+1):
        name = PREFIX + f'{attempt:02d}'
        receipt_name = name + '.receipt.json'
        expected_files.add(receipt_name)
        receipt = evidence.decode(evidence.small(root / receipt_name, MAX_MANIFEST))
        start, end = stamp(receipt.get('started_utc')), stamp(receipt.get('ended_utc'))
        expected_acceptance = attempt == number and revalidation is None
        if (revalidation is not None and (receipt.get('error') != 'Site-info edition/language/source mismatch'
                or receipt.get('status') != 200)):
            raise ValueError('Revalidation lacks original HTTP 200 source refusal')
        if start < previous or end < start or receipt.get('request') != PREFIX+'request.json' or receipt.get('accepted') is not expected_acceptance:
            raise ValueError('Invalid receipt order or acceptance')
        previous = end
        if 'response' in receipt:
            if receipt['response'] != name+'.raw.json':
                raise ValueError('Unsafe or mismatched response path')
            expected_files.add(receipt['response'])
            raw = evidence.small(root / receipt['response'], MAX_RESPONSE)
            if receipt.get('response_bytes') != len(raw) or receipt.get('response_sha256') != evidence.digest(raw):
                raise ValueError('Response receipt hash mismatch')
        elif attempt == number:
            raise ValueError('Accepted response absent')
        if attempt == number:
            if receipt.get('status') != 200 or receipt['ended_utc'] != manifest['retrieved_utc']:
                raise ValueError('Accepted HTTP or observation mismatch')
            observed = evidence.decode(raw)
            expected = render(observed, config, receipt['ended_utc'], evidence.digest(raw))
            if manifest['core'] != observed['query']['general']['git-hash']:
                raise ValueError('Site-info manifest core differs from API observation')
    if set(manifest['artifacts']) != expected_files:
        raise ValueError('Unexpected or incomplete retry inventory')
    if (evidence.small(root / SNAPSHOT, MAX_RESPONSE) != expected or manifest.get('output_bytes') != len(expected)
            or manifest.get('output_sha256') != evidence.digest(expected)):
        raise ValueError('Site-info projection differs from complete API response')
    return manifest


def validate_snapshot(path, wiki=None, date=None, *, file_defaults=False):
    path = Path(path)
    if path.name != SNAPSHOT:
        raise ValueError('Unexpected site-info snapshot filename')
    manifest = verify(path.parent)
    if separate_writer_defaults(manifest):
        raise ValueError('Figure defaults are scoped to the separate Writer defaults input')
    defaults_only = (file_defaults_observation(manifest['core'], manifest['wiki'], manifest['profile']) is not None
                     or (manifest['core'] == SEPTEMBER_EN_CORE and manifest['profile'] == FIGURE_PROFILE))
    if (file_defaults and manifest['profile'] == PROFILE
            and (manifest['core'] in (GD_CHR_STATISTICS_CORE, DV_STATISTICS_CORE, GV_STATISTICS_CORE, WMF9_SITEINFO_CORE)
                 or (manifest['core'] == TT_STATISTICS_CORE and manifest['wiki'] == 'ttwiktionary'))):
        raise ValueError('Site statistics do not contain file defaults')
    if file_defaults and manifest['core'] == FJ_FIGURE_CORE and manifest['profile'] != FIGURE_PROFILE:
        raise ValueError('Fijian file defaults require their own same-response observation')
    if defaults_only and not file_defaults:
        raise ValueError('This default-options observation is scoped to the ImageInfo source binding')
    if (wiki is not None and manifest['wiki'] != wiki) or (date is not None and manifest['date'] != date):
        raise ValueError('Site-info edition/date mismatch')
    return manifest


def capture_artifacts(path, manifest=None, *, file_defaults=False):
    validated = validate_snapshot(path, file_defaults=file_defaults)
    if manifest is not None and validated != manifest:
        raise ValueError('Capture changed during pinning')
    return {**{name: row['sha256'] for name, row in validated['artifacts'].items()},
            **{name: evidence.digest(evidence.small(Path(path).with_name(name), MAX_MANIFEST))
               for name in (MANIFEST, COMPLETE)}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    check = sub.add_parser('verify'); check.add_argument('output', type=Path)
    recover = sub.add_parser('revalidate', help='Qualify a retained HTTP 200 after source review without another request')
    recover.add_argument('output', type=Path)
    recover.add_argument('--failure-sha256', required=True)
    collect = sub.add_parser('capture')
    for name in ('wiki', 'date'):
        collect.add_argument('--'+name, required=True)
    for name in ('namespace-registry', 'primary-sources', 'output'):
        collect.add_argument('--'+name, type=Path, required=True)
    collect.add_argument('--delay', type=float, default=1)
    collect.add_argument('--wall-seconds', type=int, default=180)
    collect.add_argument('--figure-defaults', action='store_true',
                         help='Capture thumbnail defaults together with general info and statistics')
    args = parser.parse_args()
    if args.command == 'capture' and args.delay < 1:
        parser.error('Network retries require at least one second of spacing')
    result = (capture(args) if args.command == 'capture' else
              revalidate(args.output, args.failure_sha256) if args.command == 'revalidate' else verify(args.output))
    print(json.dumps({key: result[key] for key in ('wiki','date','output_sha256','retrieved_utc')}))


if __name__ == '__main__':
    main()

"""Identify a local compiler input requested by a complete semantic Lua diagnostic.

The caller establishes span ownership. These are reported requests, not proof
that the input is still missing and not a license to fetch it or to infer nil.
"""
import re

from edition_publication import MISSING_EXPANSION_INPUT_ERRORS

# Keep the exact terminal spellings used for source-defect waiver refusal.
# Some Lua module titles themselves contain a colon.
_DETAIL = re.compile(
    r': (?P<detail>Wikibase (?:(?P<operation>entity|entity-term|entity-text) snapshot missing entity=(?P<entity>[QPL][0-9]+(?:-[FS][0-9]+)?)'
    r'|sitelink snapshot missing entity=(?P<site_entity>\S+) site=(?P<site>\S+)'
    r'|page-link snapshot missing title=(?P<title>.+))'
    r'|Site statistics snapshot missing field=(?P<field>pages|articles|files|edits|users|activeUsers|admins'
    r'|(?ai:numberof(?:pages|articles|files|edits|users|activeusers|admins))))\Z')


def missing_snapshot(message):
    if not isinstance(message, str) or not message.startswith('Lua error in '):
        return None
    m = _DETAIL.search(message)
    if not m:
        # A rendered native error can carry just the expansion error name,
        # not the requested filename, message or language. Do not guess a key.
        module, _, reason = message[len('Lua error in '):].partition(': ')
        if module and reason in MISSING_EXPANSION_INPUT_ERRORS:
            return reason, dict(operation='expansion', error=reason)
        return None
    if m['entity'] is not None:
        key = dict(operation=m['operation'], entity=m['entity'])
    elif m['site'] is not None:
        key = dict(operation='sitelink', entity=m['site_entity'], site=m['site'])
    elif m['title'] is not None:
        key = dict(operation='page-link', title=m['title'])
    else:
        key = dict(operation='site-statistics', field=m['field'])
    return m['detail'], key

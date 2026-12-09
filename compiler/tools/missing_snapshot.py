"""Identify a local compiler input requested by a complete semantic Lua diagnostic.

The caller establishes span ownership. These are reported requests, not proof
that the input is still missing and not a license to fetch it or to infer nil.
"""
import re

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
        from edition_publication import MISSING_EXPANSION_INPUT_ERRORS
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


_SCRIPT_CLASS = re.compile(r'(?:^|[ \t\n\f\r])scribunto-error(?:$|[ \t\n\f\r])')


def script_error_span(span):
    classes = span.get('classes')
    return (isinstance(classes, str) and 'scribunto-error' in classes
            and span.get('kind') in ('text', 'link', 'external_link') and _SCRIPT_CLASS.search(classes) is not None)


def marked_request(span):
    """Never infer a missing-input request from unmarked definition text."""
    if script_error_span(span):
        parsed = missing_snapshot(span.get('text'))
        if parsed is not None:
            return parsed[1]
    return None


def marked_requests(value):
    if isinstance(value, dict):
        if (request := marked_request(value)) is not None:
            yield request
        value = value.values()
    elif not isinstance(value, list):
        return
    for child in value:
        if isinstance(child, (dict, list)):
            yield from marked_requests(child)

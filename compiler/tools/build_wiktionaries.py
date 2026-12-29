#!/usr/bin/env python3
"""Build every fully downloaded snapshot; publish verified extreme-XZ blobs."""
import sys as _prepared_bootstrap_sys
if _prepared_bootstrap_sys._xoptions.get('wikidict_prepared_source')=='1':
    _prepared_bootstrap_sys.path=[_prepared_bootstrap_sys._stdlib_dir,
                                  _prepared_bootstrap_sys._stdlib_dir+'/lib-dynload']
import argparse
import errno
import bz2
try:
    from compression import zstd
except ImportError:
    zstd = None
import concurrent.futures
from collections import defaultdict, deque, namedtuple
from contextlib import contextmanager, ExitStack
from contextvars import copy_context
import fcntl
from functools import lru_cache
import gzip
import hashlib
import itertools
import inspect
import json
import lzma
import os
import re
import resource
from pathlib import Path
import stat
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import zlib


def _script_source_root():
    tools = Path(__file__).resolve().parent
    return tools.parent.parent if tools.name == 'tools' and tools.parent.name == 'compiler' else tools.parent


def _project_tools():
    relocated = PROJECT / 'compiler/tools'
    return relocated if relocated.is_dir() else PROJECT / 'tools'


def _python_tool_source(name):
    return name.startswith(('tools/', 'compiler/tools/')) and name.endswith('.py') and not Path(name).name.startswith('test_')


def sha256_file(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def _read_prepared_metadata(path, expected=None, *, allow_mode=False):
    """Read the JSON and its content descriptor from the same file opening."""
    if not path.is_absolute() or any(p.is_symlink() for p in (path, *path.parents)):
        raise ValueError('Unsafe prepared authorization metadata')
    if expected is not None and not path.is_file():
        raise ValueError('Unsafe prepared authorization metadata')
    before = path.stat()
    if not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid():
        raise ValueError('Unsafe prepared authorization metadata')
    if not 0 < before.st_size <= 64 * 1024 * 1024:
        raise ValueError('Prepared metadata exceeds the existing seal bound')
    with path.open('rb') as source:
        raw = source.read(before.st_size + 1)
        opened = os.fstat(source.fileno())
    after = path.stat()
    fields = ('st_dev', 'st_ino', 'st_mode', 'st_size', 'st_mtime_ns', 'st_ctime_ns')
    if len(raw) != before.st_size or any(getattr(before, k) != getattr(info, k) for info in (opened, after) for k in fields):
        raise ValueError('Prepared metadata changed during authentication')
    observed = dict(path=str(path), bytes=len(raw), sha256=hashlib.sha256(raw).hexdigest())
    if expected is not None and allow_mode and 'mode' in expected:
        mode = expected['mode']
        if type(mode) is not int or not 0 <= mode <= 0o777 or stat.S_IMODE(opened.st_mode) != mode:
            raise ValueError('Prepared metadata mode changed during authentication')
        observed['mode'] = mode
    if expected is not None and (set(expected) != set(observed) or expected['bytes'] != len(raw)
                                 or expected['sha256'] != observed['sha256']):
        raise ValueError('Prepared metadata changed during authentication')
    return observed, json.loads(raw)


def prepared_metadata(reference):
    return _read_prepared_metadata(Path(reference['path']), reference)[1]


def retained_source_manifest(reference):
    """Native emission may additionally bind the mode of the source manifest itself."""
    return _read_prepared_metadata(Path(reference['path']), reference, allow_mode=True)[1]


class PreparedSourceGeneration:
    """Consume an explicitly parent-bound generation; never discover/rebuild one.

    This object is not a ready-marker policy. Its caller must authenticate the
    parent authorization descriptor against the existing attempt/config before
    constructing it. The default builder never constructs or installs a scope.
    """
    def __init__(self, record, *, source, build_identity, now_unix, context, _authenticated_roles=None):
        import extraction_cache as cache
        import copy
        if (record.get('schema') != 'wikidict.prepared-source-generation.v1'
                or record.get('source') != source
                or record.get('build_identity') != build_identity
                or record.get('now_unix') != now_unix
                or record.get('context') != context):
            raise ValueError('Prepared generation does not match the original attempt')
        if build_identity.get('source')!=source.get('fingerprint'):
            raise ValueError('Prepared build identity belongs to another qualified source')
        self.record = copy.deepcopy(record)
        self.identity = copy.deepcopy(build_identity)
        record = self.record
        self.cache = cache
        self.retired = False
        if record.get('python_tooling')!=build_identity.get('python_tooling'):
            raise ValueError('Prepared original Python catalog differs from build identity')
        bootstrap=globals().get('_PREPARED_BOOTSTRAP_PYTHON_GUARD')
        self._python_stamps = (dict(bootstrap._python_stamps)
            if isinstance(bootstrap,PreparedSourceGeneration) and bootstrap.record['python']==record['python'] else {})
        self._library_stamps = {}
        self._seal = None
        self.root = Path(record['expander'])
        self.dump = Path(record['dump'])
        self.workspace = Path(record['workspace'])
        if (record['workspace_state'].get('source')!=self.identity['source']
                or record['workspace_state'].get('now_unix')!=record['now_unix']):
            raise ValueError('Prepared source and shard epoch differ')
        if record['seal_archive']['sha256'] != record['seal_sha256']:
            raise ValueError('Retained seal does not match the original generation')
        prepared_metadata(record['seal_archive'])
        retained=record.get('retained_dispatch')
        if _authenticated_roles is None:
            self.retained_roles = (RetainedNativeToolRoles.from_prepared_dispatch(retained)
                                   if retained is not None else None)
        else:
            # Parent-local reuse only: its complete dispatch was independently
            # authenticated in this call. Children still reconstruct normally.
            if (not isinstance(_authenticated_roles,RetainedNativeToolRoles)
                    or retained is None or _authenticated_roles.prepared_dispatch()!=retained):
                raise ValueError('Authenticated retained roles differ from prepared generation')
            _authenticated_roles.require_unchanged()
            self.retained_roles = _authenticated_roles
        expected_root=(self.retained_roles.initial_sealed_context[0] if self.retained_roles is not None
                       else self.workspace / 'expander' / '.bundle-expander')
        if (self.root != expected_root
                or not self.workspace.is_absolute()
                or any(p.is_symlink() for p in (self.workspace, *self.workspace.parents))):
            raise ValueError('Prepared generation workspace differs')
        if self.retained_roles is not None:
            context=self.retained_roles.initial_sealed_context
            if (context!=(self.root,self.dump,record['seal_sha256'])
                    or self.retained_roles.records!=self.identity.get('native_tool_roles')):
                raise ValueError('Prepared readonly generation differs from retained selection')
            expected=dict(seal_sha256=record['seal_sha256'],dump=str(self.dump),
                build_inputs=self.identity,retained_expander_root=str(self.root))
            if self.retained_roles.closed_whole_execution is not None:
                expected['closed_whole_execution']=self.retained_roles.closed_whole_execution
            if record['workspace_state'].get('native_generation')!=expected:
                raise ValueError('Prepared retained state differs from its original binding')
        self.tools = {}
        if set(record['tools']) != set(BLOB_TOOL_NAMES):
            raise ValueError('Incomplete prepared native tool inventory')
        for name, expected in record['tools'].items():
            origin=(self.retained_roles.records[name]['artifact'] if self.retained_roles is not None else None)
            path = Path(expected['path'])
            allowed={str(self.workspace / 'native-blob-tools' / 'bin' / name)}
            if origin is not None:allowed.add(origin['path'])
            if (str(path) not in allowed or (origin is not None and expected['sha256']!=origin['sha256'])):
                raise ValueError('Prepared tool escaped its original generation')
            if (not isinstance(expected['stamp'],list) or len(expected['stamp'])!=6
                    or any(type(value) is not int for value in expected['stamp'])
                    or not isinstance(expected['sha256'],str)
                    or re.fullmatch('[0-9a-f]{64}',expected['sha256']) is None):
                raise ValueError('Invalid original prepared tool proof')
            # prepare_blob_tools already hashed this exact private inode and
            # recorded its post-read stamp. Reopen that proof, not another copy
            # or another full tool hash in each parent/child authorization.
            tool=object.__new__(PreparedBlobTool)
            tool.path=path;tool.stamp=tuple(expected['stamp']);tool.sha256=expected['sha256']
            tool.require_unchanged()
            if self.retained_roles is not None:
                if self.retained_roles.bind_input(path)['sha256']!=tool.sha256:
                    raise ValueError('Prepared retained tool bytes differ')
                tool.retained_roles=self.retained_roles
                self.retained_roles.tools[name]=tool
            self.tools[name] = tool
        self.require_unchanged()

    def require_python(self, *, force=False):
        if not hasattr(self,'_python_stamps'):self._python_stamps={}
        tooling=self.record.get('python_tooling')
        if tooling is not None:
            selected=bootstrap_python_tooling(tooling)
            if (selected is None or selected.spec!=tooling
                    or (_prepared_bootstrap_sys._xoptions.get('wikidict_prepared_source')=='1'
                        and sys.path!=[sys._stdlib_dir,sys._stdlib_dir+'/lib-dynload'])):
                raise ValueError('Prepared selected Python import authority changed')
            selected.require_unchanged()
            return
        if _prepared_bootstrap_sys._xoptions.get('wikidict_prepared_source')=='1':
            standard=[sys._stdlib_dir,sys._stdlib_dir+'/lib-dynload']
            if sys.path not in (standard,standard+[str(_project_tools())]):
                raise ValueError('Prepared child import search roots changed')
        inventory = self.record['python']
        # Keep all non-test Python, including lazy validators and orchestration.
        # No source exclusion is inferred from whether a helper is imported yet.
        from importlib.machinery import EXTENSION_SUFFIXES
        actual=set()
        for path in (_project_tools()).rglob('*'):
            relative=path.relative_to(_project_tools())
            # The bound absent pycache prefix makes old __pycache__ inert.
            # Direct sourceless modules/extensions remain import candidates.
            if '__pycache__' in relative.parts:continue
            if path.is_symlink() or path.name.endswith(('.pyc',*EXTENSION_SUFFIXES)):
                raise ValueError('Unbound Python import artifact in consumed helper root')
            if path.is_file() and path.suffix=='.py' and not path.name.startswith('test_'):
                actual.add(path.relative_to(PROJECT).as_posix())
        if actual != set(inventory):
            raise ValueError('Prepared generation Python membership changed')
        for name, expected in inventory.items():
            path = PROJECT / name
            if (not name.startswith(('tools/', 'compiler/tools/')) or path.suffix != '.py'
                    or path.name.startswith('test_')
                    or any(p.is_symlink() for p in (path, *path.parents))):
                raise ValueError('Invalid consumed Python path')
            from importlib.util import cache_from_source
            cached = Path(cache_from_source(str(path)))
            if os.path.lexists(cached):
                raise ValueError('Prepared source can consume unbound Python bytecode')
            before = path.stat()
            stamp = (before.st_dev, before.st_ino, before.st_mode, before.st_size,
                     before.st_mtime_ns, before.st_ctime_ns)
            previous=self._python_stamps.get(name)
            if (stat.S_IMODE(before.st_mode) != expected['mode']
                    or (previous is not None and previous!=stamp)
                    or ((previous is None or force) and sha256_file(path) != expected['sha256'])):
                raise ValueError('Consumed Python helper changed: ' + name)
            after = path.stat()
            if stamp != (after.st_dev, after.st_ino, after.st_mode, after.st_size,
                         after.st_mtime_ns, after.st_ctime_ns):
                raise ValueError('Python helper changed during authentication')
            self._python_stamps[name]=stamp
        helper_names={Path(name).stem for name in inventory if Path(name).parent.as_posix()=='tools'}
        for module_name,module in tuple(sys.modules.items()):
            origin = getattr(module, '__file__', None)
            if not origin:
                continue
            path = Path(origin).absolute()
            if module_name in helper_names or path.is_relative_to(_project_tools()):
                if not path.is_relative_to(PROJECT) or path.suffix != '.py' or path.relative_to(PROJECT).as_posix() not in inventory:
                    raise ValueError('Loaded project helper is outside the bound Python inventory')

    def require_library(self, name, expected, *, force=False):
        path=Path(name)
        before=self.cache._full_stamp(path.stat())
        prior=self._library_stamps.get(name)
        if (prior is not None and prior!=before) or ((prior is None or force) and sha256_file(path)!=expected):
            raise ValueError('Prepared native runtime library changed')
        if self.cache._full_stamp(path.stat())!=before:
            raise ValueError('Native runtime library changed during authentication')
        self._library_stamps[name]=before

    def require_unchanged(self, *, full_context=True, force=False):
        self.require_python(force=force)
        if self.retired:
            raise ValueError('Prepared native generation has already been finalized')
        if getattr(self,'retained_roles',None) is not None:self.retained_roles.require_unchanged()
        seal = (self.cache.frozen_runtime_context(self.root, self.dump, self.record['seal_sha256'],
                    **getattr(getattr(self,'retained_roles',None),'_closed_native_context_options',{}))
                if full_context or self._seal is None else self._seal)
        if seal is None:
            raise ValueError('Prepared source authorization has no complete generation seal')
        self._seal=seal
        for tool in self.tools.values():
            tool.require_unchanged()
            if force:
                if sha256_file(tool.path)!=tool.sha256:
                    raise ValueError('Prepared tool final content differs from its original proof')
                tool.require_unchanged()
            for name, expected in self.record['tools'][tool.path.name]['libraries']:
                self.require_library(name,expected,force=force)
        # The seal already hashed native assets. Recheck live linked libraries,
        # not the corpus-sized assets or the current compiler graph.
        for name, expected in seal['identity']['runtime_libraries']['libraries']:
            self.require_library(name,expected,force=force)
        unicode=seal['identity']['producer']['unicode']
        if full_context or force:
            if self.cache.unicode_case_identity() != unicode:
                raise ValueError('Prepared worker Unicode runtime changed')
            if self.cache.tool_identity(self.root/'dict-bundle-expander') != seal['identity']['runtime_libraries']:
                raise ValueError('Prepared worker library resolution changed')
        for item in unicode['libraries']:
            self.require_library(item['path'],item['sha256'],force=force)
        if read_build_envelope(self.workspace / 'state.json') != self.record['workspace_state']:
            raise ValueError('Prepared generation shard state changed')
        return seal

    def require_identity(self, identity):
        if identity != self.identity:
            raise ValueError('Prepared attempt would mix original and current build inputs')
        self.require_unchanged(full_context=False)

    def finalize(self, staging):
        self.require_unchanged(force=True)
        if (not (staging / VERIFIED_MARKER).is_file()
                or (staging / VERIFIED_MARKER).read_text() != verified_content(self.identity)
                or read_build_envelope(staging / BUILD_IDENTITY_NAME) != self.identity):
            raise ValueError('Prepared generation retirement lacks verified original staging')
        # A retired scope authorizes only Python publication finalization. It can
        # never reopen tools, prepare a worker, or consume another shard prefix.
        self.retired = True


_PREPARED_SOURCE = threading.local()
_PREPARED_BOOTSTRAP_PYTHON_GUARD = None
COMPLETED_EXPANDER_PROOF = '.completed-expander.json'




def require_build_source(identity):
    generation = getattr(_PREPARED_SOURCE, 'value', None)
    if generation is None:
        scope = identity.get('retained_runtime_source')
        if scope is not None:
            source, production, selected = retained_runtime_fingerprints(scope, identity['native_tool_roles'])
            if selected != identity.get('python_tooling') or source != identity['source']:
                raise ValueError('Retained production Python source changed; refusing publication')
            return source, production
        elif source_fingerprint() != identity['source']:
            raise ValueError('Compiler source changed during build; refusing publication')
    elif generation.retired:
        generation.require_python(force=True)
        if identity != generation.identity:
            raise ValueError('Publication differs from the finalized original generation')
    else:
        generation.require_identity(identity)


def prepared_child_imports():
    """Authenticate original Python before adding project imports in this CLI."""
    if _prepared_bootstrap_sys._xoptions.get('wikidict_prepared_source')!='1':return
    global PROJECT,_PREPARED_BOOTSTRAP_PYTHON_GUARD
    PROJECT=(_PYTHON_TOOLING.source_root if _PYTHON_TOOLING is not None else _script_source_root())
    reference=json.loads(os.environ['WIKIDICT_PREPARED_SOURCE_ATTEMPT'])
    start=prepared_metadata(reference)
    control=start.get('prepared_source_control',{})
    cfg=control.get('configuration',{})
    prefix=str(Path(reference['path']).parent/'unwritten-python-cache')
    if (not sys.flags.isolated or not sys.flags.no_site
            or control.get('version')!=1 or cfg.get('prepared_source_custody') is not True
            or control.get('bytecode_prefix')!=prefix or sys.pycache_prefix!=prefix
            or os.path.lexists(prefix)
            or (cfg['source'].get('root') is not None and Path(cfg['source']['root'])!=PROJECT)):
        raise ValueError('Prepared CLI bootstrap differs from its bound attempt')
    inventory=prepared_metadata(cfg['source']['inventory'])
    if inventory.get('head')!=cfg['source']['head']:
        raise ValueError('Prepared CLI Python inventory belongs to another source')
    python={}
    for name,reference in inventory['files'].items():
        if _python_tool_source(name):
            if reference['path']!=str(PROJECT/name):
                raise ValueError('Prepared CLI Python path belongs to another source root')
            python[name]=dict(sha256=reference['sha256'],mode=inventory['modes'][name])
    guard=object.__new__(PreparedSourceGeneration)
    guard.record=dict(python=python)
    if _PYTHON_TOOLING is not None:
        if cfg.get('python_tooling')!=_PYTHON_TOOLING.spec:
            raise ValueError('Prepared selected Python catalog differs from attempt')
        guard.record['python_tooling']=_PYTHON_TOOLING.spec
    guard.require_python(force=True)
    _PREPARED_BOOTSTRAP_PYTHON_GUARD=guard
    # Stdlib stays ahead of tools, including for future lazy imports. No cwd,
    # PYTHONPATH or site-packages search path is silently restored.
    if _PYTHON_TOOLING is None:sys.path.append(str(_project_tools()))


def prepared_watchdog_options(options):
    if _PYTHON_TOOLING is not None:
        _PYTHON_TOOLING.require_unchanged()
        if (not sys.flags.isolated or not sys.flags.no_site or not sys.dont_write_bytecode
                or not sys.pycache_prefix or not Path(sys.pycache_prefix).is_absolute()
                or os.path.lexists(sys.pycache_prefix)):
            raise ValueError('Selected Python watchdog requires its original isolated absent-prefix startup')
        prepared=(['-X','wikidict_prepared_source=1'] if _prepared_bootstrap_sys._xoptions.get('wikidict_prepared_source')=='1' else [])
        return dict(options,argv=['-I','-S','-B',*prepared,'-X','pycache_prefix='+sys.pycache_prefix,*sys.argv])
    if _prepared_bootstrap_sys._xoptions.get('wikidict_prepared_source')!='1':return options
    return dict(options,argv=['-I','-S','-B','-X','wikidict_prepared_source=1',
                              '-X','pycache_prefix='+sys.pycache_prefix,*sys.argv])


def prepared_metadata_ref(path):
    return _read_prepared_metadata(Path(path).absolute())[0]


def _atomic_rename(temporary,path,flags,unavailable):
    # The producer uses Linux renameat2 for no-clobber publication and directory exchange.
    import ctypes
    import errno
    library=ctypes.CDLL(None,use_errno=True)
    rename=getattr(library,'renameat2',None)
    if rename is None:
        raise OSError(errno.ENOSYS,unavailable,str(path))
    rename.argtypes=(ctypes.c_int,ctypes.c_char_p,ctypes.c_int,ctypes.c_char_p,ctypes.c_uint)
    rename.restype=ctypes.c_int
    if rename(-100,os.fsencode(temporary),-100,os.fsencode(path),flags)!=0:
        number=ctypes.get_errno()
        raise OSError(number,os.strerror(number),str(path))


def _publish_prepared_metadata_no_replace(temporary,path):
    _atomic_rename(temporary,path,1,'Atomic no-clobber metadata publication is unavailable')


def write_prepared_metadata(path,value):
    # New names only. Keep the final name absent until every byte is closed.
    path=Path(path)
    temporary=path.with_name('.'+path.name+'.'+uuid.uuid4().hex+'.part')
    created=False
    try:
        with temporary.open('x') as stream:
            created=True
            json.dump(value,stream,sort_keys=True)
            stream.write('\n')
        _publish_prepared_metadata_no_replace(temporary,path)
    finally:
        if created:temporary.unlink(missing_ok=True)
    return prepared_metadata_ref(path)


def prepared_authorized_generation(configuration, start, launch_reference, *, retired=False):
    """Explicit import-prefix/controller API; no discovery constitutes authority."""
    if configuration.get('prepared_source_custody') is not True:
        raise ValueError('Prepared source custody was not explicitly selected')
    launch=prepared_metadata(launch_reference)
    authorization=launch.get('prepared_source_authorization')
    if (not isinstance(authorization,dict)
            or authorization.get('schema')!='wikidict.prepared-source-authorization.v1'
            or authorization.get('configuration')!=configuration
            or authorization.get('context')!=start['context']
            or authorization.get('attempt_start')!=start
            or authorization.get('decision')!='parent-verified-original-source'):
        raise ValueError('Prepared source parent authorization differs from this attempt')
    original=authorization.get('original_source_observation')
    if (not isinstance(original,dict) or original.get('qualified_head')!=configuration['source']['head']
            or original.get('producer_inventory')!=configuration['source'].get('inventory')
            or original.get('apps_acceptance') is not False
            or (configuration.get('retained_native_roles') is not None
                and original.get('current_head')!=configuration['source']['head'])):
        raise ValueError('Parent original source observation differs')
    record=prepared_metadata(authorization['generation'])
    if (record.get('python_tooling')!=configuration.get('python_tooling')
            or (record.get('retained_dispatch',{}).get('selection')!=configuration.get('retained_native_roles'))
            or record['source']!=configuration['source'] or record['context']!=start['context']
            or record['now_unix']!=configuration['now_unix']):
        raise ValueError('Prepared generation provenance changed')
    if retired:
        # The caller must additionally authenticate the explicit child final
        # receipt. Retired assets are not reopened or claimed present here.
        instance=object.__new__(PreparedSourceGeneration)
        import copy
        instance.record=copy.deepcopy(record)
        instance.identity=copy.deepcopy(record['build_identity'])
        instance.retired=True
        instance.tools={}
        instance.require_python()
    else:
        instance=PreparedSourceGeneration(record,source=configuration['source'],
            build_identity=record['build_identity'],now_unix=configuration['now_unix'],context=start['context'])
    instance.authorization=launch_reference
    instance.generation_reference=authorization['generation']
    return instance


class PreparedSourceRequest:
    """An optional existing-attempt handshake; default builds never enter it."""
    def __init__(self, reference):
        if _prepared_bootstrap_sys._xoptions.get('wikidict_prepared_source')!='1':
            raise ValueError('Prepared child lacks the bound interpreter bootstrap')
        self.reference=reference
        self.start=prepared_metadata(reference)
        control=self.start.get('prepared_source_control')
        if (not isinstance(control,dict) or control.get('version')!=1
                or type(control.get('configuration')) is not dict):
            raise ValueError('Missing explicit prepared source request')
        self.configuration=control['configuration']
        self.folder=Path(reference['path']).parent
        if Path(reference['path']).name!='start.json':
            raise ValueError('Prepared request is not the existing attempt start')
        prefix=control.get('bytecode_prefix')
        if (prefix!=str(self.folder/'unwritten-python-cache')
                or sys.pycache_prefix!=prefix or os.path.lexists(prefix)):
            raise ValueError('Prepared child did not start with the bound absent bytecode prefix')
        self.generation=None
        resume=control.get('resume')
        if resume is not None:
            old_start=prepared_metadata(resume['start'])
            if resume.get('finalization') is not None:
                raise ValueError('Finalized generation requires an explicit publication-only whole attempt')
            self.generation=prepared_authorized_generation(self.configuration,old_start,resume['authorization'])
            # An outer retry binds the same original generation before any
            # identity/workspace selection; it never performs a current probe.
            self.generation=self.await_authorization(self.generation.generation_reference)
            _PREPARED_SOURCE.value=self.generation

    def offer_compiled(self, workspace, tools):
        cfg = self.configuration
        record = compiled_input_observation(cfg, self.start, workspace, tools)
        record['attempt_start'] = self.reference
        reference = write_prepared_metadata(self.folder / 'compiled-inputs.json', record)
        self.await_authorization(reference, compiled=True)
        return record

    def await_authorization(self, reference, *, compiled=False):
        from build_resource_limits import MAX_WATCHDOG_WALL_SECONDS
        timeout=self.configuration['build_timeout_seconds']
        if type(timeout) not in (int,float) or not 0<timeout<=MAX_WATCHDOG_WALL_SECONDS:
            raise ValueError('Prepared authorization lacks the selected finite build deadline')
        # The existing whole-build watchdog remains authoritative; do not add
        # a short handshake cutoff while the parent authenticates cold files.
        deadline=time.monotonic()+timeout
        launch_path=self.folder/'launch.json'
        pending_stamp = None
        while time.monotonic()<deadline:
            try:
                info = launch_path.lstat()
            except FileNotFoundError:
                pending_stamp = None
            else:
                # The parent publishes authorization by atomic replacement. Only cache a
                # pending decision. Every changed receipt still takes the authenticated path.
                stamp = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
                if stamp != pending_stamp:
                    launch_ref, launch = _read_prepared_metadata(launch_path.absolute())
                    if compiled:
                        decision = launch.get('compiled_source_authorization')
                        if decision is not None:
                            if decision['inputs'] != reference or decision['attempt_start'] != self.reference:
                                raise ValueError('Parent authorized different compiled inputs')
                            return
                    auth=launch.get('prepared_source_authorization')
                    if auth is not None:
                        if auth.get('generation')!=reference:
                            raise ValueError('Parent authorized another prepared generation')
                        return prepared_authorized_generation(self.configuration,self.start,launch_ref)
                    pending_stamp = stamp
            time.sleep(.1)
        raise ValueError('Prepared source parent authorization did not complete')

    def require_retained_preparation(self, roles, workspace, identity, edition, date, expander_args):
        """Select blob tools before offering this exact adopted generation."""
        cfg=self.configuration
        context=roles.initial_sealed_context
        selection=roles.provenance()
        kind='closed_whole_execution' if roles.closed_whole_execution is not None else 'initial_sealed_generation'
        selection['dict-bundle-build'][kind]=getattr(roles,kind)
        if (self.generation is not None or expander_args is not None or context is None
                or (roles.initial_sealed_generation is None and roles.closed_whole_execution is None) or cfg.get('prepared_source_custody') is not True
                or cfg.get('retained_native_roles')!=selection
                or cfg.get('source',{}).get('fingerprint')!=identity['source']
                or cfg.get('date')!=date or set(cfg.get('edition_options',{}))!={edition}
                or workspace!=Path(cfg['output'])/edition/(date+'.shards')
                or prepared_metadata(self.reference)!=self.start
                or self.start.get('prepared_source_control',{}).get('configuration')!=cfg):
            raise ValueError('Pending retained preparation differs from its selected attempt')
        state=read_build_envelope(workspace/'state.json')
        binding=dict(seal_sha256=context[2],dump=str(context[1]),build_inputs=identity,retained_expander_root=str(context[0]))
        if roles.closed_whole_execution is not None:binding['closed_whole_execution']=roles.closed_whole_execution
        if (state.get('edition')!=edition or state.get('date')!=date
                or state.get('now_unix')!=cfg['now_unix'] or state.get('native_generation')!=binding):
            raise ValueError('Pending retained preparation differs from its adopted state')
        roles.require_unchanged()

    def offer(self, workspace, dump, tools, identity, now_unix):
        import extraction_cache as cache
        if self.generation is not None:
            self.generation.require_identity(identity)
            return self.generation
        cfg=self.configuration
        if (cfg.get('prepared_source_custody') is not True
                or identity['source']!=cfg['source']['fingerprint']
                or now_unix!=cfg['now_unix']):
            raise ValueError('Prepared source request differs from original inputs')
        retained=next((getattr(tool,'retained_roles',None) for tool in tools.values()
                       if getattr(tool,'retained_roles',None) is not None),None)
        if (cfg.get('retained_native_roles') is not None) != (retained is not None):
            raise ValueError('Prepared retained role selection differs from attempt')
        if retained is not None:
            retained.require_unchanged()
            if retained.initial_sealed_context is None:
                raise ValueError('Prepared retained tools have no adopted sealed context')
            if any(getattr(tool,'retained_roles',None) is not retained for tool in tools.values()):
                raise ValueError('Prepared tools mix retained selections')
            root=retained.initial_sealed_context[0]
        else:root=workspace/'expander'/'.bundle-expander'
        marker=root/COMPLETED_EXPANDER_PROOF
        if not marker.is_file():return None
        seal_reference=prepared_metadata_ref(marker)
        seal=cache.frozen_runtime_context(root,dump,seal_reference['sha256'],
            **getattr(retained,'_closed_native_context_options',{}))
        if seal is None:return None
        inventory=prepared_metadata(cfg['source']['inventory'])
        if inventory['head']!=cfg['source']['head']:
            raise ValueError('Prepared Python inventory belongs to another qualification')
        python={name:dict(sha256=ref['sha256'],mode=inventory['modes'][name])
                for name,ref in inventory['files'].items()
                if _python_tool_source(name)}
        bound_tools={}
        for name,tool in tools.items():
            tool.require_unchanged()
            libraries=tool.runtime_identity
            if retained is not None and libraries is None:
                libraries=cache.tool_identity(tool.path); tool.require_unchanged()
            if not isinstance(libraries,dict) or libraries['extractor_sha256']!=tool.sha256:
                raise ValueError('Prepared tool changed while binding libraries')
            bound_tools[name]=dict(path=str(tool.path),stamp=list(tool.stamp),sha256=tool.sha256,
                                  libraries=libraries['libraries'])
        # Preserve the already-hashed seal metadata once, not native payloads.
        archive=self.folder/'prepared-expander-seal.json'
        with archive.open('xb') as out:out.write(marker.read_bytes())
        archive_ref=prepared_metadata_ref(archive)
        if (archive_ref['bytes'],archive_ref['sha256'])!=(seal_reference['bytes'],seal_reference['sha256']):
            raise ValueError('Prepared seal changed while retaining metadata')
        record=dict(schema='wikidict.prepared-source-generation.v1',source=cfg['source'],
            build_identity=identity,now_unix=now_unix,context=self.start['context'],
            workspace=str(workspace),dump=str(dump),expander=str(root),
            workspace_state=read_build_envelope(workspace/'state.json'),python=python,tools=bound_tools,
            seal_sha256=seal_reference['sha256'],seal_archive=archive_ref,
            prepared_by_start=self.reference,
            tracked_process=_read_prepared_metadata((self.folder / 'launch.json').absolute())[1]['identity'])
        if cfg.get('python_tooling') is not None:record['python_tooling']=cfg['python_tooling']
        if retained is not None:
            record['retained_dispatch']=retained.prepared_dispatch()
            if record['retained_dispatch']['selection']!=cfg['retained_native_roles']:
                raise ValueError('Prepared retained map differs from attempt')
        if retained is not None:
            verdict=prepared_figure_verdict(cfg)
            if verdict is not None:
                record['figure_validation']=verdict
                # Keep fitting legacy proofs unchanged; factor only overflow.
                # ASCII JSON has one byte per character, plus the file's newline.
                if len(json.dumps(record,sort_keys=True,ensure_ascii=True))+1>64*1024*1024:
                    compact=_prepared_figure_verdict_wire(verdict)
                    if compact is verdict:
                        del record['figure_validation']
                    else:
                        record['figure_validation']=compact
                        if len(json.dumps(record,sort_keys=True,ensure_ascii=True))+1>64*1024*1024:
                            del record['figure_validation']
        launch = prepared_metadata(prepared_metadata_ref(self.folder / 'launch.json'))
        compiled = launch.get('compiled_source_authorization')
        if compiled is not None:
            early = prepared_metadata(compiled['inputs'])
            sealed = prepared_metadata(archive_ref)
            if early['graph'] != sealed['origin_graph'] or early['producer'] != sealed['identity']['producer']:
                raise ValueError('Completed worker was produced by different compiled inputs')
            record['compiled_inputs'] = compiled['inputs']
        # This is a request, not authority. The parent validates these bindings
        # and original source before authorizing, then the child reopens them.
        reference=write_prepared_metadata(self.folder/'prepared-generation.json',record)
        self.generation=self.await_authorization(reference)
        _PREPARED_SOURCE.value=self.generation
        return self.generation

    def finalize(self, generation, staging):
        generation.finalize(staging)
        reference=write_prepared_metadata(self.folder/'prepared-finalization.json',dict(
            schema='wikidict.prepared-source-finalization.v1',generation=generation.generation_reference,
            authorization=generation.authorization,attempt_start=self.reference,
            native_work_complete=True,publication_verified=False,
            staging_identity=generation.identity,seal_archive=generation.record['seal_archive']))
        return reference


@contextmanager
def prepared_source_request(reference):
    if getattr(_PREPARED_SOURCE,'request',None) is not None or getattr(_PREPARED_SOURCE,'value',None) is not None:
        raise ValueError('Nested prepared source request')
    request=PreparedSourceRequest(reference)
    _PREPARED_SOURCE.request=request
    try:
        yield request
    finally:
        _PREPARED_SOURCE.request=None
        _PREPARED_SOURCE.value=None


def bootstrap_python_tooling(selection=None):
    """Load only an explicitly authenticated tooling selector; preserve script origins."""
    import importlib.util
    if selection is None:
        count=sys.argv.count('--python-tooling-json')
        if count:
            if count!=1 or sys.argv.index('--python-tooling-json')+1>=len(sys.argv):
                raise ValueError('Invalid selected Python tooling CLI')
            selection=json.loads(sys.argv[sys.argv.index('--python-tooling-json')+1])
        elif 'wikidict_python_tooling' in sys.modules:
            active=getattr(sys.modules['wikidict_python_tooling'],'_ACTIVE',None)
            selection=active.spec if active is not None else None
    if selection is None:return None
    reference=selection['selector'];path=Path(reference['path'])
    if (not path.is_absolute() or str(path)!=os.path.normpath(str(path))
            or any(p.is_symlink() for p in (path,*path.parents))):
        raise ValueError('Unsafe Python tooling selector path')
    with path.open('rb') as stream:
        before=os.fstat(stream.fileno());data=stream.read();after=os.fstat(stream.fileno())
    fields=('st_dev','st_ino','st_size','st_mtime_ns','st_ctime_ns','st_mode')
    if (not all(getattr(before,k)==getattr(after,k)==getattr(path.stat(),k) for k in fields)
            or len(data)!=reference['bytes'] or hashlib.sha256(data).hexdigest()!=reference['sha256']
            or stat.S_IMODE(before.st_mode)!=reference['mode'] or before.st_uid!=os.geteuid()):
        raise ValueError('Selected Python tooling selector changed')
    module=sys.modules.get('wikidict_python_tooling')
    if module is None:
        module=importlib.util.module_from_spec(importlib.util.spec_from_loader('wikidict_python_tooling',loader=None))
        module.__file__=str(path);sys.modules['wikidict_python_tooling']=module
        try:exec(compile(data,str(path),'exec'),module.__dict__)
        except BaseException:
            sys.modules.pop('wikidict_python_tooling',None);raise
    elif Path(module.__file__)!=path:
        raise ValueError('Different Python tooling selector is already imported')
    return module.select(selection,role='build_wiktionaries',origin=__file__)


_PYTHON_TOOLING=bootstrap_python_tooling()
prepared_child_imports()

from compress_blobs import SHARD_BATCH_BYTES, SHARD_BATCH_FILES, compress, compress_many, compress_small_batch_keep, default_workers, verify_round_trip
from build_disk_limits import FEATURE_MEMBER_KINDS, BUILD_DISK_RESERVE_BYTES, XZ_LIST_BATCH, require_merge_disk_space, compressed_blob_sizes
from build_artifact_root import configure_artifact_root, artifact_path, remove_artifact_tree, unlink_artifact, execution_paths, refuse_execution_destinations, PRODUCER_SOURCE_FILES, PRODUCER_SOURCE_DIRECTORIES, producer_source_inputs, producer_source_path, producer_relative_path, source_inventory_key
from download_wiktionaries import CompressedDigestReader, digest, language_registry_snapshot, validate_item, write_language_registry, select_manifest_files, derived_registry_paths, load_input_manifest
from edition_publication import (BUILD_ENVELOPE_MAX_BYTES, NATIVE_ROLE_DETAILS_NAME, NATIVE_ROLE_DETAILS_KEY,
                                 _native_role_summary, restore_publication_build_identity, NOW_UNIX_NAME, validate_now_unix, verify_publication_build_time, verify_publication_routing_inputs,
                                 read_matching_build_inputs, same_build_value, WIKIBASE_PROVIDER_ROLES, require_matching_wikibase_captures, FALLBACK_GZIP_NAME, FALLBACK_REPORT_NAME, MISSING_EXPANSION_INPUT_ERRORS,
                                 fallback_record_counts, published_fallback_report, MAX_NAMESPACE_COVERAGE_BYTES, MAX_PAGE_COVERAGE_BYTES, check_language_members, require_completed_page_members,
                                 language_headings, namespace_totals, reviewed_archive_census, reviewed_xml_member, verify_index_text_ranges, read_language_registry, registry_content_language, validate_page_coverage_record)
import reviewed_nonlexical as nonlexical

PROJECT = _PYTHON_TOOLING.source_root if _PYTHON_TOOLING is not None else _script_source_root()
SHARD_PAGES = 100_000


def selected_shard_pages(value=None):
    if value is None:
        return SHARD_PAGES
    if type(value) is not int or value <= 0:
        raise ValueError('Shard pages must be a positive integer')
    return value


def shard_page_options(value):
    selected_shard_pages(value)
    return {} if value is None else {'shard_pages': value}

SHARD_RETRIES = 3
SHARD_STATE_VERSION = 3
AUXILIARY_SNAPSHOT_NAMES = (
    'stylesheet-imports', 'site-info', 'site-statistics-format', 'category-statistics-format', 'commons-data', 'category-stats', 'interface-messages', 'category-tree',
    'wikibase-sitelinks', 'wikibase-entity-text', 'wikibase-entities',
    'wikibase-entity-terms', 'wikibase-page-links', 'language-fallbacks', 'language-names', 'date-numbering', 'file-metadata', 'page-language',
    'transclusion-redirects', 'namespace-registry', 'language-registry', 'magic-words', 'behavior-switches', 'image-options',
    'figure-siteinfo', 'figure-sizing', 'figure-sizing-raw', 'figure-sizing-site', 'figure-page-observations', 'figure-missing-page-observations','figure-shard-observations', 'parser-function-facts',
)
FIGURE_SNAPSHOT_FILES = {
    'figure-siteinfo': 'figure-siteinfo.raw.json',
    'figure-sizing': 'figure-sizing.json',
    'figure-sizing-raw': 'figure-sizing.raw.json',
    'figure-sizing-site': 'figure-sizing.site.json',
}
MAX_TOTAL_BUILD_WORKERS = 8
MAX_PIPELINE_WORKERS = 4
MAX_PAGE_EXPANSION_WORKERS = 8
MAX_EXPANSION_TIMEOUT_MS = 3_600_000
MAX_PAGE_INDEX_LINE_BYTES = 1024 * 1024
MEMORY_PER_BUILD_WORKER = 1536 * 1024 * 1024
CPU_UTILIZATION_TARGET = 0.75
RESOURCE_ADMISSION_WAIT_SECONDS = 10 * 60
RESOURCE_ADMISSION_POLL_SECONDS = 5

def workspace_root(spec=None):
    if spec is None:
        return PROJECT
    if (not isinstance(spec,dict) or set(spec)!={'path','device','inode','uid','mode'}
            or not isinstance(spec['path'],str)
            or any(type(spec[key]) is not int for key in ('device','inode','uid','mode'))):
        raise ValueError('Invalid workspace directory identity')
    root=Path(spec['path'])
    if (not root.is_absolute() or str(root)!=os.path.normpath(str(root))
            or any(node.is_symlink() for node in (root,*root.parents)) or not root.is_dir()):
        raise ValueError('Workspace directory is not canonical and regular')
    actual=root.stat()
    if ((actual.st_dev,actual.st_ino,actual.st_uid,actual.st_mode & 0o7777)
            !=tuple(spec[key] for key in ('device','inode','uid','mode'))
            or actual.st_uid!=os.geteuid()):
        raise ValueError('Workspace directory identity changed')
    if ((PROJECT!=_script_source_root() and _PYTHON_TOOLING is None)
            or (_PYTHON_TOOLING is None and (PROJECT==root or not PROJECT.is_relative_to(root/'.tmp')))
            or (_PYTHON_TOOLING is not None and root!=_PYTHON_TOOLING.workspace_root)):
        raise ValueError('Workspace override requires an enclosed retained producer')
    return root


def expansion_deadline_args(value):
    if value is None:
        return []
    if type(value) is not int or not 1 <= value <= MAX_EXPANSION_TIMEOUT_MS:
        raise ValueError('Expansion timeout must be 1 through 3600000 milliseconds')
    return ['--expansion-timeout-ms',str(value)]


def acquire_build_resource_lock(path):
    """Serialize corpus envelopes so two snapshots cannot spend the same RAM."""
    from build_resource_limits import ContainmentUnavailable
    path.parent.mkdir(parents=True,exist_ok=True)
    fd=os.open(path,os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW,0o600)
    lock=os.fdopen(fd,'r+')
    try:
        fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock.close()
        raise ContainmentUnavailable('Another Wikidict corpus build holds the resource lock') from None
    except BaseException:
        lock.close()
        raise
    return lock


def selected_execution_paths(args, workspace):
    spec = json.loads(args.execution_root_spec) if args.execution_root_spec is not None else None
    if spec is None:
        refuse_execution_destinations(workspace, (args.output, args.raw_shard_root,
            args.extraction_cache_root, Path.cwd() / '.tmp'))
        return None
    if not isinstance(spec,dict):raise ValueError('Invalid execution root binding')
    if ((PROJECT != _script_source_root() and _PYTHON_TOOLING is None)
            or (args.workspace_root_spec is None and workspace != PROJECT)
            or args.resource_mode != 'watchdog'
            or args.cpu_admission != 'affinity' or args.jobs != 1
            or args.downloads is None or args.input_manifest is None or args.input_manifest_sha256 is None):
        raise ValueError('Independent execution requires the bound producer, watchdog affinity, one job and explicit inputs')
    layout = execution_paths(spec, workspace, PROJECT,
        artifact_spec=json.loads(args.artifact_root_spec) if args.artifact_root_spec is not None else None,
        state=spec.get('state', {}).get('path'), output=args.output, raw=args.raw_shard_root,
        cache=args.extraction_cache_root, downloads=args.downloads,
        manifest=args.input_manifest, manifest_sha256=args.input_manifest_sha256)
    attempt = Path.cwd()
    if (not attempt.is_relative_to(layout['state']) or attempt.resolve() != attempt
            or any(path.is_symlink() for path in (attempt, *attempt.parents))):
        raise ValueError('Independent watchdog receipts require an owned state directory')
    if args.wikis != [layout['edition']]:
        raise ValueError('Independent execution requires the exact manifest edition')
    return layout


@contextmanager
def selected_build_resource_lock(args, workspace, execution):
    path = workspace / '.tmp/build-resources.lock' if execution is None else execution['root'] / 'build-resources.lock'
    with acquire_build_resource_lock(path) as lock:
        original = os.fstat(lock.fileno())
        def check():
            if execution is not None:
                selected_execution_paths(args, workspace)
                held, live = os.fstat(lock.fileno()), path.lstat()
                if (not stat.S_ISREG(live.st_mode) or held.st_nlink != live.st_nlink or live.st_nlink != 1
                        or (held.st_dev, held.st_ino) != (live.st_dev, live.st_ino)
                        or (held.st_dev, held.st_ino) != (original.st_dev, original.st_ino)):
                    raise ValueError('Execution resource lock was removed or replaced')
        check()
        try:
            yield
        finally:
            check()


def require_execution_parent_lock(execution):
    # inside_watchdog already authenticated this parent. A generic watchdog
    # envelope alone does not prove ownership of these mutable destinations.
    path = execution['root'] / 'build-resources.lock'
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError('Execution parent lock is not a private regular file')
    expected = (os.major(info.st_dev), os.minor(info.st_dev), info.st_ino)
    found = False
    for line in Path('/proc/locks').read_text().splitlines():
        fields = line.split()
        if len(fields) < 6 or fields[1:4] != ['FLOCK', 'ADVISORY', 'WRITE']:
            continue
        device = fields[5].split(':')
        if (len(device) == 3 and int(fields[4]) == os.getppid()
                and (int(device[0],16),int(device[1],16),int(device[2])) == expected):
            found = True
    after = path.lstat()
    if (not found or (info.st_dev,info.st_ino,info.st_mode,info.st_nlink)
            != (after.st_dev,after.st_ino,after.st_mode,after.st_nlink)):
        raise ValueError('Authenticated watchdog parent does not own the execution lock')

def load_average():
    try:return max(0.0,os.getloadavg()[0])
    except OSError:return None

def affinity_worker_capacity(cpu_count, address_space_bytes):
    """Memory heuristic for a planned/actual affinity; not an aggregate PSS cap."""
    from build_resource_limits import MAX_BUILD_MEMORY, SUPERVISOR_CHILD_RESERVE
    if type(cpu_count) is not int or not 1 <= cpu_count <= MAX_PIPELINE_WORKERS:
        raise ValueError('Affinity admission requires one through four allowed CPUs')
    if type(address_space_bytes) is not int or not 0 < address_space_bytes <= MAX_BUILD_MEMORY:
        raise ValueError('Affinity admission requires a finite address-space bound of at most 8 GiB')
    memory_workers=max(0,address_space_bytes-SUPERVISOR_CHILD_RESERVE)//MEMORY_PER_BUILD_WORKER
    return min(cpu_count,memory_workers)


def affinity_worker_budget():
    from build_resource_limits import (ContainmentUnavailable, inside_watchdog, inside_envelope, MAX_BUILD_MEMORY,
                                       CHILD_CGROUP, child_memory_limit_bytes, watchdog_physical_memory_limit_bytes)
    if not inside_watchdog():
        if not inside_envelope():
            raise ContainmentUnavailable('Affinity admission requires a verified watchdog child or private build cgroup')
        cpus = len(os.sched_getaffinity(0))
        if not 1 <= cpus <= MAX_PIPELINE_WORKERS:
            raise ContainmentUnavailable('Affinity admission requires one through four allowed CPUs')
        try:
            quota, period = map(int, (Path(os.environ[CHILD_CGROUP]) / 'cpu.max').read_text().split())
            if quota <= 0 or period <= 0 or 4 * quota > 3 * cpus * period:
                raise ValueError('Invalid private cgroup CPU quota')
            # A fractional CPU still needs a runnable worker. The kernel
            # enforces the exact aggregate runtime within each period.
            workers = (quota + period - 1) // period
            return min(workers, affinity_worker_capacity(cpus, child_memory_limit_bytes()))
        except (KeyError, OSError, ValueError) as error:
            raise ContainmentUnavailable(f'Cannot verify affinity cgroup capacity: {error}') from error
    soft,hard=resource.getrlimit(resource.RLIMIT_AS)
    if soft == hard == resource.RLIM_INFINITY:
        physical_budget = watchdog_physical_memory_limit_bytes()
        if type(physical_budget) is not int or not 0 < physical_budget <= MAX_BUILD_MEMORY:
            raise ContainmentUnavailable('Invalid authenticated physical watchdog budget')
        if not 0 <= os.getpriority(os.PRIO_PROCESS, 0) <= 19:
            raise ContainmentUnavailable('Affinity admission requires watchdog nice priority from 0 through 19')
        cpus = len(os.sched_getaffinity(0))
        if not 1 <= cpus <= MAX_PIPELINE_WORKERS:
            raise ContainmentUnavailable('Affinity admission requires one through four allowed CPUs')
        return cpus
    if (soft==resource.RLIM_INFINITY or hard==resource.RLIM_INFINITY or
            not 0 < soft <= hard <= MAX_BUILD_MEMORY):
        raise ContainmentUnavailable('Affinity admission requires finite watchdog address-space limits of at most 8 GiB')
    if not 0 <= os.getpriority(os.PRIO_PROCESS,0) <= 19:
        raise ContainmentUnavailable('Affinity admission requires watchdog nice priority from 0 through 19')
    address_space_budget=soft
    if CHILD_CGROUP in os.environ:
        try:group_limit=child_memory_limit_bytes()
        except (OSError,ValueError):return 0
        if type(group_limit) is not int or group_limit<=0:return 0
        address_space_budget=min(address_space_budget,group_limit)
    return affinity_worker_capacity(len(os.sched_getaffinity(0)),address_space_budget)


def validate_llvm_workers(llvm_workers):
    if llvm_workers is not None and (type(llvm_workers) is not int or not 1 <= llvm_workers <= MAX_PIPELINE_WORKERS):
        raise ValueError('LLVM workers must be one through four')


def validate_affinity_workers(threads,jobs,expansion_workers=None,llvm_workers=None):
    expansion_workers=threads if expansion_workers is None else expansion_workers
    llvm_workers=threads if llvm_workers is None else llvm_workers
    if type(jobs) is not int or jobs!=1:
        raise ValueError('Affinity admission requires exactly one edition job')
    if any(type(n) is not int or not 1 <= n <= MAX_PIPELINE_WORKERS for n in (threads,expansion_workers,llvm_workers)):
        raise ValueError('Affinity admission requires one through four compiler and expansion workers')
    budget=affinity_worker_budget()
    if max(threads,expansion_workers,llvm_workers)>budget:
        raise ValueError(f'Affinity workers exceed allowed affinity/address-space budget {budget}')
    return budget


def safe_worker_budget(owned_workers=0, *, cpu_admission='load'):
    if cpu_admission=='affinity':return affinity_worker_budget()
    if cpu_admission!='load':raise ValueError('Unknown CPU admission policy')
    cpu=max(1,os.cpu_count() or 1)
    load=load_average()
    if load is None:
        cpu_workers=cpu
    else:
        external_load=max(0.0,load-owned_workers)
        cpu_workers=max(0,int(cpu*CPU_UTILIZATION_TARGET-external_load))
    from build_resource_limits import CHILD_CGROUP, MAX_BUILD_MEMORY, SUPERVISOR_CHILD_RESERVE, child_memory_limit_bytes
    memory_limit=MAX_BUILD_MEMORY
    if CHILD_CGROUP in os.environ:
        try:
            group_limit = child_memory_limit_bytes()
        except (OSError, ValueError):
            return 0
        if group_limit is None:
            return 0
        if type(group_limit) is not int or group_limit<=0:
            return 0
        memory_limit=min(memory_limit,group_limit)
    memory_workers=max(0,memory_limit-SUPERVISOR_CHILD_RESERVE)//MEMORY_PER_BUILD_WORKER
    return min(MAX_TOTAL_BUILD_WORKERS,cpu_workers,memory_workers)

def reduced_automatic_workers(current, budget):
    """Lower an automatic count through the finite 4/2/1 policy; never raise it."""
    return next((n for n in (4,2,1) if n < current and n <= budget),current)


def default_build_threads():
    return max(1,min(MAX_PIPELINE_WORKERS,safe_worker_budget()))

def ensure_language_registry(downloads, output, edition, date):
    source = downloads / edition / date / 'language-registry.tsv'
    if source.is_file():
        return source
    cached = output / edition / (date + '.language-registry.tsv')
    if cached.is_file():
        return cached
    content_language, text = language_registry_snapshot(edition)
    cached.parent.mkdir(parents=True, exist_ok=True)
    temp = cached.with_suffix(cached.suffix + '.part')
    temp.write_text(text, encoding='utf-8')
    os.replace(temp, cached)
    return cached




def read_small_json(path, max_bytes=64*1024):
    if path.is_symlink(): raise ValueError(f'Unsafe snapshot provenance path: {path}')
    with path.open('rb') as source:
        raw=source.read(max_bytes+1)
    if len(raw)>max_bytes: raise ValueError(f'Oversized snapshot provenance: {path}')
    return json.loads(raw)


NATIVE_ROLE_DETAILS_MIN_BYTES = 64 * 1024


def restore_publication_metadata(root, metadata, *, max_bytes=8*1024*1024):
    if isinstance(metadata, dict) and isinstance(metadata.get('build_inputs'), dict):
        identity = restore_publication_build_identity(root, metadata['build_inputs'], max_bytes=max_bytes)
        if identity is not metadata['build_inputs']:
            restored = dict(metadata, build_inputs=identity)
            if len(json.dumps(restored).encode('utf-8')) > max_bytes:
                raise ValueError('Decoded publication metadata exceeds its existing bound')
            return restored
    return metadata


def read_publication_metadata(path, max_bytes=8*1024*1024):
    return restore_publication_metadata(path.parent, read_small_json(path, max_bytes), max_bytes=max_bytes)


def publication_build_identity(root, identity, *, create=False):
    """Store large source inventories once, losslessly, beside publication data."""
    full_text = build_envelope_text(identity)
    saved_path = Path(root) / '.build-inputs.json'
    if saved_path.exists() or saved_path.is_symlink():
        saved = read_small_json(saved_path, BUILD_ENVELOPE_MAX_BYTES)
        restored = restore_publication_build_identity(root, saved)
        if restored == identity:
            # Preserve legacy staging and existing encoded bytes on resume.
            return saved
        if not create:
            raise ValueError('Published build identity differs from its producing details')
        if isinstance(saved, dict) and NATIVE_ROLE_DETAILS_KEY in saved:
            if restored.get('native_tool_roles') != identity.get('native_tool_roles'):
                raise ValueError('Refusing to replace retained native role producing details')
            return dict(identity, native_tool_roles=saved['native_tool_roles'],
                        **{NATIVE_ROLE_DETAILS_KEY: saved[NATIVE_ROLE_DETAILS_KEY]})
    roles = identity.get('native_tool_roles')
    if roles is None:
        return identity
    decoded = json.dumps(roles, sort_keys=True, separators=(',', ':')).encode('utf-8')
    if len(decoded) < NATIVE_ROLE_DETAILS_MIN_BYTES:
        return identity
    summary = _native_role_summary(roles)
    encoded = gzip.compress(decoded, compresslevel=6, mtime=0)
    if len(encoded) > BUILD_ENVELOPE_MAX_BYTES:
        raise ValueError('Native role detail encoding exceeds prepared seal metadata bound')
    reference = dict(version=1, member=NATIVE_ROLE_DETAILS_NAME, size=len(encoded),
        sha256=hashlib.sha256(encoded).hexdigest(), decoded_size=len(decoded),
        decoded_sha256=hashlib.sha256(decoded).hexdigest())
    record = dict(identity, native_tool_roles=summary, **{NATIVE_ROLE_DETAILS_KEY: reference})
    record_bytes = (json.dumps(record, sort_keys=True) + '\n').encode('utf-8')
    if len(record_bytes) + len(encoded) + 4096 >= len(full_text.encode('utf-8')):
        return identity
    path = Path(root) / NATIVE_ROLE_DETAILS_NAME
    if create and not os.path.lexists(path):
        temporary = path.with_name(path.name + '.' + uuid.uuid4().hex + '.part')
        try:
            with temporary.open('xb') as output:
                output.write(encoded); output.flush(); os.fsync(output.fileno())
            try:
                os.link(temporary, path)
            except FileExistsError:
                pass
        finally:
            temporary.unlink(missing_ok=True)
        sync_shard_directory(Path(root))
    if restore_publication_build_identity(root, record) != identity:
        raise ValueError('Native role detail roundtrip differs')
    return record


def copy_publication_role_details(source, destination, identity):
    if not isinstance(identity, dict) or NATIVE_ROLE_DETAILS_KEY not in identity:
        return
    restore_publication_build_identity(source, identity)
    copy_verified_snapshot(Path(source) / NATIVE_ROLE_DETAILS_NAME,
                           Path(destination) / NATIVE_ROLE_DETAILS_NAME,
                           identity[NATIVE_ROLE_DETAILS_KEY]['sha256'])
    restore_publication_build_identity(destination, identity)


def read_build_envelope(path):
    value = read_small_json(path, BUILD_ENVELOPE_MAX_BYTES)
    if not isinstance(value, dict):
        raise ValueError(f'Invalid build envelope: {path}')
    return restore_publication_build_identity(path.parent, value) if path.name == '.build-inputs.json' else value


def build_envelope_text(value):
    if not isinstance(value, dict):
        raise ValueError('Invalid build envelope')
    text = json.dumps(value, sort_keys=True) + '\n'
    if len(text.encode('utf-8')) > BUILD_ENVELOPE_MAX_BYTES:
        raise ValueError('Build envelope exceeds prepared seal metadata bound')
    return text


def read_snapshot_sha(path):
    if path.is_symlink(): raise ValueError(f'Unsafe snapshot identity path: {path}')
    with path.open('rb') as source: raw=source.read(66)
    if not re.fullmatch(rb'[0-9a-f]{64}\n',raw):
        raise ValueError(f'Invalid snapshot identity: {path}')
    return raw[:64].decode('ascii')


def copy_verified_snapshot(source, destination, expected_sha):
    """Pin small external configuration bytes for the entire edition build."""
    if destination.is_symlink(): raise ValueError(f'Unsafe external snapshot path: {destination}')
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary=destination.with_name(destination.name+'.part')
    if temporary.exists() or temporary.is_symlink(): raise ValueError(f'Unsafe external snapshot path: {temporary}')
    if destination.exists():
        fields = ('st_dev', 'st_ino', 'st_mode', 'st_uid', 'st_gid', 'st_nlink',
                  'st_size', 'st_mtime_ns', 'st_ctime_ns')
        before = destination.lstat()
        if not stat.S_ISREG(before.st_mode):
            raise ValueError(f'Unsafe external snapshot path: {destination}')
        identity = tuple(getattr(before, name) for name in fields)
        digest = sha256_file(destination)
        if (destination.is_symlink() or
                tuple(getattr(destination.lstat(), name) for name in fields) != identity):
            raise ValueError('Pinned snapshot changed while authenticating')
        if digest == expected_sha:
            # A frozen expander may consume this exact inode through a symlink.
            # Revalidate the source as well; destination equality is no release.
            source_before = source.stat()
            source_identity = tuple(getattr(source_before, name) for name in fields)
            source_link = os.readlink(source) if source.is_symlink() else None
            if not stat.S_ISREG(source_before.st_mode) or sha256_file(source) != expected_sha:
                raise ValueError('External snapshot changed while copying')
            if (tuple(getattr(source.stat(), name) for name in fields) != source_identity
                    or (os.readlink(source) if source.is_symlink() else None) != source_link
                    or destination.is_symlink()
                    or tuple(getattr(destination.lstat(), name) for name in fields) != identity):
                raise ValueError('Snapshot identity changed while authenticating')
            return destination
    try:
        shutil.copyfile(source,temporary)
        if sha256_file(temporary)!=expected_sha:
            raise ValueError('External snapshot changed while copying')
        os.replace(temporary,destination)
    finally:
        unlink_artifact(temporary, missing_ok=True)
    return destination


def validate_interwiki_provenance(snapshot, edition, expected_sha):
    provenance=snapshot.with_name('interwiki-map.provenance.json')
    if not provenance.is_file(): return
    record=read_small_json(provenance)
    if (not isinstance(record,dict) or record.get('wiki')!=edition or
            record.get('tsv_sha256')!=expected_sha or record.get('dump_date') is not None):
        raise ValueError('Interwiki map provenance differs from requested edition or bytes')
    raw=snapshot.with_name('interwiki-map.raw.json')
    if record.get('kind')!='current-siteinfo-interwikimap':
        if raw.is_file() and sha256_file(raw)!=record.get('raw_sha256'):
            raise ValueError('Interwiki map raw response differs from provenance')
        return
    if not raw.is_file():
        raise ValueError('Current interwiki map raw response is missing')
    from download_wiktionaries import render_interwiki_map
    from site_info_snapshot import read_capture_bytes
    body=read_capture_bytes(raw)
    if hashlib.sha256(body).hexdigest()!=record.get('raw_sha256'):
        raise ValueError('Interwiki map raw response differs from provenance')
    data=json.loads(body)
    tsv,rows=render_interwiki_map(data)
    wiki=data['query'].get('general',{}).get('wikiid')
    if wiki is not None and wiki!=edition:
        raise ValueError('Interwiki API response belongs to a different edition')
    for key,expected in [('raw_bytes',len(body)),('rows',rows),('tsv_bytes',snapshot.stat().st_size)]:
        if type(record.get(key)) is not int or record[key]!=expected:
            raise ValueError(f'Interwiki map {key} differs from captured response or selected map')
    if len(tsv)==record['tsv_bytes'] and hashlib.sha256(tsv).hexdigest()==expected_sha:
        return
    # Before language flags were captured the same producer emitted exactly
    # the first six fields, with no magic header. Preserve those sealed
    # bytes without permitting mixed rows or inventing a seventh field.
    lines=tsv.split(b'\n')[:-1]
    old_size=len(tsv)-2*rows
    if len(lines)==rows+1:
        old_size-=len(lines[0])+1
        lines=lines[1:]
    if old_size==record['tsv_bytes']:
        legacy=hashlib.sha256()
        for line in lines:
            legacy.update(line[:-2]);legacy.update(b'\n')
        if legacy.hexdigest()==expected_sha:
            return
    raise ValueError('Interwiki map rows differ from the captured API response')


def auxiliary_snapshot_filename(name):
    if name=='page-language':return 'page-language.json'
    if name in FIGURE_SNAPSHOT_FILES:return FIGURE_SNAPSHOT_FILES[name]
    if name=='stylesheet-imports':return 'stylesheet-imports.json'
    if name=='site-statistics-format':return 'site-statistics-format.json'
    if name=='category-statistics-format':return 'category-statistics-format.json'
    if name in ('figure-page-observations','figure-missing-page-observations','figure-shard-observations'):return name+'.json'
    if name=='parser-function-facts':return 'parser-function-facts.json'
    return 'namespace-siteinfo.raw.json' if name=='site-info' else name+'.tsv'


def auxiliary_manifest_filename(name, path=None):
    if name in FIGURE_SNAPSHOT_FILES:return 'figure-inputs.manifest.json'
    if name=='file-metadata' and path is not None:
        shared=Path(path).with_name('figure-inputs.manifest.json')
        if shared.exists() or shared.is_symlink():return shared.name
    if name=='site-info' and path is not None:
        modern=Path(path).with_name('site-info.manifest.json')
        if modern.exists() or modern.is_symlink():return modern.name
    return 'namespace-registry.manifest.json' if name=='site-info' else name+'.manifest.json'


def auxiliary_capture_helper(name, path):
    if name=='figure-page-observations':
        import prepare_figure_page_observations
        return prepare_figure_page_observations
    if name=='figure-shard-observations':
        import prepare_figure_shard_observations
        return prepare_figure_shard_observations
    if name=='figure-missing-page-observations':
        import prepare_figure_missing_page_observations
        return prepare_figure_missing_page_observations
    if name=='page-language':
        import page_language_snapshot
        return page_language_snapshot
    if name=='parser-function-facts':
        import prepare_parser_function_facts
        return prepare_parser_function_facts
    if name in FIGURE_SNAPSHOT_FILES:
        import prepare_figure_metadata
        return prepare_figure_metadata
    if name=='stylesheet-imports':
        import prepare_stylesheet_imports
        return prepare_stylesheet_imports
    if name=='file-metadata':
        manifest=path.with_name(auxiliary_manifest_filename(name))
        header=None
        if path.is_file():
            with path.open('rb') as stream:header=stream.readline(256).rstrip(b'\r\n')
        if not (manifest.exists() or manifest.is_symlink()):
            if header==b'# wikidict-file-metadata-v2':raise ValueError('File metadata v2 requires its capture manifest')
            return None
        record=read_small_json(manifest)
        if not isinstance(record,dict):raise ValueError('Invalid file metadata provenance')
        schema=record.get('schema')
        if schema=='wikidict.figure-inputs.v1':
            import prepare_figure_metadata
            return prepare_figure_metadata
        if schema=='wikidict.file-metadata-capture.v2':
            import prepare_file_metadata_v2
            return prepare_file_metadata_v2
        if schema in ('wikidict.file-metadata-union.v1','wikidict.file-metadata-union.v2'):
            import prepare_file_metadata_union
            return prepare_file_metadata_union
        if schema not in (None,'wikidict.file-metadata-capture.v1') or header==b'# wikidict-file-metadata-v2':
            raise ValueError('Unsupported file metadata capture schema/header')
        # Preserve the established generic contract for v1 and schema-less data.
        return None
    if name=='wikibase-page-links':
        import prepare_wikibase_page_links
        return prepare_wikibase_page_links
    if name=='category-statistics-format':
        import prepare_category_statistics_format
        return prepare_category_statistics_format
    if name=='site-statistics-format':
        import prepare_site_statistics_format
        return prepare_site_statistics_format
    if name=='site-info':
        if auxiliary_manifest_filename(name,path)=='site-info.manifest.json':
            import prepare_site_info
            return prepare_site_info
        # A v2 snapshot without its manifest cannot fall back to legacy capture.
        raw=read_small_json(path,2*1024*1024)
        if isinstance(raw,dict) and 'schema' in raw:
            raise ValueError('Versioned site-info requires its capture manifest')
        import site_info_snapshot
        return site_info_snapshot
    if name=='commons-data':
        with path.open('rb') as stream:header=stream.readline(256).rstrip(b'\r\n')
        explicit_states=header==b'# wikidict-commons-data-v2'
        manifest=path.with_name(auxiliary_manifest_filename(name))
        if not (manifest.exists() or manifest.is_symlink()):
            if explicit_states:raise ValueError('Explicit Commons states require a v2 capture manifest or a v3 capture manifest')
            return None
        record=read_small_json(manifest)
        if not isinstance(record,dict):raise ValueError('Invalid Commons-data provenance')
        capture_schemas = ('wikidict.commons-data-capture.v2', 'wikidict.commons-data-capture.v3')
        if explicit_states and record.get('schema') not in capture_schemas:
            raise ValueError('Explicit Commons states require a v2 capture manifest or a v3 capture manifest')
        # Explicit capture schemas must pass replay, including unknown schemas.
        # Only schema-less legacy snapshots use generic manifest validation.
        if 'schema' not in record:return None
        if record.get('schema') in capture_schemas:
            import prepare_commons_data_v2
            return prepare_commons_data_v2
        import prepare_commons_data
        return prepare_commons_data
    if name=='date-numbering':
        import prepare_date_numbering
        return prepare_date_numbering
    if name=='language-names':
        record=read_small_json(path.with_name(auxiliary_manifest_filename(name)))
        if isinstance(record,dict) and record.get('schema')=='wikidict.language-names-parser-capture.v1':
            import prepare_language_names_parser
            return prepare_language_names_parser
        if isinstance(record,dict) and record.get('schema')=='wikidict.language-names-profile-union.v1':
            import prepare_language_names_union
            return prepare_language_names_union
        if isinstance(record,dict) and record.get('schema')=='wikidict.language-names-autonym-capture.v1':
            import prepare_language_names_autonyms
            return prepare_language_names_autonyms
        if isinstance(record,dict) and record.get('schema')=='wikidict.language-names-translate-capture.v1':
            import prepare_language_names_translate
            return prepare_language_names_translate
        if isinstance(record,dict) and record.get('schema')=='wikidict.language-names-capture.v2':
            import prepare_language_names_generic
            return prepare_language_names_generic
        import prepare_language_names
        return prepare_language_names
    if name=='image-options':
        import prepare_image_options
        return prepare_image_options
    if name=='behavior-switches':
        import prepare_behavior_switches
        return prepare_behavior_switches
    if name=='magic-words':
        record=read_small_json(path.with_name(auxiliary_manifest_filename(name)))
        if isinstance(record,dict) and type(record.get('version')) is int and record['version']==11:
            import prepare_magic_words_raw
            return prepare_magic_words_raw
        if isinstance(record,dict) and type(record.get('version')) is int and record['version']==10:
            import prepare_magic_words_file_page
            return prepare_magic_words_file_page
        if isinstance(record,dict) and type(record.get('version')) is int and record['version'] in (7,9):
            import prepare_magic_words_category
            return prepare_magic_words_category
        if isinstance(record,dict) and type(record.get('version')) is int and record['version']==6:
            import prepare_magic_words_statistics
            return prepare_magic_words_statistics
        if isinstance(record,dict) and type(record.get('version')) is int and record['version']==5:
            import prepare_magic_words_lst
            return prepare_magic_words_lst
        import prepare_magic_words_language
        return prepare_magic_words_language
    if name in ('wikibase-entities','wikibase-entity-terms'):
        import prepare_wikibase_entities
        return prepare_wikibase_entities
    if name=='interface-messages':
        manifest=path.with_name(auxiliary_manifest_filename(name))
        if not (manifest.exists() or manifest.is_symlink()):return None
        record=read_small_json(manifest)
        if not isinstance(record,dict):raise ValueError('Invalid interface-message provenance')
        # Older explicit snapshots predate capture schemas. A present schema
        # must pass the current helper, including unknown/unsupported schemas.
        if 'schema' not in record:return None
    elif name=='language-fallbacks':
        record=read_small_json(path.with_name(auxiliary_manifest_filename(name)))
    else:
        return None
    if isinstance(record,dict) and record.get('schema') in ('wikidict.language-messages-union.v1','wikidict.language-messages-union.v2'):
        import prepare_language_messages_union
        return prepare_language_messages_union
    if isinstance(record,dict) and record.get('schema') in ('wikidict.language-messages-capture.v2','wikidict.language-messages-complete.v1'):
        import prepare_language_messages_v2
        return prepare_language_messages_v2
    import prepare_language_messages
    return prepare_language_messages


# Only exact successful file-v2 replays are reusable. Every call still checks
# the current producer and hashes the complete evidence inventory. Store JSON
# and tuples so callers cannot mutate the cached proof through returned dicts.
_FILE_METADATA_V2_REPLAYS={}


# Successful generic-name replays are process-local; every reuse still hashes
# the complete capture inventory. A producer/runtime change requires a restart.
_GENERIC_LANGUAGE_NAMES_REPLAYS={}
_GENERIC_LANGUAGE_NAMES_RUNTIME=None


def generic_language_names_runtime(helper):
    def config_value(value):
        if isinstance(value,frozenset):return sorted(value)
        raise ValueError('Unsupported language names runtime configuration')
    constants={name:value for name,value in vars(helper).items() if name.isupper()}
    config=json.dumps(constants,sort_keys=True,separators=(',',':'),default=config_value)
    functions=[]
    for name,value in sorted(vars(helper).items()):
        if callable(value) and getattr(value,'__module__',None)==helper.__name__:
            function=getattr(value,'__wrapped__',value)
            functions.append((name,value,getattr(function,'__code__',None),
                              repr(getattr(function,'__defaults__',None)),
                              repr(getattr(function,'__kwdefaults__',None))))
    return (helper,helper.evidence,config,tuple(functions))


def generic_language_names_capture(helper,path,edition,date):
    global _GENERIC_LANGUAGE_NAMES_RUNTIME
    path=Path(path)
    if (path.name!='language-names.tsv' or path.is_symlink() or
            path.parent.is_symlink() or not path.parent.is_dir()):
        raise ValueError('Invalid language names snapshot path')
    producer=json.dumps(helper.producer(),sort_keys=True,separators=(',',':'))
    runtime=(producer,generic_language_names_runtime(helper))
    if _GENERIC_LANGUAGE_NAMES_RUNTIME is not None and runtime!=_GENERIC_LANGUAGE_NAMES_RUNTIME:
        raise ValueError('Language names producer/runtime changed; restart the builder')
    manifest_path=path.with_name('language-names.manifest.json')
    manifest_sha=hashlib.sha256(helper.evidence.small(manifest_path,helper.MAX_MANIFEST)).hexdigest()
    key=(producer,manifest_sha)
    previous=_GENERIC_LANGUAGE_NAMES_REPLAYS.get(key)
    if previous is None:
        record=helper.validate_snapshot(path,edition,date)
        artifacts=helper.capture_artifacts(path,record)
    else:
        record=json.loads(previous[0])
        if ((edition is not None and record['wiki']!=edition) or
                (date is not None and record['date']!=date)):
            raise ValueError('Language names edition/date mismatch')
        payload=helper.payload(path.parent)
        if payload!=record['artifacts']:
            raise ValueError('Language names evidence inventory changed')
        artifacts={name:item['sha256'] for name,item in payload.items()}
        for name in (helper.COMPLETE,'language-names.manifest.json'):
            artifacts[name]=hashlib.sha256(helper.evidence.small(path.with_name(name),helper.MAX_MANIFEST)).hexdigest()
    inventory=tuple(sorted(artifacts.items()))
    if (artifacts.get('language-names.manifest.json')!=manifest_sha or
            runtime!=(json.dumps(helper.producer(),sort_keys=True,separators=(',',':')),
                      generic_language_names_runtime(helper)) or
            (previous is not None and inventory!=previous[1])):
        raise ValueError('Language names capture or producer changed during validation')
    if previous is None:
        if len(_GENERIC_LANGUAGE_NAMES_REPLAYS)>=32:_GENERIC_LANGUAGE_NAMES_REPLAYS.clear()
        _GENERIC_LANGUAGE_NAMES_REPLAYS[key]=(json.dumps(record,sort_keys=True,separators=(',',':')),inventory)
        _GENERIC_LANGUAGE_NAMES_RUNTIME=runtime
    # Never expose the mutable objects retained by the cache.
    return json.loads(_GENERIC_LANGUAGE_NAMES_REPLAYS[key][0]),dict(inventory)


def require_auxiliary_tooling(snapshots):
    """Resolve selected capture helpers before any expensive semantic replay."""
    figure_roots={Path(path).parent for name,path in snapshots.items() if name in FIGURE_SNAPSHOT_FILES}
    for name,path in snapshots.items():
        # A co-located Provider belongs to the already selected Figure reader.
        if name=='file-metadata' and Path(path).parent in figure_roots:continue
        auxiliary_capture_helper(name,Path(path))
    if _PYTHON_TOOLING is not None:_PYTHON_TOOLING.require_unchanged()


def validated_auxiliary_capture(name, path, edition=None, date=None):
    helper=auxiliary_capture_helper(name,path)
    if helper is None:return None
    if name in ('page-language','figure-page-observations','figure-missing-page-observations','figure-shard-observations'):return helper.validated_capture(path,edition,date)
    if name in FIGURE_SNAPSHOT_FILES:
        paths={role:Path(path).with_name(filename) for role,filename in FIGURE_SNAPSHOT_FILES.items()}
        return verified_figure_tuple(helper,paths,edition,date)[name]
    if name=='language-names' and helper.__name__=='prepare_language_names_generic':
        return generic_language_names_capture(helper,path,edition,date)
    replay_key=None;previous=None
    if name=='file-metadata' and helper.__name__ in ('prepare_file_metadata_v2','prepare_file_metadata_union'):
        path=Path(path)
        if (path.name!='file-metadata.tsv' or path.is_symlink() or
                path.parent.is_symlink() or not path.parent.is_dir()):
            raise ValueError('Invalid file metadata snapshot path')
        producer_key=json.dumps(helper.producer(),sort_keys=True,separators=(',',':'))
        manifest_digest=hashlib.sha256(helper.small(path.with_name(helper.MANIFEST),helper.MAX_MANIFEST)).hexdigest()
        replay_key=(producer_key,manifest_digest)
        previous=_FILE_METADATA_V2_REPLAYS.get(replay_key)
    if getattr(helper,'__name__',None) in (
            'prepare_wikibase_entities','prepare_language_messages',
            'prepare_language_messages_v2','prepare_language_messages_union','prepare_date_numbering',
            'prepare_site_info','prepare_language_names_translate','prepare_parser_function_facts',
            'prepare_category_statistics_format'):
        # These helpers replay the complete capture inside capture_artifacts.
        # Bind that one replay to exact preread bytes, rather than replaying the
        # inventory twice at this boundary. Other boundaries still replay.
        manifest_name=auxiliary_manifest_filename(name,path)
        manifest_path=Path(path).with_name(manifest_name)
        if helper.__name__=='prepare_wikibase_entities':
            manifest_raw=helper.regular(manifest_path,helper.MAX_PROOF_BYTES)
            record=helper.parse_json(manifest_raw)
        elif helper.__name__=='prepare_category_statistics_format':
            manifest_raw=helper.read(manifest_path)
            record=helper.e.decode(manifest_raw)
        else:
            manifest_raw=helper.evidence.small(manifest_path,helper.MAX_MANIFEST)
            record=helper.evidence.decode(manifest_raw)
        if (not isinstance(record,dict) or
                (edition is not None and record.get('wiki')!=edition) or
                (date is not None and record.get('date')!=date)):
            raise ValueError('Auxiliary capture edition/date mismatch: '+name)
        if helper.__name__=='prepare_wikibase_entities':
            storage={}
            artifacts=helper.capture_artifacts(path,record,_storage_out=storage)
            if storage:
                record={**record, '_wikibase_storage':storage}
        else:
            artifacts=helper.capture_artifacts(path,record)
        if artifacts.get(manifest_name)!=hashlib.sha256(manifest_raw).hexdigest():
            raise ValueError('Auxiliary manifest changed during validation: '+name)
    else:
        if previous is None:
            record=helper.validate_snapshot(path,edition,date)
        else:
            record=json.loads(previous[0])
            if ((edition is not None and record['wiki']!=edition) or
                    (date is not None and record['date']!=date)):
                raise ValueError('File metadata edition/date mismatch')
        if name=='magic-words':
            artifacts=dict(record['artifacts'])
            artifacts['magic-words.manifest.json']=sha256_file(path.with_name('magic-words.manifest.json'))
        else:
            artifacts=helper.capture_artifacts(path,record)
    if not isinstance(artifacts,dict) or auxiliary_manifest_filename(name,path) not in artifacts or auxiliary_snapshot_filename(name) not in artifacts:
        raise ValueError('Incomplete auxiliary capture inventory: '+name)
    for filename,digest in artifacts.items():
        if (not isinstance(filename,str) or Path(filename).name!=filename or filename in ('.','..') or
                not isinstance(digest,str) or not re.fullmatch('[0-9a-f]{64}',digest)):
            raise ValueError('Unsafe auxiliary capture inventory: '+name)
    if replay_key is not None:
        inventory=tuple(sorted(artifacts.items()))
        if (artifacts[helper.MANIFEST]!=replay_key[1] or
                json.dumps(helper.producer(),sort_keys=True,separators=(',',':'))!=replay_key[0] or
                (previous is not None and inventory!=previous[1])):
            raise ValueError('File metadata capture changed during validation')
        if previous is None:
            if len(_FILE_METADATA_V2_REPLAYS)>=32:_FILE_METADATA_V2_REPLAYS.clear()
            _FILE_METADATA_V2_REPLAYS[replay_key]=(json.dumps(record,sort_keys=True,separators=(',',':')),inventory)
    return record,artifacts

def auxiliary_artifact_digest(artifacts):
    return hashlib.sha256(json.dumps(artifacts,sort_keys=True,separators=(',',':')).encode()).hexdigest()


def auxiliary_capture_identities(snapshots, edition=None, date=None):
    manifests={};artifacts={}
    figures=validated_figure_tuple(snapshots,edition,date)
    for name,source in sorted((snapshots or {}).items()):
        capture=figures[name] if name in figures else validated_auxiliary_capture(name,Path(source),edition,date)
        if capture is not None:
            _,inventory=capture
            manifests[name]=inventory[auxiliary_manifest_filename(name,Path(source))]
            artifacts[name]=auxiliary_artifact_digest(inventory)
    require_matching_wikibase_captures(artifacts)
    return manifests,artifacts


def require_auxiliary_capture_identity(snapshots, identity):
    if identity is None:return
    manifests,artifacts=auxiliary_capture_identities(snapshots)
    if (manifests!=identity.get('auxiliary_capture_sha256',{}) or
            artifacts!=identity.get('auxiliary_capture_artifact_sha256',{})):
        raise ValueError('Auxiliary capture changed during build')


def verified_auxiliary_hashes(snapshots, edition=None, date=None, *, captured_selection=None):
    return _validated_auxiliary_state(snapshots,edition,date,captured_selection=captured_selection)[0]


_FIGURE_TUPLE_REPLAYS = {}
_FIGURE_TUPLE_REPLAY_LOCK = threading.RLock()


def release_figure_parent_replays():
    # Results remain reusable, but retain at most one set of large parent
    # documents per thread, and none after its snapshot pinning boundary.
    owner = threading.current_thread()
    with _FIGURE_TUPLE_REPLAY_LOCK:
        for key, entry in tuple(_FIGURE_TUPLE_REPLAYS.items()):
            if len(entry) == 3 and (entry[2]['owner'] is owner or not entry[2]['owner'].is_alive()):
                entry[2]['retained'].clear()
                entry[2]['inventory'].clear()
                _FIGURE_TUPLE_REPLAYS[key] = entry[:2]



_FIGURE_KERNEL_PATHS = (sys.platform.startswith('linux') and hasattr(os, 'O_PATH') and
                        os.path.isdir('/proc/self/fd'))


def _capture_directory_members(directory):
    # POSIX siblings have the same prefix. Sort their spellings once instead
    # of comparing every parent component at each step of the sort.
    return tuple(sorted(directory.iterdir(), key=os.fspath if os.name == 'posix' else None))


def _figure_replay_identity(path, *, directory=False):
    """Bind a lexical name and its resolved object without reading payload bytes."""
    def fields(value):
        return (value.st_dev, value.st_ino, value.st_mode, value.st_uid, value.st_gid,
                value.st_nlink, value.st_size, value.st_mtime_ns, value.st_ctime_ns)
    lexical = path.lstat()
    kind = stat.S_ISDIR if directory else stat.S_ISREG
    if not kind(lexical.st_mode):
        raise ValueError('Unsafe Figure replay path: ' + str(path))
    target = None
    if _FIGURE_KERNEL_PATHS and path.is_absolute():
        # O_PATH binds metadata without opening the payload. Use the kernel's
        # name only when it is identical to the caller's absolute spelling.
        try:
            fd = os.open(path, os.O_PATH | os.O_NOFOLLOW)
        except OSError as error:
            if error.errno not in (errno.EMFILE, errno.ENFILE, errno.ENOSYS, errno.EINVAL, errno.EPERM, errno.EACCES):
                raise
        else:
            try:
                target = os.fstat(fd)
                try:
                    kernel_name = os.readlink(f'/proc/self/fd/{fd}')
                except OSError:
                    kernel_name = None
                resolved = kernel_name if kernel_name == str(path) else str(path.resolve(strict=True))
            finally:
                os.close(fd)
    if target is None:
        target = path.stat()
        resolved = str(path.resolve(strict=True))
    if fields(lexical) != fields(target) or fields(path.lstat()) != fields(lexical):
        raise ValueError('Figure replay path changed while checking identity')
    return resolved, fields(lexical), fields(target)


class _FigureReadsetGuard(tuple):
    """In-process discovery receipt, not a semantic-verification or hash grant."""
    def __new__(cls, root, guard, sql_downloads=None):
        value = super().__new__(cls, guard)
        value._root = str(Path(root).absolute())
        value.sql_downloads = sql_downloads
        value._readset = value._census()
        return value

    def _census(self):
        # Destination hashes may be filled only by the existing complete tuple
        # validator. Bind discovery independently of those deferred digests.
        return (json.dumps(self[0], sort_keys=True, separators=(',', ':')),
                tuple(sorted((name, stamp) for name, (stamp, _) in self[1].items())),
                tuple(sorted(self[2].items())))

    def __reduce__(self):
        # Copies/serialization retain the historical tuple API, not authority
        # to skip discovery in another object or interpreter.
        return tuple, (tuple(self),)


def figure_sql_downloads(helper):
    binding = getattr(helper, 'inventory_sql_downloads', None)
    return binding.get() if binding is not None else None


def figure_tuple_guard(helper, root, *, authenticated=None, deferred_capture=None):
    """Hash the initial readset; reuse its digests only under exact local guards."""
    evidence = helper.evidence
    files, directories, initial = set(), {}, {}
    active, visited, closed_prefixes = set(), set(), set()
    complete_manifests = set()

    def capture(directory, required=None):
        directory = Path(directory)
        if directory in active or directory.is_symlink() or not directory.is_dir():
            raise ValueError('Unsafe or recursive Figure capture authority')
        if directory in visited:
            return True
        active.add(directory)
        members = _capture_directory_members(directory)
        if deferred_capture is not None and directory == Path(root):
            # Reject missing members of a selected complete capture before reading
            # payloads. Only the full replay below can authenticate these files.
            manifest = helper.decode(helper.small(directory / helper.MANIFEST))
            if isinstance(manifest, dict) and isinstance(manifest.get('artifacts'), dict):
                # Compare top-level names without opening paths from the manifest.
                required = {name.partition('/')[0] for name in manifest['artifacts']}
                required.add(helper.COMPLETE)
        if required:
            missing = sorted(required.difference(path.name for path in members))
            if missing:
                preview = ', '.join(missing[:8])
                if len(missing) > 8:
                    preview += f' (+{len(missing) - 8} more)'
                raise FileNotFoundError(f'Missing Figure capture members in {directory}: {preview}')
        directories[directory] = (directory.stat().st_dev, directory.stat().st_ino, members,
                                  _figure_replay_identity(directory, directory=True))
        if any(path.is_dir() and not path.is_symlink() for path in members):
            # The maintained enumerator admits only declared materialized origin
            # directories. Full semantic replay still precedes publishing proof.
            if not hasattr(helper, 'capture_member_paths'):
                return False
            contained, custody = helper.capture_member_paths(directory, include_markers=True)
            for parent in custody:
                if parent.resolve() != parent or any(path.is_symlink() for path in (parent, *parent.parents)):
                    raise ValueError('Unsafe contained Figure replay authority')
                st = parent.stat()
                directories[parent] = (st.st_dev, st.st_ino, _capture_directory_members(parent),
                                       _figure_replay_identity(parent, directory=True))
            payload_members = tuple(contained.values())
        else:
            payload_members = members
        if deferred_capture is not None and directory == Path(root):
            deferred_capture.update(payload_members)
        files.update(payload_members)
        initial.update((path, _figure_replay_identity(path)) for path in payload_members)
        inventory_path = directory / helper.INVENTORY
        if inventory_path in members:
            inventory = helper.decode(helper.small(inventory_path))
            for source in inventory['sources']:
                path = (helper.inventory_sql_path(source, inventory['wiki'], inventory['date'])
                        if figure_sql_downloads(helper) is not None else Path(source['path']))
                if not path.is_absolute():
                    raise ValueError('Relative Figure SQL authority')
                files.add(path)
        requests = directory / helper.FILE_REQUESTS
        if requests in members:
            with requests.open('rb') as stream:
                first = stream.readline(getattr(helper, 'STREAM_HEADER_LIMIT', helper.MAX_METADATA) + 1)
            try:
                header = helper.decode(first)
            except (ValueError, UnicodeError):
                # Legacy request inventories are bounded JSON, and need not
                # use the stream writer's one-record-per-line encoding.
                header = helper.decode(helper.small(requests))
            if isinstance(header, dict) and header.get('schema') == getattr(helper, 'REQUEST_STREAM_SCHEMA', None):
                # Source records have one line per raw response, in exact order.
                with requests.open('rb') as stream:
                    next(stream)
                    sources = (helper.decode(line) for line in iter(lambda: stream.readline(helper.STREAM_HEADER_LIMIT + 1), b''))
                    if not add_sources(sources):
                        return False
            elif isinstance(header, list):
                if not add_sources(header):
                    return False
            else:
                return False
        active.remove(directory)
        visited.add(directory)
        return True

    def closed_prefix(path):
        path = Path(path)
        if not path.is_absolute() or path.resolve() != path or path.is_symlink():
            raise ValueError('Unsafe closed Figure cache authority')
        if path in closed_prefixes:
            return True
        files.add(path)
        initial[path] = _figure_replay_identity(path)
        record = helper.decode(helper.small(path))
        if (not isinstance(record, dict) or record.get('schema') != getattr(helper, 'CLOSED_PREFIX_SCHEMA', None) or
                set(record) != {'schema', 'wiki', 'date', 'source_root', 'original_root', 'closure', 'light_titles'}):
            return False
        roots = [record.get(name) for name in ('source_root', 'original_root')]
        closure = record['closure']
        if (any(not isinstance(value, str) for value in roots) or
                not isinstance(closure, dict) or set(closure) != {'path', 'bytes', 'sha256'} or
                not isinstance(closure['path'], str)):
            return False
        directory, original = map(Path, roots)
        closure_path = Path(closure['path'])
        if any(not value.is_absolute() or value.resolve() != value or value.is_symlink()
               for value in (directory, original, closure_path)):
            raise ValueError('Unsafe closed Figure evidence locator')
        files.add(closure_path)
        initial[closure_path] = _figure_replay_identity(closure_path)
        # The semantic reader maps every closure artifact into this failed
        # directory, then replays its request journal for external authorities.
        # Collect the entire directory, including rejected and pending evidence.
        required = None
        if deferred_capture is not None:
            # A closed oversize prefix always replays this inventory, plan and
            # journal. Report missing inputs before hashing its surviving files.
            required = {helper.INVENTORY, helper.PLAN, helper.FILE_REQUESTS, helper.QUERY_INPUTS,
                        helper.ROLES['figure-sizing-raw'], helper.ROLES['figure-sizing-site'],
                        helper.ROLES['figure-siteinfo']}
        if not capture(directory, required):
            return False
        closed_prefixes.add(path)
        return True

    def add_sources(sources):
        for source in sources:
            kind = source.get('kind')
            if kind == 'retained-request':
                path = Path(source['path'])
                if not path.is_absolute():
                    raise ValueError('Relative retained Figure authority')
                files.add(path)
                initial[path] = _figure_replay_identity(path)
                record = helper.decode(helper.small(path))
                if 'observed_svg_occurrences' in record:
                    observations, artifacts = record['observed_svg_occurrences'], record.get('artifacts')
                    if ('observed_svg_width_px' in record or not isinstance(observations, list) or
                            not 1 <= len(observations) <= 50 or not isinstance(artifacts, dict) or
                            not 7 <= len(artifacts) <= 4 + 3 * 50):
                        return False
                    # The strict reader opens only declared artifacts, each at
                    # most one directory below this record. Semantic replay is
                    # still required before this complete readset can be cached.
                    record_directories = {path.parent}
                    record_members = []
                    for name in artifacts:
                        if not isinstance(name, str) or not 1 <= len(name.split('/')) <= 2:
                            return False
                        parts = name.split('/')
                        for part in parts:
                            try:
                                helper.observed_artifact_name(part)
                            except ValueError:
                                return False
                        member = path.parent.joinpath(*parts)
                        record_directories.add(member.parent)
                        record_members.append(member)
                    # Snapshot each directory once before reading its members. The
                    # final pass checks the full membership again after hashing.
                    for directory in sorted(record_directories):
                        if directory.is_symlink() or not directory.is_dir():
                            raise ValueError('Unsafe contained Figure authority directory')
                        if directory.resolve() != directory:
                            return False
                        st = directory.stat()
                        identity = (st.st_dev, st.st_ino, _capture_directory_members(directory),
                                    _figure_replay_identity(directory, directory=True))
                        if directories.setdefault(directory, identity) != identity:
                            raise ValueError('Contained Figure membership changed while collecting inputs')
                    for member in record_members:
                        files.add(member)
                        initial.setdefault(member, _figure_replay_identity(member))
                    continue
                for name in record['artifacts']:
                    (helper.observed_artifact_name if 'observed_svg_width_px' in record else helper.metadata.safe_name)(name)
                    files.add(path.parent / name)
            elif kind == 'retained-occurrences':
                if not capture(Path(source['path'])):
                    return False
            elif kind == 'complete-stream':
                locator = source['path']
                if locator in complete_manifests:
                    continue
                path = Path(locator)
                if (not path.is_absolute() or path.resolve() != path or
                        path.name != helper.MANIFEST or path.is_symlink()):
                    raise ValueError('Unsafe complete Figure cache authority')
                if authenticated is None and path.parent not in visited and path.parent not in active:
                    # A completed parent needs all projection roles. Check their
                    # presence before following its potentially large request journal.
                    for filename in getattr(helper, 'ROLES', {}).values():
                        (path.parent / filename).stat()
                # Complete parents share the same replay readset. Collect each
                # ancestor once; initial semantic replay still validates every
                # batch reference before any result enters this local cache.
                if not capture(path.parent):
                    return False
                # Later batches share the captured path and its final identity
                # checks. Semantic replay still checks each batch's own record.
                complete_manifests.add(locator)
            elif kind == 'closed-prefix':
                if not closed_prefix(source['path']):
                    return False
            elif kind not in ('http-archived', 'http-archived-light', 'http-archived-lean'):
                # Unknown source families retain full maintained replay.
                return False
        return True

    runtime = (helper.producer(), helper.metadata.producer(), helper.site_info.producer())
    if type(authenticated) is _FigureReadsetGuard and deferred_capture is None:
        # Only this guard's complete cold discovery can lend its readset. Plain
        # tuples still follow capture(), including every journal/inventory row.
        if (str(Path(root).absolute()) != authenticated._root or authenticated.sql_downloads != figure_sql_downloads(helper) or
                authenticated._census() != authenticated._readset or
                any(identity is None for _, identity in authenticated[1].values())):
            return None
        files.update(map(Path, authenticated[1]))
        directories.update((Path(path), value) for path, value in authenticated[2].items())
    elif not capture(root):
        return None
    directory_proof = {str(path): value for path, value in directories.items()}
    if authenticated is not None and (runtime != authenticated[0] or
            set(map(str, files)) != set(authenticated[1]) or directory_proof != authenticated[2]):
        return None
    identities = {}
    for path in sorted(files):
        before = _figure_replay_identity(path)
        if path in initial and before != initial[path]:
            raise ValueError('Figure replay authority changed while collecting inputs')
        if deferred_capture is not None and path in deferred_capture:
            identity = None
        elif authenticated is None:
            identity = evidence.fingerprint(path)
        else:
            previous, identity = authenticated[1][str(path)]
            if before != previous:
                return None
        if _figure_replay_identity(path) != before:
            raise ValueError('Figure replay input changed while hashing')
        identities[str(path)] = (before, identity)
    # A later file check must not hide a mutation of an earlier member.
    for path, (before, _) in identities.items():
        if _figure_replay_identity(Path(path)) != before:
            raise ValueError('Figure replay input changed at final boundary')
    for directory, identity in directories.items():
        current = directory.stat()
        if directory.is_symlink() or (current.st_dev, current.st_ino, _capture_directory_members(directory),
                _figure_replay_identity(directory, directory=True)) != identity:
            raise ValueError('Figure replay membership changed while hashing')
    if (helper.producer(), helper.metadata.producer(), helper.site_info.producer()) != runtime:
        raise ValueError('Figure replay helper changed while hashing')
    return _FigureReadsetGuard(root, (runtime, identities,
                                     {str(path): value for path, value in directories.items()}), figure_sql_downloads(helper))



_SharedFigureRows = namedtuple('_SharedFigureRows', ('template', 'outputs'))


def _encode_cached_figure_result(result):
    """Keep one JSON row when the verified roles share a manifest and inventory."""
    def encode(value):
        return json.dumps(value, sort_keys=True, separators=(',', ':'))

    first = next(iter(result.values()), None)
    if len(result) < 2 or not isinstance(first, (list, tuple)) or len(first) != 2:
        return encode(result)
    manifest, inventory = first
    if type(manifest) is not dict or type(inventory) is not dict:
        return encode(result)
    missing = object()
    outputs = {}
    for role, pair in result.items():
        if not isinstance(pair, (list, tuple)) or len(pair) != 2:
            return encode(result)
        row, files = pair
        # The normal verifier makes shallow row copies. Identity also keeps
        # unusual values such as false and 0 from being merged by equality.
        if (type(role) is not str or type(row) is not dict or type(files) is not dict or
                type(row.get('output_sha256')) is not str or len(row) != len(manifest) or
                any(type(k) is not str or manifest.get(k, missing) is not v
                    for k, v in row.items() if k != 'output_sha256') or
                len(files) != len(inventory) or any(type(k) is not str or inventory.get(k, missing) is not v
                    for k, v in files.items())):
            return encode(result)
        outputs[role] = row['output_sha256']
    return _SharedFigureRows(encode(first), tuple(sorted(outputs.items())))


def _decode_cached_figure_result(value):
    if isinstance(value, str):
        return json.loads(value)
    result = {}
    for role, output in value.outputs:
        row = json.loads(value.template)
        row[0]['output_sha256'] = output
        result[role] = row
    return result


def _copied_materialized_figure(helper, paths, parent_paths, source, guard, deferred):
    """Recognize a byte-identical copy of this interpreter's verified self-contained capture."""
    if not (source and deferred and getattr(helper, 'MATERIALIZED_HTTP_MODE', None) == 'materialized-http-origins-v1' and
            isinstance(guard, _FigureReadsetGuard) and
            isinstance(source[0], _FigureReadsetGuard) and guard[0] == source[0][0] and
            guard.sql_downloads == source[0].sql_downloads and set(parent_paths) == set(paths)):
        return None
    names = {**helper.ROLES, 'file-metadata': helper.PROVIDER}
    if set(names) != set(paths) or any(Path(path).name != names[role] or
            Path(parent_paths[role]).name != names[role] for role, path in paths.items()):
        return None
    root, parent = Path(guard._root), Path(source[0]._root)
    if (root.is_relative_to(parent) or parent.is_relative_to(root) or root.resolve() != root or
            parent.resolve() != parent):
        return None
    def contained_dirs(base, readset):
        result = set()
        for name in readset[2]:
            directory = Path(name)
            if directory == base:
                continue
            if directory.parent != base or not re.fullmatch('figure-origin-[0-9a-f]{64}', directory.name):
                return None
            result.add(directory.name)
        return result
    # The strict capture enumerator admits these directories only for materialized
    # HTTP plans. Other capture formats retain their own destination replay.
    origins = contained_dirs(parent, source[0])
    if not origins or origins != contained_dirs(root, guard):
        return None
    old_files = source[0][1]
    contained = {Path(name).relative_to(parent) for name in old_files if Path(name).is_relative_to(parent)}
    if contained != {path.relative_to(root) for path in deferred}:
        return None
    old_external = {name: row for name, row in old_files.items() if not Path(name).is_relative_to(parent)}
    external = {name: row for name, row in guard[1].items() if not Path(name).is_relative_to(root)}
    if (old_external != external or any(name != stamp[0] or Path(name).is_relative_to(root) or
            Path(name).is_relative_to(parent) for name, (stamp, _) in external.items())):
        return None
    seen = {row[0][1][:2] for row in old_files.values()}
    for path in deferred:
        stamp, _ = guard[1][str(path)]
        inode = stamp[1][:2]
        if inode in seen or stamp[0] != str(path) or stamp[1][5] != 1:
            raise ValueError('Aliased materialized Figure staging member')
        seen.add(inode)
        original = old_files[str(parent/path.relative_to(root))][1]
        if stamp[1][6] != original['size'] or sha256_file(path) != original['sha256']:
            raise ValueError('Copied materialized Figure member differs from verified source')
    if figure_tuple_guard(helper, parent, authenticated=source[0]) != source[0]:
        raise ValueError('Figure parent changed during staged copy verification')
    return {role: (manifest, inventory) for role, (manifest, inventory) in
            _decode_cached_figure_result(source[1]).items()}


def verified_figure_tuple(helper, paths, edition=None, date=None, *, parent_paths=None):
    """Reuse only this interpreter's completed replay under fresh identity guards."""
    key = tuple(sorted((role, str(Path(path).absolute())) for role, path in paths.items()))
    roots = {Path(path).parent for path in paths.values()}
    if len(roots) != 1:
        return helper.verify_tuple(paths, edition, date)
    with _FIGURE_TUPLE_REPLAY_LOCK:
        previous = _FIGURE_TUPLE_REPLAYS.get(key)
    if previous is not None and getattr(previous[0], 'sql_downloads', None) != figure_sql_downloads(helper):
        previous = None  # A distinct explicit archive root needs its own cold replay.
    root = roots.pop()
    deferred = set() if previous is None and callable(getattr(helper, 'capture_member_paths', None)) else None
    guard = figure_tuple_guard(helper, root, authenticated=None if previous is None else previous[0],
                               deferred_capture=deferred)
    if previous is not None:
        if guard is None or guard != previous[0]:
            with _FIGURE_TUPLE_REPLAY_LOCK:
                if _FIGURE_TUPLE_REPLAYS.get(key) is previous and len(previous) == 3:
                    previous[2]['retained'].clear()
                    previous[2]['inventory'].clear()
                    _FIGURE_TUPLE_REPLAYS[key] = previous[:2]
            raise ValueError('Figure replay inputs or helper changed after validation')
        result = _decode_cached_figure_result(previous[1])
        record = next(iter(result.values()))[0]
        if ((edition is not None and record['wiki'] != edition) or
                (date is not None and record['date'] != date)):
            raise ValueError('Figure capture edition/date mismatch')
        return {role: (row[0], row[1]) for role, row in result.items()}
    # Older selected helpers keep their original full verification API. Do not
    # catch a TypeError from validation and silently execute it a second time.
    try:
        parameters = inspect.signature(helper.verify_tuple).parameters
    except (TypeError, ValueError):
        parameters = {}
    supports_parents = all(name in parameters and parameters[name].kind in
        (inspect.Parameter.KEYWORD_ONLY, inspect.Parameter.POSITIONAL_OR_KEYWORD)
        for name in ('retained_cache', 'inventory_cache'))
    proofs = None
    source = None
    if guard is not None and parent_paths:
        parent_key = tuple(sorted((role, str(Path(path).absolute())) for role, path in parent_paths.items()))
        parent_roots = {Path(path).parent for path in parent_paths.values()}
        if len(parent_roots) == 1:
            with _FIGURE_TUPLE_REPLAY_LOCK:
                source = _FIGURE_TUPLE_REPLAYS.get(parent_key)
            parent_guard = figure_tuple_guard(helper, parent_roots.pop(),
                authenticated=None if source is None else source[0])
            with _FIGURE_TUPLE_REPLAY_LOCK:
                if source is not None and _FIGURE_TUPLE_REPLAYS.get(parent_key) is source:
                    if parent_guard is None or parent_guard != source[0]:
                        raise ValueError('Figure parent inputs changed before pinning replay')
                    if supports_parents and len(source) == 3:
                        # The resolver publishes completed proof on the main
                        # thread; one build worker exclusively claims it here.
                        proofs = source[2]
                        _FIGURE_TUPLE_REPLAYS[parent_key] = source[:2]
                        proofs['owner'] = threading.current_thread()
                else:
                    source = None
    release_figure_parent_replays()
    if guard is not None and supports_parents and proofs is None:
        proofs = {'owner': threading.current_thread(), 'retained': {}, 'inventory': {}}
    retained = False
    try:
        kwargs = {} if proofs is None else {'retained_cache': proofs['retained'], 'inventory_cache': proofs['inventory']}
        result = _copied_materialized_figure(helper, paths, parent_paths, source, guard, deferred)
        if result is None:
            result = helper.verify_tuple(paths, edition, date, **kwargs)
        else:
            record = next(iter(result.values()))[0]
            if ((edition is not None and record['wiki'] != edition) or
                    (date is not None and record['date'] != date)):
                raise ValueError('Figure capture edition/date mismatch')
        if guard is not None and deferred:
            # The complete tuple validator authenticated the destination bytes.
            # Use its exact inventory only after the original stamps survive the
            # full sweep below. External authorities still have independent hashes.
            members = {str(path.relative_to(root)): str(path) for path in deferred}
            manifest, inventory = next(iter(result.values()))
            if set(inventory) != set(members):
                raise ValueError('Figure replay inventory differs from the capture readset')
            for name, path in members.items():
                stamp, _ = guard[1][path]
                size = stamp[1][6]
                digest = inventory[name]
                stored = (manifest.get('_raw_storage') if name == helper.ROLES['figure-sizing-raw']
                          else manifest.get('_packed_storage', {}).get(name))
                if stored:
                    if (stored['size'] != size or re.fullmatch('[0-9a-f]{64}', stored['sha256']) is None or
                            manifest['artifacts'].get(name, {}).get('sha256') != digest):
                        raise ValueError('Figure raw storage proof differs from the capture readset')
                    guard[1][path] = (stamp, dict(stored))
                    continue
                if (not isinstance(digest, str) or re.fullmatch('[0-9a-f]{64}', digest) is None or
                        (name not in (helper.MANIFEST, helper.COMPLETE) and
                         manifest['artifacts'].get(name) != {'bytes': size, 'sha256': digest})):
                    raise ValueError('Figure replay inventory differs from the captured bytes')
                guard[1][path] = (stamp, {'size': size, 'sha256': digest})
        after = figure_tuple_guard(helper, root, authenticated=guard)
        if guard != after:
            raise ValueError('Figure replay inputs changed during validation')
        if guard is not None:
            entry = (guard, _encode_cached_figure_result(result))
            if proofs is not None and parent_paths is None:
                entry += (proofs,)
            # A worker can claim the completed context immediately after its
            # publication; the original owner must not subsequently clear it.
            retained = len(entry) == 3
            with _FIGURE_TUPLE_REPLAY_LOCK:
                if len(_FIGURE_TUPLE_REPLAYS) >= 32:
                    _FIGURE_TUPLE_REPLAYS.clear()
                _FIGURE_TUPLE_REPLAYS[key] = entry
        return result
    finally:
        if proofs is not None and not retained:
            proofs['retained'].clear()
            proofs['inventory'].clear()



def _prepared_figure_selection(cfg):
    options=cfg.get('edition_options') or {}
    if len(options)!=1:return None
    edition,option=next(iter(options.items()))
    snapshots=option.get('auxiliary_snapshots') or {}
    paths={name:Path(value['path'] if isinstance(value,dict) else value)
           for name,value in snapshots.items() if name in FIGURE_SNAPSHOT_FILES}
    if set(paths)!=set(FIGURE_SNAPSHOT_FILES):return None
    roots={path.parent for path in paths.values()}
    if len(roots)!=1:return None
    provider=snapshots.get('file-metadata')
    if provider is not None:
        provider=Path(provider['path'] if isinstance(provider,dict) else provider)
        if provider.parent in roots:paths['file-metadata']=provider
    key=tuple(sorted((name,str(path.absolute())) for name,path in paths.items()))
    return edition,paths,key


def _prepared_figure_guard_digest(guard, version=2):
    # Commit to every field of the same complete guard, without copying its
    # large lexical/resolved path inventories into the generation a second time.
    digest=hashlib.sha256(f'wikidict.prepared-figure-guard.v{version}\0'.encode())
    encoder=json.JSONEncoder(default=os.fspath,sort_keys=True,separators=(',',':'),allow_nan=False)
    for part in encoder.iterencode(guard):digest.update(part.encode('utf-8'))
    return digest.hexdigest()


def _prepared_figure_json_equal(left, right, depth=0):
    # Python equality merges True/1, integer/float and signed zero. The wire
    # factors only the same JSON value types; unusual/deep values stay legacy.
    if depth > 64 or type(left) is not type(right):
        return False
    if left is None or type(left) in (str, bool, int):
        return left == right
    if type(left) is float:
        value = left.hex()
        return value not in ('nan', 'inf', '-inf') and value == right.hex()
    if type(left) is list:
        return len(left) == len(right) and all(_prepared_figure_json_equal(a, b, depth + 1)
                                               for a, b in zip(left, right))
    if type(left) is dict:
        return (all(type(key) is str for key in left) and all(type(key) is str for key in right) and
                set(left) == set(right) and all(_prepared_figure_json_equal(left[key], right[key], depth + 1)
                                               for key in left))
    return False


def _prepared_figure_shared_result_valid(result, paths):
    if (not isinstance(result, dict) or set(result) != {'manifest', 'inventory', 'output_sha256'} or
            not isinstance(result['manifest'], dict) or not isinstance(result['inventory'], dict) or
            not isinstance(result['output_sha256'], dict) or set(result['output_sha256']) != set(paths)):
        return False
    manifest, inventory, outputs = result['manifest'], result['inventory'], result['output_sha256']
    if ('output_sha256' in manifest or not isinstance(manifest.get('outputs'), dict) or
            not _prepared_figure_json_equal(manifest, manifest)):
        return False
    if any(not isinstance(role, str) or not isinstance(digest, str) or
           re.fullmatch('[0-9a-f]{64}', digest) is None or manifest['outputs'].get(role) != digest
           for role, digest in outputs.items()):
        return False
    return all(isinstance(name, str) and name and isinstance(digest, str) and
               re.fullmatch('[0-9a-f]{64}', digest) is not None for name, digest in inventory.items())


def _prepared_figure_verdict_wire(verdict):
    """Factor only equal completed result rows; unusual legacy shapes stay exact."""
    if (not isinstance(verdict, dict) or
            set(verdict) != {'version', 'source', 'python_tooling', 'edition', 'date', 'paths', 'guard_sha256', 'result'} or
            type(verdict['version']) is not int or verdict['version'] not in (2, 3) or
            not isinstance(verdict['paths'], dict) or not isinstance(verdict['result'], dict) or
            not verdict['result'] or set(verdict['result']) != set(verdict['paths'])):
        return verdict
    manifest, inventory, outputs = None, None, {}
    for role, row in verdict['result'].items():
        if (not isinstance(row, list) or len(row) != 2 or not isinstance(row[0], dict) or
                not isinstance(row[1], dict) or 'output_sha256' not in row[0]):
            return verdict
        common = dict(row[0])
        outputs[role] = common.pop('output_sha256')
        if manifest is None:
            manifest, inventory = common, row[1]
        elif (not _prepared_figure_json_equal(common, manifest) or
              not _prepared_figure_json_equal(row[1], inventory)):
            return verdict
    result = dict(manifest=manifest, inventory=inventory, output_sha256=outputs)
    if not _prepared_figure_shared_result_valid(result, verdict['paths']):
        return verdict
    return dict(verdict, result_encoding='shared-manifest-inventory-v1', result=result)


def _prepared_figure_verdict_result(verdict, paths):
    """Decode only after the caller authenticates the selected verdict envelope."""
    if 'result_encoding' not in verdict:
        return verdict['result']
    if verdict['result_encoding'] != 'shared-manifest-inventory-v1':
        return None
    result = verdict['result']
    if not _prepared_figure_shared_result_valid(result, paths):
        return None
    import copy
    expanded = {}
    for role in paths:
        manifest = copy.deepcopy(result['manifest'])
        manifest['output_sha256'] = result['output_sha256'][role]
        expanded[role] = [manifest, copy.deepcopy(result['inventory'])]
    return expanded


def prepared_figure_verdict(cfg):
    """Export only an actual successful replay from this child interpreter."""
    selected=_prepared_figure_selection(cfg)
    if selected is None:return None
    edition,paths,key=selected
    with _FIGURE_TUPLE_REPLAY_LOCK:
        prior=_FIGURE_TUPLE_REPLAYS.get(key)
    if prior is None or not isinstance(prior[1],(str,_SharedFigureRows)):return None
    import prepare_figure_metadata as helper
    guard=figure_tuple_guard(helper,next(iter(paths.values())).parent,authenticated=prior[0])
    if guard is None or guard!=prior[0]:return None
    result=_decode_cached_figure_result(prior[1])
    if (set(result)!=set(paths) or any(row[0].get('wiki')!=edition or row[0].get('date')!=cfg['date']
                                     for row in result.values())):return None
    version=3 if any('sha1' not in identity for _,identity in guard[1].values()) else 2
    return dict(version=version,source=cfg['source'],python_tooling=cfg.get('python_tooling'),
                edition=edition,date=cfg['date'],paths=dict(key),
                guard_sha256=_prepared_figure_guard_digest(guard,version),result=result)


def reuse_prepared_figure_verdict(cfg, verdict):
    """Parent-only: caller has authenticated the exact-source tracked child.

    This is not a public capture validator or a ready-marker policy. A supplied
    generation/dispatch alone never calls it. Missing/stale verdicts leave the
    ordinary validator authoritative, including its failures.
    """
    selected=_prepared_figure_selection(cfg)
    if selected is None or not isinstance(verdict,dict):return False
    edition,paths,key=selected
    fields={'version','source','python_tooling','edition','date','paths','guard_sha256','result'}
    if 'result_encoding' in verdict:fields.add('result_encoding')
    if (set(verdict)!=fields
            or type(verdict['version']) is not int or verdict['version'] not in (2,3) or verdict['source']!=cfg['source']
            or verdict['python_tooling']!=cfg.get('python_tooling')
            or verdict['edition']!=edition or verdict['date']!=cfg['date']
            or verdict['paths']!=dict(key)):
        return False
    if (type(verdict['guard_sha256']) is not str or
            re.fullmatch('[0-9a-f]{64}',verdict['guard_sha256']) is None):return False
    result=_prepared_figure_verdict_result(verdict,paths)
    if (not isinstance(result,dict) or set(result)!=set(paths)
            or any(not isinstance(row,list) or len(row)!=2 or not isinstance(row[0],dict)
                   or not isinstance(row[1],dict) or row[0].get('wiki')!=edition
                   or row[0].get('date')!=cfg['date'] for row in result.values())):
        return False
    # Authenticate every Python validator/import from the original source
    # inventory (or selected catalog), not a caller-supplied helper digest.
    inventory=prepared_metadata(cfg['source']['inventory'])
    if inventory.get('head')!=cfg['source']['head']:return False
    python={}
    for name,reference in inventory['files'].items():
        if _python_tool_source(name):
            if reference['path']!=str(PROJECT/name):return False
            python[name]=dict(sha256=reference['sha256'],mode=inventory['modes'][name])
    source=object.__new__(PreparedSourceGeneration)
    source.record=dict(python=python)
    if cfg.get('python_tooling') is not None:source.record['python_tooling']=cfg['python_tooling']
    source.require_python(force=True)
    import prepare_figure_metadata as helper
    # Deliberately no authenticated=child_guard: the parent hashes the complete
    # helper/SQL/raw/parent readset itself before transporting semantic success.
    root=next(iter(paths.values())).parent
    guard=figure_tuple_guard(helper,root)
    if guard is None:return False
    if verdict['version']==3:
        for path,(_,identity) in guard[1].items():
            if Path(path).is_relative_to(root):identity.pop('sha1')
    if _prepared_figure_guard_digest(guard,verdict['version'])!=verdict['guard_sha256']:return False
    source.require_python()
    if figure_tuple_guard(helper,next(iter(paths.values())).parent,authenticated=guard)!=guard:return False
    encoded=json.dumps(result,sort_keys=True,separators=(',',':'))
    with _FIGURE_TUPLE_REPLAY_LOCK:
        if len(_FIGURE_TUPLE_REPLAYS)>=32:_FIGURE_TUPLE_REPLAYS.clear()
        _FIGURE_TUPLE_REPLAYS[key]=(guard,encoded)
    return True


def capture_figure_files(args, transport=None, sleep=time.sleep, *, target_contract=None):
    """Finish capture and normal tuple replay inside one guarded proof lifetime."""
    import prepare_figure_metadata as helper
    completed = None
    selection = getattr(args, 'page_selection', None)
    if selection is not None:
        selection = Path(selection)
        selection_digest = helper.digest(helper.small(selection))

    def validate(root, *, retained_cache, inventory_cache):
        nonlocal completed
        paths = {role: root / name for role, name in helper.output_roles(root).items()}
        guard = figure_tuple_guard(helper, root)
        # Unknown readsets keep the ordinary independent replay. No result is
        # published unless every source identity is covered by the normal guard.
        kwargs = {} if guard is None else {'retained_cache': retained_cache,
                                          'inventory_cache': inventory_cache}
        if selection is not None:
            raw = helper.small(selection)
            if helper.digest(raw) != selection_digest:
                raise ValueError('Selected Figure source changed during capture')
            page = helper.decode(raw)
            fields = ('wiki', 'date', 'page_id', 'revision_id', 'title', 'source_sha256')
            if not isinstance(page, dict) or any(field not in page for field in fields):
                raise ValueError('Invalid selected Figure page identity')
            kwargs['selected_page'] = {field: page[field] for field in fields}
        result = helper.verify_tuple(paths, args.wiki, args.date, **kwargs)
        if guard is not None:
            if figure_tuple_guard(helper, root, authenticated=guard) != guard:
                raise ValueError('Figure capture inputs changed during tuple validation')
        # The general replay cache has no page identity in its key.
        if guard is not None and selection is None:
            key = tuple(sorted((role, str(Path(path).absolute())) for role, path in paths.items()))
            completed = (key, guard, _encode_cached_figure_result(result))

    options = {} if target_contract is None else {'target_contract': target_contract}
    manifest = helper.capture_files(args, transport=transport, sleep=sleep,
                                    _after_capture=validate, **options)
    # Capture rechecks ancestors and SQL after the callback, clears its caches,
    # and releases its lock before returning. Publish no earlier than that.
    if completed is not None:
        key, guard, result = completed
        if figure_tuple_guard(helper, Path(args.output), authenticated=guard) != guard:
            raise ValueError('Figure capture inputs changed before tuple publication')
        with _FIGURE_TUPLE_REPLAY_LOCK:
            if len(_FIGURE_TUPLE_REPLAYS) >= 32:
                _FIGURE_TUPLE_REPLAYS.clear()
            _FIGURE_TUPLE_REPLAYS[key] = (guard, result)
    return manifest



def require_figure_capture_helper():
    """Require the selected maintained API without granting capture validity."""
    import prepare_figure_metadata as figure
    if not callable(getattr(figure,'capture_member_paths',None)):
        raise ValueError('Selected Figure helper lacks capture_member_paths')
    return figure


def require_file_metadata_extension(original, selected, original_digest, selected_digest):
    """Both TSVs have already been replayed with unique, ordered titles."""
    before, after = hashlib.sha256(), hashlib.sha256()
    with original.open('rb') as base, selected.open('rb') as extension:
        expected = base.readline()
        if expected != b'# wikidict-file-metadata-v2\n':
            raise ValueError('Expected shared v2 file metadata')
        for line in extension:
            after.update(line)
            if line == expected:
                before.update(line)
                expected = base.readline()
        if expected or before.hexdigest() != original_digest or after.hexdigest() != selected_digest:
            raise ValueError('File metadata extension changed or omitted a shared Figure row')


def validated_figure_tuple(snapshots, edition=None, date=None, *, parent_snapshots=None):
    paths={name:Path(path) for name,path in (snapshots or {}).items() if name in FIGURE_SNAPSHOT_FILES}
    if not paths:return {}
    missing=set(FIGURE_SNAPSHOT_FILES)-set(paths)
    if missing:
        raise ValueError('Incomplete Figure input tuple; missing: '+', '.join(sorted(missing)))
    provider=(snapshots or {}).get('file-metadata')
    if provider is not None and Path(provider).parent in {path.parent for path in paths.values()}:
        paths['file-metadata']=Path(provider)
    prepare_figure_metadata=require_figure_capture_helper()
    parent_paths = None if parent_snapshots is None else {
        name: Path(parent_snapshots[name]) for name in paths if name in parent_snapshots}
    if provider is not None and 'file-metadata' not in paths and len({p.parent for p in paths.values()}) == 1:
        original = next(iter(paths.values())).with_name(prepare_figure_metadata.PROVIDER)
        if original.exists() or original.is_symlink():
            # Replay and retain the complete shared capture including its original
            # provider. Only the separately authenticated extension goes to Lua.
            shared = verified_figure_tuple(prepare_figure_metadata, {**paths, 'file-metadata': original}, edition, date)
            record, _ = shared['file-metadata']
            extension = validated_auxiliary_capture('file-metadata', provider, record['wiki'], record['date'])
            if (extension is None or extension[0]['schema'] != 'wikidict.file-metadata-capture.v2' or
                    extension[0]['namespace_registry_sha256'] != record['namespace_registry_sha256'] or
                    original.name in record.get('_packed_storage', {})):
                raise ValueError('Expected matching independent v2 file metadata capture and unpacked shared provider')
            require_file_metadata_extension(original, Path(provider), record['output_sha256'], extension[0]['output_sha256'])
            return {role: shared[role] for role in paths}
    return verified_figure_tuple(prepare_figure_metadata,paths,edition,date,parent_paths=parent_paths)


def preflight_selected_auxiliary_inputs(snapshots, *, captured_selection=None):
    """Reject absent selected inputs before replay; confer no validation proof."""
    figure_roots={Path(path).parent for name,path in (snapshots or {}).items()
                  if name in FIGURE_SNAPSHOT_FILES}
    if figure_roots:require_figure_capture_helper()
    for name,source in sorted((snapshots or {}).items()):
        if name not in AUXILIARY_SNAPSHOT_NAMES:
            raise ValueError(f'Unknown auxiliary snapshot: {name}')
        path=Path(source)
        if not path.resolve(strict=True).is_file():
            raise ValueError(f'Auxiliary snapshot is not a file: {path}')
        shared_figure=(name in FIGURE_SNAPSHOT_FILES or
                       (name=='file-metadata' and path.parent in figure_roots))
        captured_manifest=(captured_selection is not None and
                           name in ('namespace-registry','site-info','category-stats','category-tree'))
        # Reuse helper selection, including legacy manifest-optional contracts.
        # The shared Figure Provider needs no additional manifest parse here.
        if shared_figure or captured_manifest or auxiliary_capture_helper(name,path) is not None:
            manifest=path.with_name('figure-inputs.manifest.json' if shared_figure
                                    else auxiliary_manifest_filename(name,path))
            if not manifest.resolve(strict=True).is_file():
                raise ValueError(f'Auxiliary manifest is not a file: {manifest}')


def validated_language_message_pair(snapshots, edition=None, date=None):
    """Replay a complete co-located pair once within one validation boundary."""
    names=('interface-messages','language-fallbacks')
    if not all(name in (snapshots or {}) for name in names):return None
    paths={name:Path(snapshots[name]) for name in names}
    root=paths[names[0]].parent
    if any(path.parent!=root or path.name!=name+'.tsv' for name,path in paths.items()):return None
    helpers=[auxiliary_capture_helper(name,paths[name]) for name in names]
    helper=helpers[0]
    if (helper is None or helpers[1] is not helper or helper.__name__ not in
            ('prepare_language_messages','prepare_language_messages_v2','prepare_language_messages_union')):
        return None
    manifests={name:name+'.manifest.json' for name in names}
    raw={name:helper.evidence.small(root/filename,helper.MAX_MANIFEST)
         for name,filename in manifests.items()}
    records={name:helper.evidence.decode(body) for name,body in raw.items()}
    files=set(manifests.values())|{helper.COMPLETE}
    for name,record in records.items():
        if (not isinstance(record,dict) or
                (edition is not None and record.get('wiki')!=edition) or
                (date is not None and record.get('date')!=date)):
            raise ValueError('Auxiliary capture edition/date mismatch: '+name)
        inventory=record.get('artifacts')
        if not isinstance(inventory,dict):raise ValueError('Incomplete language/message capture inventory')
        files.update(inventory)
    if any(not isinstance(name,str) or Path(name).name!=name or name in ('.','..') for name in files):
        raise ValueError('Unsafe language/message capture inventory')
    def identity():
        return (_figure_replay_identity(root,directory=True),
                {name:_figure_replay_identity(root/name) for name in sorted(files)})
    initial=identity()
    verified=helper.verify(root)
    if verified!=records:raise ValueError('Language/message manifests changed during validation')
    marker_hashes={filename:hashlib.sha256(raw[name]).hexdigest()
                   for name,filename in manifests.items()}
    marker_hashes[helper.COMPLETE]=helper.evidence.digest(
        helper.evidence.small(root/helper.COMPLETE,helper.MAX_MANIFEST))
    captures={}
    for name,record in records.items():
        inventory={filename:row['sha256'] for filename,row in record['artifacts'].items()}
        inventory.update(marker_hashes)
        if name+'.tsv' not in inventory:raise ValueError('Incomplete language/message capture inventory')
        if any(not isinstance(value,str) or not re.fullmatch('[0-9a-f]{64}',value) for value in inventory.values()):
            raise ValueError('Unsafe language/message capture digest')
        captures[name]=(record,inventory)
    def unchanged():
        if identity()!=initial:raise ValueError('Language/message capture changed during auxiliary validation')
    unchanged()
    return captures,unchanged


def _namespace_header(lines):
    if next(lines, None) != '# wikidict-namespace-registry-v1':
        raise ValueError('Invalid namespace registry header')
    header = []
    for field in ('wiki', 'dump-date', 'content-language'):
        prefix = '# ' + field + '\t'
        line = next(lines, '')
        if not line.startswith(prefix) or not (value := line[len(prefix):]) or len(value.encode()) > 1024 or any(c in value for c in '\t\r\x00'):
            raise ValueError('Invalid namespace registry identity: ' + field)
        header.append(value)
    return header


def _namespace_identity_hash(path, edition, date):
    # Compare declarations from the same open bytes as the role fingerprint.
    with path.open('rb') as source:
        header = [source.readline(1100) for _ in range(4)]  # field limit 1024 plus directive
        wiki, generation, language = _namespace_header(iter(line.removesuffix(b'\n').decode() for line in header))
        if (edition is not None and wiki != edition) or (date is not None and generation != date):
            raise ValueError('Namespace registry identifies a different edition or date')
        digest = hashlib.sha256(b''.join(header))
        hashlib.file_digest(source, lambda: digest)
    return digest.hexdigest(), language


def _validated_auxiliary_state(snapshots, edition=None, date=None, *, captured_selection=None):
    preflight_selected_auxiliary_inputs(snapshots,captured_selection=captured_selection)
    hashes={};namespace_inputs={};captures={};message_pair=None
    namespace_language = writer_language = None
    figure_paths={name:Path(path) for name,path in (snapshots or {}).items() if name in FIGURE_SNAPSHOT_FILES}
    provider=(snapshots or {}).get('file-metadata')
    if provider is not None and Path(provider).parent in {path.parent for path in figure_paths.values()}:
        figure_paths['file-metadata']=Path(provider)
    def figure_output_identity(path):
        resolved=path.resolve(strict=True)
        info=path.lstat()
        if not stat.S_ISREG(info.st_mode):
            raise ValueError(f'Unsafe Figure output path: {path}')
        return (str(resolved),info.st_dev,info.st_ino,info.st_mode,info.st_size,
                info.st_mtime_ns,info.st_ctime_ns)
    figure_identities={name:figure_output_identity(path) for name,path in figure_paths.items()}
    figures={};observation_guard=None;observation_paths={}
    def observation_identity():
        root=Path(snapshots['figure-page-observations']).parent
        directory=_figure_replay_identity(root,directory=True)
        return (directory[0],directory[1][:3],
                {name:_figure_replay_identity(path) for name,path in observation_paths.items()})
    def validation_order():
        nonlocal figures,observation_guard,observation_paths
        # Finish observation validation first: an incompatible capture must not
        # incur Figure replay. The ordinary role body below still runs once.
        if 'figure-page-observations' in (snapshots or {}):
            path=Path(snapshots['figure-page-observations'])
            helper=auxiliary_capture_helper('figure-page-observations',path)
            observation_paths={name:path.with_name(name) for name in
                (helper.SNAPSHOT,helper.NAMESPACE,helper.DEFAULTS,helper.MANIFEST,helper.COMPLETE)}
            # Preserve the validator's original error if an input is unavailable
            # or unsafe. Only a successful complete capture can use these stamps.
            try:observation_guard=observation_identity()
            except (OSError,ValueError):observation_guard=None
            yield 'figure-page-observations',path
            if (observation_guard is None or
                    set(captures['figure-page-observations'][1])!=set(observation_paths)):
                raise ValueError('Observation capture changed during auxiliary validation')
        with build_phase(edition,date,'auxiliary_provider_verification',provider='figure-tuple'):
            figures=validated_figure_tuple(snapshots,edition,date)
        for name,source in sorted((snapshots or {}).items()):
            if name!='figure-page-observations':yield name,source
    for name, source in validation_order():
        with build_phase(edition,date,'auxiliary_provider_verification',provider=name):
            if name not in AUXILIARY_SNAPSHOT_NAMES:
                raise ValueError(f'Unknown auxiliary snapshot: {name}')
            path=Path(source)
            if name in ('interface-messages','language-fallbacks'):
                if message_pair is None:
                    message_pair=validated_language_message_pair(snapshots,edition,date) or False
                if message_pair:message_pair[1]()
            capture=(message_pair[0][name] if message_pair and name in message_pair[0] else
                     figures[name] if name in figures else validated_auxiliary_capture(name,path,edition,date))
            if captured_selection is not None and name!='language-registry':
                selected_capture,selected_sources,capture_root=captured_selection
                # Share only this freshly validated result with the adjacent source
                # binding check. Nothing escapes this call or skips later rechecks.
                _validate_captured_snapshot_context(name,path,selected_capture,
                    selected_sources,capture_root,capture)
            if capture is not None and (name in FIGURE_SNAPSHOT_FILES or name in ('stylesheet-imports','language-fallbacks','interface-messages','commons-data','language-names','date-numbering','site-info','site-statistics-format','category-statistics-format','wikibase-page-links','file-metadata','figure-page-observations','figure-missing-page-observations','figure-shard-observations','page-language','behavior-switches','image-options','parser-function-facts')):
                namespace_inputs[name]=capture[0]['namespace_registry_sha256']
            path=path.resolve(strict=True)
            if not path.is_file(): raise ValueError(f'Auxiliary snapshot is not a file: {path}')
            if name in figures:
                # The full tuple verifier just hashed this exact role and artifact.
                # Reuse its digest only within this unchanged-file validation call.
                if (Path(source)!=figure_paths[name] or
                        figure_output_identity(Path(source))!=figure_identities[name]):
                    raise ValueError('Figure output changed during auxiliary validation')
                sha=capture[0]['output_sha256']
                if (capture[0]['outputs'][name]!=sha or capture[1].get(path.name)!=sha):
                    raise ValueError('Figure output proof differs from selected role')
            elif (name in WIKIBASE_PROVIDER_ROLES and capture is not None and
                    path.name in capture[0].get('_wikibase_storage', {})):
                sha=capture[0]['output_sha256']
                if capture[1].get(path.name)!=sha:
                    raise ValueError('Packed Wikibase output proof differs from selected role')
            elif name in ('category-stats', 'category-tree') and (packed_stats := packed_category_member(path)):
                sha = packed_stats[0]['sha256']
            elif name == 'namespace-registry':
                sha, namespace_language = _namespace_identity_hash(path, edition, date)
            elif name == 'language-registry':
                raw = read_language_registry(path)
                writer_language = registry_content_language(raw, None)
                sha = hashlib.sha256(raw).hexdigest()
                del raw
            else:
                sha=sha256_file(path)
            manifest=path.with_name(auxiliary_manifest_filename(name,path))
            if capture is not None or manifest.is_file():
                record=capture[0] if capture is not None else read_small_json(manifest)
                if (not isinstance(record,dict) or
                        record.get('output_sha256',record.get('tsv_sha256'))!=sha or
                        ('tsv_sha256' in record and record['tsv_sha256']!=sha) or
                        (edition is not None and record.get('wiki')!=edition) or
                        (date is not None and record.get('date')!=date)):
                    raise ValueError(f'Auxiliary snapshot differs from provenance: {path}')
            if capture is not None:captures[name]=(capture[0],capture[1],manifest.name)
            hashes[name]=sha
    wikibase_inventories = {}
    for name in WIKIBASE_PROVIDER_ROLES & captures.keys():
        record, inventory, _ = captures[name]
        if namespace_language is not None and record['content_language'] != namespace_language:
            raise ValueError('Wikibase content language differs from selected namespace registry: '+name)
        wikibase_inventories[name] = inventory
    require_matching_wikibase_captures(wikibase_inventories)
    if writer_language is not None and namespace_language is not None and writer_language != namespace_language:
        raise ValueError('Selected language registry content language differs from namespace registry')
    if 'figure-page-observations' in captures:
        # Moving this role before Figure replay must not extend its proof across
        # a replaced or changed payload, manifest, marker, or capture directory.
        try:current_observation_guard=observation_identity()
        except (OSError,ValueError):current_observation_guard=None
        if current_observation_guard!=observation_guard:
            raise ValueError('Observation capture changed during auxiliary validation')
    for role in ('figure-page-observations','figure-missing-page-observations','figure-shard-observations'):
        if role not in captures:continue
        observations=captures[role][0]
        if ('namespace-registry' not in hashes or 'figure-siteinfo' not in hashes or
                observations['namespace_registry_sha256']!=hashes['namespace-registry'] or
                observations['artifacts'][role+'.figure-siteinfo.raw.json']['sha256']!=hashes['figure-siteinfo']):
            raise ValueError('Figure page observations use different selected namespace/defaults inputs')
    if 'parser-function-facts' in captures:
        facts=captures['parser-function-facts'][0]
        if ('site-info' not in hashes or 'namespace-registry' not in hashes or
                facts['site_info_sha256']!=hashes['site-info'] or
                facts['namespace_registry_sha256']!=hashes['namespace-registry']):
            raise ValueError('Parser-function facts use different selected namespace/site-info inputs')
    if 'site-statistics-format' in captures:
        formatting=captures['site-statistics-format'][0]
        if ('site-info' not in hashes or
                formatting['configuration']['site_info_sha256']!=hashes['site-info']):
            raise ValueError('Statistics formatting uses a different selected site-info snapshot')
    if 'category-statistics-format' in captures:
        formatting=captures['category-statistics-format'][0]['configuration']
        if ('site-info' not in hashes or 'category-stats' not in hashes or
                formatting['site_info_sha256']!=hashes['site-info'] or
                formatting['category_stats_sha256']!=hashes['category-stats']):
            raise ValueError('Category formatting uses different selected site-info/category statistics')
    if 'image-options' in captures:
        behavior=captures.get('behavior-switches')
        if behavior is None or captures['image-options'][0]['behavior_manifest_sha256']!=behavior[1]['behavior-switches.manifest.json']:
            raise ValueError('Image options use a different selected behavior capture')
    if 'namespace-registry' in hashes:
        for name,digest in namespace_inputs.items():
            if digest!=hashes['namespace-registry']:
                raise ValueError('Auxiliary capture uses a different namespace registry: '+name)
    if figures:
        manifests={captures[name][1]['figure-inputs.manifest.json'] for name in figures}
        if len(manifests)!=1:
            raise ValueError('Figure input roles belong to different source captures')
        if any(Path(snapshots[name])!=figure_paths[name] or
                figure_output_identity(figure_paths[name])!=figure_identities[name] for name in figures):
            raise ValueError('Figure output changed during auxiliary validation')
    if message_pair:message_pair[1]()
    return hashes,captures


def _project_auxiliary_capture_identities(captures):
    # Only project the inventories returned by the fresh validation immediately
    # above. No filesystem lookup, persistent cache, or caller-supplied authority.
    manifests={};artifacts={}
    for name,(_,inventory,manifest_name) in sorted(captures.items()):
        manifests[name]=inventory[manifest_name]
        artifacts[name]=auxiliary_artifact_digest(inventory)
    return manifests,artifacts



SOURCE_FIELDS=('wiki','date','name','url','size','sha1')

def selected_source(record, selected):
    if not isinstance(record,dict):raise ValueError('Invalid captured source identity')
    identity={key:record.get(key) for key in SOURCE_FIELDS}
    matches=[item for item in selected if item.get('name')==identity['name']]
    if len(matches)!=1 or {key:matches[0].get(key) for key in SOURCE_FIELDS}!=identity:
        raise ValueError('Captured source differs from selected dump inventory')
    return identity


def validate_capture_artifacts(root, record, required=()):
    artifacts=record.get('artifacts')
    if not isinstance(artifacts,dict) or any(name not in artifacts for name in required):raise ValueError('Missing capture artifact inventory')
    for name,digest in artifacts.items():
        if not isinstance(name,str) or Path(name).name!=name or name in ('.','..'):raise ValueError('Unsafe capture artifact name')
        path=root/name
        if not path.is_file() or not path.resolve().is_relative_to(root):
            raise ValueError('Missing or changed capture artifact: '+name)
        packed_stats = packed_category_member(path) if name in ('category-stats.tsv','category-tree.tsv') else None
        if (packed_stats[0]['sha256'] if packed_stats else sha256_file(path)) != digest:
            raise ValueError('Missing or changed capture artifact: '+name)


def _category_tree_siteinfo_matches(record, capture, capture_root):
    """Bind an explicitly selected element to its unchanged captured wrapper."""
    expected = capture['artifacts']['dump-siteinfo.xml']
    form = record.get('dump_siteinfo_form')
    if 'dump_siteinfo_form' not in record:
        return record.get('dump_siteinfo_sha256') == expected
    if (form != 'siteinfo-element-v1' or capture_root is None
            or record.get('source_xml') != capture.get('source_xml')):
        return False
    from xml.parsers import expat

    def stamp(info):
        return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid,
                info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns)

    def read_bound(path, limit):
        before = _figure_replay_identity(path)
        with path.open('rb') as stream:
            info = os.fstat(stream.fileno())
            if stamp(info) != before[2] or info.st_size > limit:
                raise ValueError('Changed or oversized captured header')
            raw = stream.read(limit + 1)
            if len(raw) != info.st_size or stamp(os.fstat(stream.fileno())) != stamp(info):
                raise ValueError('Captured header changed during reading')
        if _figure_replay_identity(path) != before:
            raise ValueError('Captured header path changed')
        return raw, before

    root = Path(capture_root)
    try:
        root_before = _figure_replay_identity(root, directory=True)
        parent_path, header_path = root/'capture.complete.json', root/'dump-siteinfo.xml'
        parent, parent_before = read_bound(parent_path, 2*1024*1024)
        if (hashlib.sha256(parent).hexdigest() != record.get('parent_capture_sha256')
                or json.loads(parent) != capture):
            return False
        raw, header_before = read_bound(header_path, 65536)
        if hashlib.sha256(raw).hexdigest() != expected:
            return False
        parser = expat.ParserCreate(namespace_separator='}')
        depth, root_name, spans = 0, None, []
        def refuse(*args):
            raise ValueError('Invalid captured siteinfo wrapper')
        def start(name, attributes):
            nonlocal depth, root_name
            if depth == 0:
                if name.rsplit('}', 1)[-1] != 'mediawiki':
                    refuse()
                root_name = name
            elif depth == 1:
                wanted = root_name[:-len('mediawiki')] + 'siteinfo'
                at = parser.CurrentByteIndex
                if name != wanted or attributes or spans or raw[at:at+10] != b'<siteinfo>':
                    refuse()
                spans.append([at])
            elif name.rsplit('}', 1)[-1] == 'siteinfo':
                refuse()
            depth += 1
        def end(name):
            nonlocal depth
            if depth == 2:
                at = parser.CurrentByteIndex
                if len(spans) != 1 or raw[at:at+11] != b'</siteinfo>':
                    refuse()
                spans[0].append(at+11)
            depth -= 1
        parser.StartElementHandler, parser.EndElementHandler = start, end
        parser.StartDoctypeDeclHandler = parser.EntityDeclHandler = refuse
        parser.ExternalEntityRefHandler = refuse
        parser.Parse(raw, True)
        if len(spans) != 1 or len(spans[0]) != 2:
            return False
        start, end = spans[0]
        return (hashlib.sha256(raw[start:end]).hexdigest() == record.get('dump_siteinfo_sha256')
                and _figure_replay_identity(root, directory=True) == root_before
                and _figure_replay_identity(parent_path) == parent_before
                and _figure_replay_identity(header_path) == header_before)
    except (OSError, ValueError, TypeError, expat.ExpatError):
        return False


def validate_captured_snapshot(name,path,capture,selected,capture_root=None):
    # Standalone validation always obtains fresh evidence; callers cannot supply
    # a cached proof. The resolver shares its result only inside its hash loop.
    needs_capture=(name in FIGURE_SNAPSHOT_FILES or name in ('stylesheet-imports','figure-page-observations','figure-missing-page-observations','figure-shard-observations','page-language','behavior-switches','image-options','wikibase-page-links','site-info','file-metadata','parser-function-facts') or
        (capture_root is not None and name in ('wikibase-entities','wikibase-entity-terms',
            'language-fallbacks','interface-messages','commons-data','language-names','date-numbering','file-metadata')))
    bound=validated_auxiliary_capture(name,path,capture.get('wiki'),capture.get('date')) if needs_capture else None
    return _validate_captured_snapshot_context(name,path,capture,selected,capture_root,bound)


def _validate_captured_snapshot_context(name,path,capture,selected,capture_root,bound):
    if name in ('figure-page-observations','figure-missing-page-observations','figure-shard-observations'):
        if bound is None:
            raise ValueError('Figure page observations require fresh capture verification')
        if capture_root is not None and bound[0]['namespace_registry_sha256']!=sha256_file(capture_root/'namespace-registry.tsv'):
            raise ValueError('Figure page observations use a different selected namespace registry')
        return
    if name=='page-language':
        if capture_root is not None and bound[0]['namespace_registry_sha256']!=sha256_file(capture_root/'namespace-registry.tsv'):
            raise ValueError('Page language namespace differs from selected capture')
        return
    if name=='parser-function-facts':
        if capture_root is not None and bound[0]['namespace_registry_sha256']!=sha256_file(capture_root/'namespace-registry.tsv'):
            raise ValueError('Parser-function facts use a different selected namespace registry')
        return
    if name in FIGURE_SNAPSHOT_FILES or (name=='file-metadata' and bound is not None and bound[0].get('schema')=='wikidict.figure-inputs.v1'):
        if capture_root is not None and bound[0]['namespace_registry_sha256']!=sha256_file(capture_root/'namespace-registry.tsv'):
            raise ValueError('Figure inputs use a different selected namespace registry')
        if bound[0].get('coverage',{}).get('kind')=='file-logical-axes':
            for source in bound[0]['source_dump_files']:selected_source(source,selected)
        return
    if name=='stylesheet-imports':
        if bound[0]['schema'] == 'wikidict.stylesheet-imports.custom-properties-absent-root.v1':
            source, = bound[0]['source_dump_files']
            selected_source(source, selected)
        if capture_root is not None and bound[0]['namespace_registry_sha256']!=sha256_file(capture_root/'namespace-registry.tsv'):
            raise ValueError('Stylesheet import namespace differs from selected capture')
        return
    if name in ('behavior-switches','image-options'):
        if capture_root is not None:
            if bound[0]['namespace_registry_sha256']!=sha256_file(capture_root/'namespace-registry.tsv'):
                raise ValueError(name+' uses a different selected namespace registry')
            for embedded,selected_name in (('behavior-source-namespace-siteinfo.raw.json','namespace-siteinfo.raw.json'),('behavior-source-namespace-capture.complete.json','capture.complete.json')):
                if bound[1][embedded]!=sha256_file(capture_root/selected_name):
                    raise ValueError(name+' uses a different namespace capture')
        return
    if name=='wikibase-page-links':
        record=bound[0]
        for source in record['source_dump_files']:selected_source(source,selected)
        if capture_root is not None and record['namespace_registry_sha256']!=sha256_file(capture_root/'namespace-registry.tsv'):
            raise ValueError('Page-link supplement namespace differs from selected capture')
        return
    if name=='site-info':
        if bound[0].get('schema')=='wikidict.site-info-capture.v2':
            if capture_root is not None and bound[0]['namespace_registry_sha256']!=sha256_file(capture_root/'namespace-registry.tsv'):
                raise ValueError('Site-info uses a different namespace capture')
            return
        if capture_root is not None and bound[1]['capture.complete.json']!=sha256_file(capture_root/'capture.complete.json'):
            raise ValueError('Siteinfo belongs to a different namespace capture')
    if capture_root is not None and name in ('wikibase-entities','wikibase-entity-terms','language-fallbacks','interface-messages','commons-data','language-names','date-numbering','file-metadata'):
        if bound is not None:
            _,inventory=bound
            inputs=(('wikibase-namespace-siteinfo.raw.json','namespace-siteinfo.raw.json'),
                    ('wikibase-namespace-capture.complete.json','capture.complete.json')) if name.startswith('wikibase-') else (
                    ('commons-namespace-registry.tsv','namespace-registry.tsv'),) if name=='commons-data' else (
                    ('base.language-autonyms.namespace-registry.tsv','namespace-registry.tsv'),) if name=='language-names' and bound[0].get('schema')=='wikidict.language-names-profile-union.v1' else (
                    ('language-autonyms.namespace-registry.tsv','namespace-registry.tsv'),) if name=='language-names' and bound[0].get('schema')=='wikidict.language-names-autonym-capture.v1' else (
                    ('language-names.namespace-registry.tsv','namespace-registry.tsv'),) if name=='language-names' else (
                    ('date-numbering.namespace-registry.tsv','namespace-registry.tsv'),) if name=='date-numbering' else (
                    ('file-metadata.namespace-registry.tsv','namespace-registry.tsv'),) if name=='file-metadata' else (
                    ('language-messages.namespace-registry.tsv','namespace-registry.tsv'),)
            for copied,original in inputs:
                if inventory.get(copied)!=sha256_file(capture_root/original):
                    raise ValueError('Auxiliary namespace source differs from selected capture: '+name)
        return
    if name not in ('namespace-registry','site-info','category-stats','category-tree'):
        return
    record=read_small_json(path.with_name(auxiliary_manifest_filename(name)))
    if name in ('namespace-registry','site-info'):
        if record.get('source_dump_files')!=[capture['source_xml']]:raise ValueError('Namespace source differs from capture')
        for key,artifact in [('raw_siteinfo_sha256','namespace-siteinfo.raw.json'),('dump_siteinfo_sha256','dump-siteinfo.xml')]:
            if record.get(key)!=capture['artifacts'][artifact]:raise ValueError('Namespace capture hash mismatch')
        if record.get('retrieved_utc')!=capture.get('retrieved_utc') or record.get('source_url')!=capture.get('siteinfo_source_url') or record.get('supplementary_api_scope')!=capture.get('siteinfo_temporal_scope'):raise ValueError('Namespace API observation mismatch')
    elif name=='category-stats':
        source=selected_source(dict(wiki=record.get('wiki'),date=record.get('date'),name=record.get('source'),url=record.get('source_url'),size=record.get('source_bytes'),sha1=record.get('source_sha1')),selected)
        if not source['name'].endswith('-category.sql.gz'):raise ValueError('Invalid category statistics source')
        if record.get('output')!=path.name or record.get('output_bytes')!=(packed_stats[0]['bytes'] if (packed_stats := packed_category_member(path)) else path.stat().st_size):raise ValueError('Category statistics output mismatch')
    elif name=='category-tree':
        sources=record.get('sources',{})
        if set(sources)!=set(('page','linktarget','categorylinks')):raise ValueError('Invalid category tree source inventory')
        for kind,source in sources.items():
            source=selected_source(source,selected)
            if not source['name'].endswith('-'+kind+'.sql.gz'):raise ValueError('Invalid category tree source table')
        if not _category_tree_siteinfo_matches(record,capture,capture_root) or record.get('output_bytes')!=(packed_tree[0]['bytes'] if (packed_tree := packed_category_member(path)) else path.stat().st_size):raise ValueError('Category tree capture mismatch')


def discover_auxiliary_generation(root,directory,names,edition,date):
    generation=root/directory
    if not (generation.exists() or generation.is_symlink()):return {}
    if generation.is_symlink() or not generation.is_dir():
        raise ValueError('Unsafe auxiliary capture generation: '+str(generation))
    snapshots={name:generation/(auxiliary_snapshot_filename(name)) for name in names}
    # The first name always requires a strict capture helper. It validates the
    # whole pair before either output can replace a legacy flat snapshot.
    helper=auxiliary_capture_helper(names[0],snapshots[names[0]])
    if directory=='site-info' and helper.__name__!='prepare_site_info':
        raise ValueError('Preferred site-info requires its versioned capture profile')
    if directory=='language-names-autonyms-v1' and helper.__name__ not in ('prepare_language_names_autonyms','prepare_language_names_union'):
        raise ValueError('Preferred autonym names require their versioned capture profile')
    if directory=='language-messages-loop-v1':
        import prepare_language_messages_v2 as messages
        import prepare_language_messages_union as message_union
        if helper not in (messages,message_union):
            raise ValueError('Preferred loop messages require the current v2 capture profile')
    if directory=='figure-inputs':
        provider=generation/'file-metadata.tsv'
        if provider.exists() or provider.is_symlink():snapshots['file-metadata']=provider
        validated_figure_tuple(snapshots,edition,date)
        return snapshots
    for path in snapshots.values():
        record=helper.validate_snapshot(path,edition,date)
        if directory=='language-messages-loop-v1':
            if helper is message_union:
                message_union.require_preferred_loop(record)
                continue
            messages.require_preferred_loop(record)
    return snapshots


def resolve_figure_snapshot_options(root, manifest, selected, downloads, namespace, overrides, *, metadata_network='offline', figure_reuse_batches=()):
    """Reuse one shared capture; acquisition requires explicit network policy."""
    if metadata_network not in ('offline', 'allow'):
        raise ValueError('Invalid metadata network policy')
    figure_reuse_batches = tuple(figure_reuse_batches)
    if any(not isinstance(path, Path) for path in figure_reuse_batches) or len(set(figure_reuse_batches)) != len(figure_reuse_batches):
        raise ValueError('Invalid or duplicate Figure reuse batch paths')
    explicit = set(overrides or {}) & set(FIGURE_SNAPSHOT_FILES)
    if explicit:
        if figure_reuse_batches:
            raise ValueError('Explicit Figure inputs conflict with reuse batch records')
        if explicit != set(FIGURE_SNAPSHOT_FILES):
            raise ValueError('Incomplete explicit Figure input tuple')
        return {}
    edition, date = selected[0]['wiki'], selected[0]['date']
    generation = root/'figure-inputs'
    if generation.is_symlink() or (generation.exists() and not generation.is_dir()):
        raise ValueError('Unsafe Figure capture generation')
    if metadata_network == 'offline' and not figure_reuse_batches:
        return discover_auxiliary_generation(root, 'figure-inputs', tuple(FIGURE_SNAPSHOT_FILES), edition, date)
    if 'file-metadata' in (overrides or {}):
        raise ValueError('Explicit Provider input requires an explicit complete Figure tuple')
    import prepare_figure_metadata as figures
    # A published but invalid capture is an error, never a reason for HTTP.
    if not figure_reuse_batches and ((generation/figures.COMPLETE).exists() or (generation/figures.COMPLETE).is_symlink()):
        return discover_auxiliary_generation(root, 'figure-inputs', tuple(FIGURE_SNAPSHOT_FILES), edition, date)
    with acquire_build_resource_lock(root/'.figure-inputs.lock'):
        if not figure_reuse_batches and ((generation/figures.COMPLETE).exists() or (generation/figures.COMPLETE).is_symlink()):
            return discover_auxiliary_generation(root, 'figure-inputs', tuple(FIGURE_SNAPSHOT_FILES), edition, date)
        reuse = {'reuse_batches': figure_reuse_batches} if figure_reuse_batches else {}
        paths = figures.prepare_for_build(root, manifest, selected, downloads, namespace, network=metadata_network == 'allow', **reuse)
        expected = dict(FIGURE_SNAPSHOT_FILES, **{'file-metadata': 'file-metadata.tsv'})
        if set(paths) != set(expected) or any(Path(paths[name]) != generation/filename for name,filename in expected.items()):
            raise ValueError('Prepared Figure paths differ from the normal shared capture')
        # The normal resolver below validates this whole tuple before binding it.
        return {name:Path(path) for name,path in paths.items()}


def exact_snapshot_capture_members(root, workspace, selection, journal):
    """Find ordinary capture-root references while leaving archived sibling packages alone."""
    import io

    sealed_gzip = {}
    for row in journal:
        stored = workspace / row['path']
        logical = workspace / row['original']
        if logical.parent == root and stored == logical.with_name(logical.name + '.gz'):
            if sealed_gzip.setdefault(logical.name, row) != row:
                raise ValueError(f'Conflicting stored capture references: {logical}')

    declared = {'interwiki-map.tsv' if role == 'interwiki-snapshot' else auxiliary_snapshot_filename(role)
                for role, row in selection.items() if (workspace / row['path']).parent == root}

    def available(name):
        logical = root / name
        return os.path.lexists(logical) or name in sealed_gzip or name in declared

    def metadata(name, limit=64 * 1024 * 1024):
        path = root / name
        if name not in sealed_gzip:
            if path.is_symlink():
                raise ValueError(f'Unsafe snapshot capture reference: {path}')
            return read_small_json(path, limit)
        row = sealed_gzip[name]
        archive = path.with_name(path.name + '.gz')
        length = row['raw_bytes']
        if (type(length) is not int or not 0 <= length <= limit or
                archive.is_symlink() or not archive.is_file()):
            raise ValueError(f'Invalid stored snapshot capture reference: {archive}')
        output = io.BytesIO()
        copy_decoded_snapshot(archive, output, length, row['raw_sha256'])
        return json.loads(output.getvalue())

    pending = {'capture.complete.json'}
    pending.update(name for name in ('auxiliary-basic.complete.json','auxiliary-all.complete.json',
        'interwiki-map.tsv','interwiki-map.raw.json','interwiki-map.provenance.json') if available(name))
    for role in AUXILIARY_SNAPSHOT_NAMES:
        override = selection.get(role)
        if override and (workspace / override['path']).parent != root:
            continue
        logical = root / auxiliary_snapshot_filename(role)
        sidecar = auxiliary_manifest_filename(role, logical)
        if role == 'site-info' and available('site-info.manifest.json'):
            sidecar = 'site-info.manifest.json'
        for name in (logical.name, sidecar):
            if available(name):
                pending.add(name)
        if role == 'page-language':
            pending.update(name for name in ('page-language.raw.json','page-language.html') if available(name))
    if pending & {'behavior-switches.tsv', 'image-options.tsv'}:
        from prepare_magic_words import capture_profile
        behavior_manifest = 'behavior-source-magic-words.manifest.json'
        _, sources = capture_profile(metadata(behavior_manifest, 1024 * 1024))
        pending.update({'behavior-switches.tsv','behavior-switches.manifest.json',behavior_manifest,
                        'behavior-source-namespace-registry.tsv','behavior-source-namespace-registry.manifest.json'})
        pending.update('behavior-source-'+name for name in sources)

    result = set()
    while pending:
        name = pending.pop()
        if not isinstance(name,str) or name in ('','.','..') or Path(name).name != name:
            raise ValueError(f'Unsafe snapshot capture reference: {name}')
        if name in result:
            continue
        if not available(name):
            raise ValueError(f'Missing snapshot capture reference: {root / name}')
        result.add(name)
        if name.startswith('behavior-source-'):
            continue  # The embedded source uses its unprefixed original names.
        if name.endswith(('.manifest.json','.complete.json')):
            record = metadata(name)
            if not isinstance(record, dict) or not isinstance(record.get('artifacts', {}), dict):
                raise ValueError(f'Invalid snapshot capture reference: {root / name}')
            pending.update(record.get('artifacts', {}))
    return result


def require_packed_category_size(name, size):
    # The historical format evidence has its own nonempty domain and 64 MiB bound.
    # Direct category payloads can represent an empty map.
    bounds = {'category-stats.tsv': (0, 8 * 1024**3),
              'category-tree.tsv': (0, 2**32-1),
              'original-category-stats.tsv': (1, 64 * 1024**2)}
    minimum, maximum = bounds[name]
    if type(size) is not int or not minimum <= size <= maximum:
        raise ValueError('Invalid packed category member size')


def packed_category_member(path, expected=None):
    """Return both measured identities only for a complete bounded category gzip."""
    path = Path(path)
    with path.open('rb') as source:
        if source.read(2) != b'\x1f\x8b':
            return None
    stamp = _figure_replay_identity(path)
    if path.name in ('category-stats.tsv', 'category-tree.tsv'):
        manifest = read_small_json(path.with_suffix('.manifest.json'))
        if path.name == 'category-stats.tsv' and manifest.get('output') != path.name:
            raise ValueError('Category statistics output name differs')
        logical = dict(bytes=manifest.get('output_bytes'), sha256=manifest.get('output_sha256'))
    elif path.name == 'original-category-stats.tsv' and expected is not None:
        logical = expected
    else:
        raise ValueError('Unbound packed category member')
    if expected is not None and expected != logical:
        raise ValueError('Packed category member differs from selected identity')
    require_packed_category_size(path.name, logical['bytes'])
    stored_size, stored_digest = _measure_packed_category(path, stamp, logical['bytes'], logical['sha256'])
    if _figure_replay_identity(path) != stamp:
        raise ValueError('Packed category member changed after verification')
    return logical, dict(codec='gzip', bytes=stored_size, sha256=stored_digest)


@lru_cache(maxsize=16)
def _measure_packed_category(path, stamp, size, digest):
    # This process-local proof identifies the exact regular object and its expected
    # logical bytes. Validate the stamps again even on a caller-side cache hit.
    if _figure_replay_identity(path) != stamp:
        raise ValueError('Packed category member changed before verification')
    copy_decoded_snapshot(path, None, size, digest, 'gzip')
    stored = path.stat().st_size, sha256_file(path)
    if _figure_replay_identity(path) != stamp:
        raise ValueError('Packed category member changed during verification')
    return stored



def materialize_snapshot_selection(workspace, view, selection, capture_root, journal=(), *,
                                   figure_raw_storage=None, exact_capture=False, packed_categories=False):
    """Create a private package view before ordinary edition resolution and validation."""
    workspace = workspace.resolve(strict=True)

    def source_path(name):
        path = workspace / name
        if '..' in path.parts or not path.is_relative_to(workspace) or path.resolve() != path:
            raise ValueError(f'Unsafe snapshot storage path: {path}')
        return path

    def destination(logical):
        return view / logical.relative_to(workspace)

    providers = {}
    stored_names = {}

    def declare(source, logical, codec, size, digest):
        if type(size) is not int or size < 0 or not isinstance(digest, str) or not re.fullmatch('[0-9a-f]{64}', digest):
            raise ValueError(f'Invalid snapshot identity: {logical}')
        provider = (source, codec, size, digest)
        if providers.setdefault(logical, provider) != provider or stored_names.setdefault(source, logical) != logical:
            raise ValueError(f'Conflicting snapshot providers: {logical}')

    capture = source_path(capture_root) if capture_root else None
    if capture and not (capture / 'capture.complete.json').is_file():
        raise ValueError(f'Missing selected capture root: {capture}')
    directories = {capture} if capture else set()
    files = set()
    roles = {}
    if not isinstance(selection, dict):
        raise ValueError('Invalid stored snapshot selection')
    for role, record in selection.items():
        if not isinstance(record, dict):
            raise ValueError(f'Invalid stored snapshot role: {role}')
        if role != 'interwiki-snapshot' and role not in AUXILIARY_SNAPSHOT_NAMES:
            raise ValueError(f'Unknown snapshot role: {role}')
        source = source_path(record['path'])
        if not source.is_file():
            raise ValueError(f'Missing selected snapshot: {source}')
        codec = record.get('codec', 'identity')
        if codec not in ('identity', 'gzip', 'zstd'):
            raise ValueError(f'Unknown snapshot codec: {codec}')
        logical = source if codec == 'identity' else source.with_name(
            'interwiki-map.tsv' if role == 'interwiki-snapshot' else auxiliary_snapshot_filename(role))
        declare(source, logical, codec, record['bytes'], record['sha256'])
        roles[role] = destination(logical)
        files.add(source)
        if role != 'language-registry':
            directories.add(source.parent)

    required_capture = set()
    if exact_capture and capture:
        journal = tuple(journal)
        required_capture = {capture / name for name in exact_snapshot_capture_members(capture, workspace, selection, journal)}

    def fail_walk(error):
        raise error

    for directory in directories:
        if view.is_relative_to(directory):
            raise ValueError('Snapshot package contains its staging directory')
        if (directory / 'capture.complete.json').is_file() and directory != capture:
            raise ValueError(f'Edition capture root must be explicitly selected: {directory}')
        for folder, children, names in os.walk(directory, onerror=fail_walk):
            folder = Path(folder)
            if folder == capture:
                children.clear()  # The selected roles identify the nested packages used for this build.
            elif any((folder / child).is_symlink() for child in children):
                raise ValueError(f'Unsafe snapshot package directory: {folder}')
            for name in names:
                source = folder / name
                if folder == capture and exact_capture and source not in required_capture and not (
                        name.endswith('.gz') and source.with_name(name[:-3]) in required_capture):
                    continue
                if source.is_symlink() or not source.is_file():
                    raise ValueError(f'Unsafe snapshot package member: {source}')
                files.add(source)
    for row in journal:
        source = workspace / row['path']
        if source not in files:
            continue
        logical = source_path(row['original'])
        if source != logical.with_name(logical.name + '.gz'):
            raise ValueError(f'Invalid compressed package member: {source}')
        declare(source, logical, 'gzip', row['raw_bytes'], row['raw_sha256'])
    for manifest in files:
        if not manifest.name.endswith('.manifest.json'):
            continue
        record = read_small_json(manifest, 64 * 1024 * 1024)
        if not isinstance(record, dict) or not isinstance(record.get('artifacts', {}), dict):
            raise ValueError(f'Invalid stored package manifest: {manifest}')
        artifacts = record.get('artifacts', {})
        for name, row in artifacts.items():
            logical = manifest.parent / name
            if Path(name).name != name or not isinstance(row, dict):
                continue
            archive = logical.with_name(name + '.gz')
            size = row.get('bytes', row.get('size'))
            if archive in files and type(size) is int and 'sha256' in row:
                declare(archive, logical, 'gzip', size, row['sha256'])

    # Decide every logical name before touching the view. A raw sibling left by
    # a previous run must never take precedence over a selected encoded source.
    for source in files - stored_names.keys():
        providers.setdefault(source, (source, 'identity', None, None))
    if missing := sorted(required_capture - providers.keys()):
        raise ValueError(f'Missing stored snapshot capture reference: {missing[0]}')
    figure_raw = auxiliary_snapshot_filename('figure-sizing-raw')
    figure_packable = {figure_raw, auxiliary_snapshot_filename('figure-sizing'),
                       auxiliary_snapshot_filename('file-metadata')}
    wikibase_packable = {}
    if figure_raw_storage is not None and WIKIBASE_PROVIDER_ROLES <= roles.keys():
        entity_roots = {workspace / Path(selection[role]['path']).parent for role in WIKIBASE_PROVIDER_ROLES}
        if len(entity_roots) == 1:
            entity_root = entity_roots.pop()
            import prepare_wikibase_entities as wikibase
            values = [wikibase.parse_json(wikibase.regular(
                source_path(entity_root / (role + '.manifest.json')), wikibase.MAX_PROOF_BYTES))
                for role in sorted(WIKIBASE_PROVIDER_ROLES)]
            first, second = values
            if (isinstance(first, dict) and isinstance(second, dict) and
                    first.get('schema') == second.get('schema') == 'wikidict-wikibase-capture-v1' and
                    isinstance(first.get('artifacts'),dict) and first['artifacts']==second.get('artifacts')):
                outputs = {role + '.tsv' for role in WIKIBASE_PROVIDER_ROLES}
                for record in values:
                    name = record['name'] + '.tsv'
                    logical = entity_root / name
                    if logical in providers and providers[logical][1] == 'gzip':
                        if providers[logical][2:] != (record['output_bytes'], record['output_sha256']):
                            raise ValueError(f'Stored Wikibase role identity differs from capture: {logical}')
                for name, digest in first['artifacts'].items():
                    if isinstance(name,str) and Path(name).name == name and name.startswith('wikibase-'):
                        logical = entity_root / name
                        if logical in providers and providers[logical][1] == 'gzip':
                            if providers[logical][3] != digest:
                                raise ValueError(f'Stored Wikibase identity differs from capture: {logical}')
                            wikibase_packable[logical] = name in outputs
    delayed = []
    for logical, provider in providers.items():
        source, codec, size, digest = provider
        if packed_categories and codec == 'gzip' and (
                destination(logical) in (roles.get('category-stats'), roles.get('category-tree')) or
                (roles.get('category-statistics-format') == destination(logical.with_name('category-statistics-format.json'))
                 and logical.name == 'original-category-stats.tsv')):
            target = destination(logical)
            target.parent.mkdir(parents=True, exist_ok=True)
            require_packed_category_size(logical.name, size)
            with source.open('rb') as stream:
                if stream.read(2) != b'\x1f\x8b':
                    raise ValueError('Stored category statistics member is not gzip')
            os.link(source, target)
            _measure_packed_category(target, _figure_replay_identity(target), size, digest)
            continue
        if figure_raw_storage is not None and codec == 'gzip' and logical.name in figure_packable:
            delayed.append((logical, provider))
            continue
        target = destination(logical)
        target.parent.mkdir(parents=True, exist_ok=True)
        if logical in wikibase_packable:
            physical = target if wikibase_packable[logical] else target.with_name(target.name + '.gz')
            os.link(source, physical)
            stamp = _figure_replay_identity(physical)
            with physical.open('rb') as held:
                if held.read(2) != b'\x1f\x8b':
                    raise ValueError(f'Stored Wikibase capture artifact is not gzip: {logical}')
            if _figure_replay_identity(physical) != stamp:
                raise ValueError(f'Stored Wikibase capture artifact changed: {logical}')
            figure_raw_storage.setdefault('wikibase', {})[logical.name] = (physical,stamp,size,digest)
        elif codec == 'identity':
            os.link(source, target)
            if size is not None and (target.stat().st_size != size or sha256_file(target) != digest):
                raise ValueError(f'Selected snapshot differs: {source}')
        else:
            with target.open('xb') as output:
                copy_decoded_snapshot(source, output, size, digest, codec)
    for logical, (source, codec, size, digest) in delayed:
        target = destination(logical)
        root = target.parent
        manifest = root / 'figure-inputs.manifest.json'
        plan = root / 'figure-capture-plan.json'
        if manifest.is_file() and plan.is_file() and (root / 'figure-inputs.complete.json').is_file():
            import prepare_figure_metadata as figure
            declaration = figure.decode(figure.small(manifest))
            if declaration.get('capture_format') == figure.FILES_STREAM_SCHEMA:
                plan_record = figure.inventory_document(plan)
                mode = plan_record.get('metadata_mode', 'full')
                ordinary = mode == 'full' and not any(plan_record.get(key) for key in (
                    'closed_prefixes', 'complete_captures', 'metadata_light_titles', 'retained', 'observed'))
                materialized = mode == figure.MATERIALIZED_HTTP_MODE and not any(plan_record.get(key) for key in (
                    'closed_prefixes', 'complete_captures', 'metadata_light_titles', 'retained'))
                if materialized or (ordinary and logical.name == figure_raw):
                    if declaration.get('artifacts', {}).get(logical.name) != {'bytes': size, 'sha256': digest}:
                        raise ValueError('Stored Figure role identity differs from complete capture manifest')
                    selected = figure_raw_storage if logical.name == figure_raw else figure_raw_storage.setdefault('packed', {})
                    if ('path' if logical.name == figure_raw else logical.name) in selected:
                        raise ValueError('Multiple compressed Figure role selections')
                    # The normal replay authenticates both byte identities.
                    os.link(source, target)
                    stamp = _figure_replay_identity(target)
                    with target.open('rb') as selected_archive:
                        if selected_archive.read(2) != b'\x1f\x8b':
                            raise ValueError('Stored Figure raw member is not gzip')
                    if _figure_replay_identity(target) != stamp:
                        raise ValueError('Stored Figure raw member changed at selection')
                    if logical.name == figure_raw:
                        selected.update(path=target, stamp=stamp)
                    else:
                        selected[logical.name] = (target, stamp)
                    continue
        with target.open('xb') as output:
            copy_decoded_snapshot(source, output, size, digest, codec)
    return roles, destination(capture) if capture else None


def resolve_language_message_snapshot_options(root, edition, date, namespace, snapshots, overrides, *,
                                              metadata_network='offline', api_sources=None):
    """Provision one complete current pair before building, never after a key failure."""
    names=('interface-messages','language-fallbacks')
    if metadata_network not in ('offline','allow'):
        raise ValueError('Invalid metadata network policy')
    # Explicit selections retain their exact scope and the normal validation
    # below. Do not replace one half of a caller-selected pair with fresh HTTP.
    if set(names) & set(overrides or {}):return {}
    generation=Path(root)/'language-messages-complete-v1'
    present=generation.exists() or generation.is_symlink()
    import prepare_language_messages_v2 as messages
    namespace=Path(namespace)
    def identity():
        namespace_raw=messages.evidence.small(namespace)
        return (messages.namespace_identity(namespace_raw,edition,date),
                hashlib.sha256(namespace_raw).hexdigest())
    def verified(folder):
        language,namespace_sha=identity()
        records=messages.verify_complete(folder)
        record=records['interface-messages']
        if (record['wiki']!=edition or record['date']!=date or record['content_language']!=language
                or record['namespace_registry_sha256']!=namespace_sha
                or not {'en',language}<=set(record['languages'])):
            raise ValueError('Complete message pair differs from selected edition/namespace/languages')
        needed={(code,messages.normalize_key(key)) for code in {'en',language}
                for key in messages.planned_capture_messages(['show','hide'], wiki=edition)}
        # Enumeration can omit a key. An explicit missing row is usable; an
        # unobserved lookup is not. The complete verifier authenticates all rows.
        raw=messages.evidence.small(folder/'interface-messages.tsv',messages.COMPLETE_TSV_BYTES)
        for line in raw.decode('utf-8').splitlines():
            if line.startswith('#'):continue
            fields=line.split('\t',3)
            if len(fields)>=3:needed.discard((fields[0],fields[1]))
        if needed:
            raise ValueError('Complete message pair lacks required observations: '+
                             ', '.join(code+'/'+key for code,key in sorted(needed)))
        return {name:folder/(name+'.tsv') for name in names}
    # A present generation must validate; a corrupt/partial one is never an
    # excuse for a new capture or a silent fallback to an older limited pair.
    if present:return verified(generation)
    if all(name in snapshots for name in names):
        paths=[Path(snapshots[name]) for name in names]
        if paths[0].parent==paths[1].parent and all(path.name==name+'.tsv' for name,path in zip(names,paths)):
            sidecar=paths[0].with_name('interface-messages.manifest.json')
            if sidecar.is_file() and read_small_json(sidecar,messages.MAX_MANIFEST).get('schema')==messages.COMPLETE_SCHEMA:
                return verified(paths[0].parent)
    if metadata_network=='offline':return {}
    language,_=identity()
    # The complete collector binds the current API revision to two reviewed
    # primary-source files. Never bypass that contract or invent a dump date.
    if api_sources is None:
        raise ValueError('Online complete message provisioning requires --language-message-api-sources '
                         '(reviewed API sources), or explicit interface-message/fallback snapshots')
    messages.complete_source_contract(Path(api_sources))  # before creating a generation
    with acquire_build_resource_lock(Path(root)/'.language-messages.lock'):
        if generation.exists() or generation.is_symlink():return verified(generation)
        args=argparse.Namespace(wiki=edition,date=date,namespace_registry=namespace,output=generation,
            languages=sorted({'en',language}),messages=messages.planned_capture_messages(['show','hide'], wiki=edition),
            complete_messages=True,api_sources=Path(api_sources),delay=1.0,wall_seconds=600)
        messages.capture_complete(args)
        return verified(generation)


def resolve_edition_snapshot_options(manifest, groups, downloads, overrides=None, *, workspace=None, metadata_network='offline', figure_reuse_batches=(), language_message_api_sources=None, exact_snapshot_selection=False, _figure_raw_storage=None, _staged_capture=None, input_failures=None):
    """Resolve each edition independently; never reuse another edition's captures."""
    workspace=PROJECT if workspace is None else workspace
    if metadata_network not in ('offline', 'allow'):
        raise ValueError('Invalid metadata network policy')
    capture_roots=manifest.get('auxiliary_capture_roots',{})
    if not isinstance(capture_roots,dict):raise ValueError('Invalid auxiliary capture roots')
    derived_paths=derived_registry_paths(manifest,downloads)
    records=manifest.get('language_registries',[])
    if not isinstance(records,list):raise ValueError('Invalid language registry inventory')
    languages={}
    for record in records:
        if not isinstance(record,dict):raise ValueError('Invalid language registry record')
        key=(record.get('wiki'),record.get('date'))
        if key in languages:raise ValueError('Duplicate language registry identity')
        languages[key]=record
    result={}
    def discover(root, directory, names, edition, date):
        # A complete explicit selection supersedes discovery, not validation.
        # Paired generations still validate together if either member is needed.
        if all(name in (overrides or {}) for name in names):
            return {}
        return discover_auxiliary_generation(root, directory, names, edition, date)
    def resolve_one(edition, date):
        with build_phase(edition,date,'selected_snapshot_resolution',scope='pre_edition'):
            snapshots={}
            captured=(_staged_capture[1] if _staged_capture is not None and _staged_capture[0]==edition
                      else capture_roots.get(edition))
            if captured is not None:
                if not isinstance(captured,str) or Path(captured).is_absolute() or '..' in Path(captured).parts:raise ValueError('Unsafe auxiliary capture root')
                root=(workspace/captured).resolve(strict=True)
                record=read_small_json(root/'capture.complete.json',2*1024*1024)
                if record.get('wiki')!=edition or record.get('date')!=date:raise ValueError('Auxiliary capture edition/date mismatch')
                if not root.is_relative_to(workspace.resolve()):raise ValueError('Capture root escapes project')
                selected=groups[(edition,date)]
                if len({item['name'] for item in selected})!=len(selected):raise ValueError('Duplicate selected source')
                source=selected_source(record.get('source_xml'),selected)
                if '-pages-meta-current' not in source['name']:raise ValueError('Capture lacks full-namespace XML')
                if record.get('namespace_mismatches')!=[]:raise ValueError('Capture namespace mismatch')
                for source in record.get('page_table_files',[]):selected_source(source,selected)
                validate_capture_artifacts(root,record,('dump-siteinfo.xml','namespace-siteinfo.raw.json','pagetable-dumpstatus.raw.json'))
                capture=record
                for marker in ('auxiliary-basic.complete.json','auxiliary-all.complete.json'):
                    if (root/marker).exists():validate_capture_artifacts(root,read_small_json(root/marker))
                preferred=discover(root,'wikibase-entities',
                    ('wikibase-entities','wikibase-entity-terms'),edition,date)
                message_snapshots=discover(root,'language-messages-complete-v1',
                    ('language-fallbacks','interface-messages'),edition,date)
                if not message_snapshots:
                    message_snapshots=discover(root,'language-messages-loop-v1',
                        ('language-fallbacks','interface-messages'),edition,date)
                if not message_snapshots:
                    message_snapshots=discover(root,'language-messages',
                        ('language-fallbacks','interface-messages'),edition,date)
                preferred.update(message_snapshots)
                preferred.update(discover(root,'commons-data',
                    ('commons-data',),edition,date))
                names_generation=discover(root,'language-names-autonyms-v1',
                    ('language-names',),edition,date)
                if not names_generation:
                    names_generation=discover(root,'language-names',
                        ('language-names',),edition,date)
                preferred.update(names_generation)
                preferred.update(discover(root,'date-numbering',
                    ('date-numbering',),edition,date))
                preferred.update(discover(root,'wikibase-page-links',
                    ('wikibase-page-links',),edition,date))
                preferred.update(discover(root,'site-info',
                    ('site-info',),edition,date))
                preferred.update(resolve_figure_snapshot_options(root,manifest,selected,downloads,
                    Path((overrides or {}).get('namespace-registry',root/'namespace-registry.tsv')),
                    overrides,metadata_network=metadata_network,figure_reuse_batches=figure_reuse_batches))
                preferred.update(discover(root,'site-statistics-format-v1',
                    ('site-statistics-format',),edition,date))
                preferred.update(discover(root,'category-statistics-format-v1',
                    ('category-statistics-format',),edition,date))
                preferred.update(discover(root,'page-language',
                    ('page-language',),edition,date))
                preferred.update(discover(root,'parser-function-facts',
                    ('parser-function-facts',),edition,date))
                for name in AUXILIARY_SNAPSHOT_NAMES:
                    if name in preferred or name in (overrides or {}):continue
                    path=root/(auxiliary_snapshot_filename(name))
                    sidecar=root/(auxiliary_manifest_filename(name))
                    present=[p.exists() or p.is_symlink() for p in (path,sidecar)]
                    if name=='page-language' and any((root/n).exists() or (root/n).is_symlink() for n in ('page-language.raw.json','page-language.html')) and not all(present):
                        raise ValueError(f'Uncommitted page language snapshot: {path}')
                    if any(present) and (not all(present) or not path.is_file() or not sidecar.is_file()):raise ValueError(f'Uncommitted auxiliary snapshot: {path}')
                    if all(present):snapshots[name]=path
                snapshots.update(preferred)
                if "magic-words" not in (overrides or {}):
                    from prepare_magic_words_raw import selected_snapshot_root
                    magic_root=selected_snapshot_root(root)
                    if magic_root.exists() or magic_root.is_symlink():
                        if magic_root.is_symlink() or not magic_root.is_dir():raise ValueError('Unsafe magic-word capture root')
                        path=magic_root/'magic-words.tsv'
                        validated_auxiliary_capture('magic-words',path,edition,date)
                        snapshots['magic-words']=path
            elif (downloads/edition/date/'namespace-registry.tsv').is_file():
                snapshots['namespace-registry']=downloads/edition/date/'namespace-registry.tsv'
            # Authenticated derivation supersedes captured discovery, never an explicit caller selection.
            if (edition,date) in derived_paths and 'language-registry' not in (overrides or {}):
                snapshots['language-registry']=derived_paths[(edition,date)]
            snapshots.update(overrides or {})
            if 'namespace-registry' not in snapshots:raise ValueError(f'Missing namespace registry for {edition}/{date}')
            record=languages.get((edition,date))
            if not record or record.get('name')!='language-registry.tsv':
                raise ValueError(f'Missing pinned language registry for {edition}/{date}')
            implicit='language-registry' not in snapshots
            language=(downloads/edition/date/record['name'] if implicit else Path(snapshots['language-registry']))
            error=f'Unverified language registry: {language}' if implicit else 'Language registry differs from pinned inventory'
            if not language.is_file() or language.stat().st_size!=record.get('size'):raise ValueError(error)
            raw=read_language_registry(language)
            if len(raw)!=record['size'] or hashlib.sha256(raw).hexdigest()!=record.get('sha256'):raise ValueError(error)
            registry_content_language(raw, record.get('content_language'))
            del raw
            if implicit:snapshots['language-registry']=language.resolve(strict=True)
            if not exact_snapshot_selection:
                # Stored capture roots are temporary materializations. Keep any
                # new acquisition in the persistent edition downloads directory.
                message_root=(root if captured is not None and _staged_capture is None
                              else downloads/edition/date)
                snapshots.update(resolve_language_message_snapshot_options(
                    message_root,edition,date,snapshots['namespace-registry'],snapshots,overrides,
                    metadata_network=metadata_network,api_sources=language_message_api_sources))
            selection = (capture, selected, root) if captured is not None else None
            if _figure_raw_storage:
                _, captures = _validated_auxiliary_state(snapshots, edition, date, captured_selection=selection)
                raw = captures.get('figure-sizing-raw')
                if 'path' in _figure_raw_storage:
                    path = _figure_raw_storage['path']
                    if (snapshots.get('figure-sizing-raw') != path or raw is None or
                            not raw[0].get('_raw_storage') or _figure_replay_identity(path) != _figure_raw_storage['stamp']):
                        raise ValueError('Stored Figure gzip selection changed during validation')
                for role in WIKIBASE_PROVIDER_ROLES:
                    source = snapshots.get(role)
                    if source is None:
                        continue
                    value = captures.get(role)
                    storage = value[0].get('_wikibase_storage', {}) if value else {}
                    for name, (path, stamp, length, digest) in _figure_raw_storage.get('wikibase', {}).items():
                        if (Path(source).parent != path.parent or name not in storage or
                                path.name != storage[name]['name'] or storage[name]['logical_size'] != length or
                                storage[name]['logical_sha256'] != digest or _figure_replay_identity(path) != stamp):
                            raise ValueError('Stored Wikibase selection changed during validation')
                for role in ('figure-sizing', 'file-metadata'):
                    name = auxiliary_snapshot_filename(role)
                    selected = _figure_raw_storage.get('packed', {}).get(name)
                    if selected is None:
                        continue
                    path, stamp = selected
                    verified = captures.get(role)
                    if (snapshots.get(role) != path or verified is None or
                            name not in verified[0].get('_packed_storage', {}) or _figure_replay_identity(path) != stamp):
                        raise ValueError('Stored Figure gzip selection changed during validation')
            else:
                verified_auxiliary_hashes(snapshots, edition, date, captured_selection=selection)
            options={'auxiliary_snapshots':snapshots}
            if captured is not None:
                triple=[root/name for name in ('interwiki-map.tsv','interwiki-map.raw.json','interwiki-map.provenance.json')]
                present=[p.exists() or p.is_symlink() for p in triple]
                if any(present) and (not all(present) or not all(p.is_file() for p in triple)):raise ValueError('Uncommitted interwiki snapshot')
            if captured is not None and (root/'interwiki-map.tsv').is_file():
                path=root/'interwiki-map.tsv'
                if not (root/'interwiki-map.provenance.json').is_file():raise ValueError('Uncommitted interwiki snapshot')
                validate_interwiki_provenance(path,edition,sha256_file(path))
                interwiki=read_small_json(root/'interwiki-map.provenance.json')
                if interwiki.get('raw_sha256')!=capture['artifacts']['namespace-siteinfo.raw.json'] or interwiki.get('retrieved_utc')!=capture.get('retrieved_utc') or interwiki.get('source_url')!=capture.get('siteinfo_source_url') or interwiki.get('kind')!='current-siteinfo-interwikimap' or 'dump_date' not in interwiki:raise ValueError('Interwiki API observation mismatch')
                if interwiki.get('tsv_bytes')!=path.stat().st_size or interwiki.get('raw_bytes')!=(root/'interwiki-map.raw.json').stat().st_size:raise ValueError('Interwiki artifact size mismatch')
                options['interwiki_snapshot']=path
            return options

    for key in groups:
        try:
            result[key] = resolve_one(*key)
        except (ValueError, OSError) as error:
            if input_failures is None:
                raise
            input_failures[key] = str(error)
    return result


def preflight_exact_sealed_selection(snapshots, retained_roles):
    if retained_roles is None or retained_roles.initial_sealed_generation is None:
        return
    providers = retained_roles.closed_native_origin['identity']['providers']
    # Page links come from the closed preparation plan. Other named auxiliary
    # inputs present in the worker seal must be supplied by an exact selection.
    missing = []
    for role in AUXILIARY_SNAPSHOT_NAMES:
        filename = auxiliary_snapshot_filename(role)
        if role != 'wikibase-page-links' and role not in snapshots and providers.get(filename) is not None:
            missing.append(filename)
    if missing:
        raise ValueError('Selection omits sealed inputs: ' + ', '.join(sorted(missing)))


def require_exact_snapshot_selection(resolved, groups, snapshots, interwiki_snapshot=None):
    """Check the producer's fully validated result against the caller's selection."""
    if not isinstance(resolved, dict) or set(resolved) != set(groups):
        raise ValueError('Resolved snapshot editions differ from selected inputs')
    expected = {name: Path(path) for name, path in snapshots.items()}
    expected_interwiki = Path(interwiki_snapshot) if interwiki_snapshot is not None else None
    for options in resolved.values():
        if not isinstance(options, dict) or not isinstance(options.get('auxiliary_snapshots'), dict):
            raise ValueError('Resolved auxiliary snapshot selection is missing')
        actual = {name: Path(path) for name, path in options['auxiliary_snapshots'].items()}
        if actual != expected:
            raise ValueError('Resolved auxiliary snapshots differ from selected inputs')
        actual_interwiki = options.get('interwiki_snapshot')
        if actual_interwiki is not None:
            actual_interwiki = Path(actual_interwiki)
        if actual_interwiki != expected_interwiki:
            raise ValueError('Resolved interwiki snapshot differs from selected input')



def pipeline_snapshot_args(registry, snapshots, page_links_snapshot=None, page_redirects_snapshot=None):
    merged=dict(snapshots or {})
    merged.setdefault('language-registry',registry)
    if page_links_snapshot is not None:merged['wikibase-page-links']=page_links_snapshot
    if page_redirects_snapshot is not None:merged['page-redirects']=page_redirects_snapshot
    return auxiliary_snapshot_args(merged)


def pinned_auxiliary_snapshots(snapshots, hashes, destination, capture_hashes=None, capture_artifact_hashes=None, *, borrower=None, owned_roots=(), phase_outcome=None):
    timing_name=timing_started=None
    def timing_boundary(name):
        nonlocal timing_name,timing_started
        if phase_outcome is None:return
        try:
            now=time.monotonic()
            if timing_name is not None:
                phase_outcome[timing_name]=round(now-timing_started,3)
            timing_name,timing_started=name,now
        except Exception:
            # Match phase_event: observability must not replace a build result.
            timing_name=timing_started=None
    try:
        timing_boundary('source_validation_seconds')
        pinned={};copies={};captures={};role_copies={};borrowed=set();figure_members={}
        if borrower is not None and not isinstance(borrower,RetainedNativeToolRoles):
            raise ValueError('Auxiliary borrowing requires retained native input guards')
        if borrower is not None:borrower.staged_provider_inputs={}
        figures=validated_figure_tuple(snapshots)
        raw_figure = figures.get('figure-sizing-raw')
        raw_storage = raw_figure[0].get('_raw_storage') if raw_figure is not None else None
        stored_sources = {Path(snapshots['figure-sizing-raw']): raw_storage} if raw_storage is not None else {}
        for role in ('figure-sizing', 'file-metadata'):
            if role in figures:
                stored = figures[role][0].get('_packed_storage', {}).get(auxiliary_snapshot_filename(role))
                if stored is not None:
                    stored_sources[Path(snapshots[role])] = stored
        packed_categories = set()
        for name in ('category-stats', 'category-tree'):
            if name not in (snapshots or {}):
                continue
            path = Path(snapshots[name])
            if measured := packed_category_member(path):
                if measured[0]['sha256'] != hashes[name]:
                    raise ValueError('Packed category source changed before pinning')
                stored_sources[path] = measured[1]
                packed_categories.add(name)
        def add_copy(source,folder,filename,digest):
            key=(folder,filename)
            if source in stored_sources:
                digest = stored_sources[source]['sha256']
            if key in copies and copies[key][1]!=digest:
                raise ValueError('Conflicting auxiliary capture artifact: '+filename)
            copies.setdefault(key,(source,digest))
        for name,source in sorted((snapshots or {}).items()):
            source=Path(source)
            capture=figures[name] if name in figures else validated_auxiliary_capture(name,source)
            autonym_capture=(name=='language-names' and capture is not None and
                             capture[0].get('schema') in ('wikidict.language-names-autonym-capture.v1',
                                                        'wikidict.language-names-profile-union.v1'))
            # Keep complete directory-provenance captures separate from other
            # snapshots so strict replay sees only their own recorded payloads.
            folder=destination/'figure-inputs' if name in figures or (capture is not None and capture[0].get('schema')=='wikidict.figure-inputs.v1') else destination/name if name in ('stylesheet-imports','commons-data','date-numbering','site-statistics-format','category-statistics-format','page-language','figure-page-observations','figure-missing-page-observations','figure-shard-observations','parser-function-facts') or autonym_capture else (
                destination/'site-info' if name=='site-info' and
                auxiliary_manifest_filename(name,source)=='site-info.manifest.json' else destination)
            if folder.is_symlink():raise ValueError('Unsafe auxiliary capture directory: '+str(folder))
            wikibase_storage = capture[0].get('_wikibase_storage', {}) if capture and name in WIKIBASE_PROVIDER_ROLES else {}
            if wikibase_storage:
                stored_sources.update((source.with_name(row['name']),row) for row in wikibase_storage.values())
            pinned[name]=folder/(auxiliary_snapshot_filename(name))
            role_copies[name]={(folder,auxiliary_snapshot_filename(name))}
            add_copy(source,folder,auxiliary_snapshot_filename(name),hashes[name])
            if name in packed_categories:
                manifest = source.with_suffix('.manifest.json')
                add_copy(manifest, folder, manifest.name, sha256_file(manifest))
                role_copies[name].add((folder, manifest.name))
            if capture is None:
                if name in (capture_hashes or {}) or name in (capture_artifact_hashes or {}):
                    raise ValueError('Auxiliary capture disappeared before pinning: '+name)
                continue
            _,inventory=capture
            if capture_hashes is not None and inventory[auxiliary_manifest_filename(name,source)]!=capture_hashes.get(name):
                raise ValueError('Auxiliary capture changed before pinning: '+name)
            if capture_artifact_hashes is not None and auxiliary_artifact_digest(inventory)!=capture_artifact_hashes.get(name):
                raise ValueError('Auxiliary capture artifacts changed before pinning: '+name)
            captures[name]=inventory
            for filename,digest in inventory.items():
                physical_name = wikibase_storage.get(filename, {}).get('name', filename)
                member=source.with_name(physical_name) if '/' not in physical_name else None
                if member is None:
                    if name not in figures:
                        raise ValueError('Contained artifacts require a verified Figure capture')
                    import prepare_figure_metadata as figure
                    root=source.parent
                    if root not in figure_members:
                        members,_=figure.capture_member_paths(root,include_markers=True)
                        if set(members)!=set(inventory):
                            raise ValueError('Contained Figure members differ from validated inventory')
                        figure_members[root]=members
                    member=figure_members[root][filename]
                if name == 'category-statistics-format' and filename == 'original-category-stats.tsv':
                    packed_member = packed_category_member(member, capture[0]['artifacts'][filename])
                    if packed_member:
                        stored_sources[member] = packed_member[1]
                add_copy(member,folder,physical_name,digest)
                role_copies[name].add((folder,physical_name))
        # Resolve all logical destination conflicts before borrowing anything.
        # Unknown, shared, overlapping and unguarded captures retain copying.
        timing_boundary('borrow_binding_seconds')
        if borrower is not None:
            owned=tuple(Path(path).resolve() for path in (destination,*owned_roots) if path is not None)
            # Both callers resolve the live path first. Only cache the lexical
            # relationship between those canonical names and the fixed roots.
            owned_ancestors = {node for root in owned for node in (root, *root.parents)}
            @lru_cache(maxsize=256)
            def inside_owned(directory):
                return any(root == directory or root in directory.parents for root in owned)
            def overlaps_owned(path):
                return path in owned_ancestors or inside_owned(path.parent)
            bound_figures={}
            capture_bindings=0;reused_capture_bindings=0
            for name,source in (snapshots or {}).items():
                if name in captures or name not in ('category-tree','category-stats'):continue
                if name not in packed_categories and borrower.bind_plain_category(name,Path(source),hashes[name],owned_roots=owned):
                    pinned[name]=Path(source);borrowed.add(name)
            for name,inventory in captures.items():
                source=Path(snapshots[name]);root=source.parent
                if source.name!=auxiliary_snapshot_filename(name):continue
                if (not root.is_absolute() or root.resolve()!=root or
                        any(path.is_symlink() for path in (root,*root.parents)) or
                        overlaps_owned(root)):continue
                guard=None;reused=False
                if name in figures:
                    # The immediately preceding full validation owns this exact
                    # complete transitive SQL/parent readset, never an inferred one.
                    key=tuple(sorted((role,str(Path(snapshots[role]).absolute())) for role in figures))
                    with _FIGURE_TUPLE_REPLAY_LOCK:
                        previous=_FIGURE_TUPLE_REPLAYS.get(key)
                        guard=None if previous is None else previous[0]
                    if guard is None:continue
                    bound=bound_figures.get(root)
                    reused=bound is not None and inventory==bound[0] and guard==bound[1]
                    if not reused:
                        import prepare_figure_metadata as figure
                        members,_=figure.capture_member_paths(root,include_markers=True)
                        if set(members)!=set(inventory):continue
                        if any(Path(path).resolve()!=Path(path) or overlaps_owned(Path(path))
                               for path in (*guard[1],*guard[2])):continue
                else:
                    members=_capture_directory_members(root)
                    if ({path.name for path in members}!=set(inventory) or
                            any(path.is_symlink() or not path.is_file() for path in members)):continue
                    if name not in ('wikibase-entities','wikibase-entity-terms'):continue
                if reused:
                    reused_capture_bindings+=1
                else:
                    if name in figures:
                        # Validate the exact descriptor snapshot kept for this
                        # invocation; mutable caller data is never its own proof.
                        import copy
                        bound=(dict(inventory),copy.deepcopy(guard))
                        borrower.bind_capture(root,bound[0],figure_guard=bound[1])
                        bound_figures[root]=bound
                    else:
                        borrower.bind_capture(root,inventory)
                    capture_bindings+=1
                pinned[name]=source;borrowed.add(name)
                if name in WIKIBASE_PROVIDER_ROLES:
                    # Native Provider resealing keeps installed snapshot links
                    # at their original workspace path across data-only updates.
                    borrower.staged_provider_inputs[name]=folder/auxiliary_snapshot_filename(name)
            borrower.require_unchanged()
        needed=set().union(*(keys for name,keys in role_copies.items() if name not in borrowed))
        if borrower is not None:
            needed.update((path.parent,path.name) for path in borrower.staged_provider_inputs.values())
        timing_boundary('copy_revalidation_seconds')
        for (folder,filename),(source,digest) in sorted(copies.items()):
            if (folder,filename) in needed:
                target=folder/filename
                if '/' in filename and any(parent.is_symlink() for parent in (target.parent,*target.parent.parents)):
                    raise ValueError('Unsafe contained Figure staging directory')
                copy_verified_snapshot(source,target,digest)
        if borrower is not None:
            for name,path in borrower.staged_provider_inputs.items():
                if borrower.bind_input(path)['sha256']!=hashes[name]:
                    raise ValueError('Staged Provider payload differs from original capture')
        timing_boundary('destination_validation_seconds')
        if set(figures)<=borrowed:
            pinned_figures=figures
        else:
            pinned_figures=validated_figure_tuple(pinned,parent_snapshots=snapshots)
        for name,inventory in captures.items():
            if name in borrowed:continue
            capture=pinned_figures[name] if name in pinned_figures else validated_auxiliary_capture(name,pinned[name])
            if capture is None or capture[1]!=inventory:
                raise ValueError('Auxiliary capture changed while pinning: '+name)
        if borrower is not None:
            borrower.require_unchanged()
            avoided=set(copies)-needed
            plain=borrowed & {'category-tree','category-stats'}
            borrower.last_capture_borrow=dict(borrowed_roles=sorted(borrowed),borrowed_capture_files=len(avoided)-len(plain),
                avoided_copy_bytes=sum(copies[key][0].stat().st_size for key in avoided),
                borrowed_plain_category_files=len(plain),
                avoided_plain_category_copy_bytes=sum(Path(snapshots[name]).stat().st_size
                    for name in plain))
            if phase_outcome is not None:
                phase_outcome.update(capture_bindings=capture_bindings,
                                     reused_capture_bindings=reused_capture_bindings)
        return pinned
    finally:
        timing_boundary(None)
        release_figure_parent_replays()


def auxiliary_snapshot_args(snapshots):
    return [piece for name,path in sorted((snapshots or {}).items())
            for piece in ('--'+name+'-snapshot',str(path))]


def require_figure_inputs(snapshots, *, required=None):
    # The maintained pre-Figure renderer remains usable with its old contract.
    # A source tree containing the Figure provider must declare all four inputs
    # before expensive download verification, native preparation or expansion.
    if required is None:required=(_project_tools()/'figure_sizing.zig').is_file()
    missing=set(FIGURE_SNAPSHOT_FILES)-set(snapshots or {})
    if required and missing:
        raise ValueError('Missing verified Figure inputs before native preparation: '+
                         ', '.join(sorted(missing))+
                         '. Stage a matching Figure capture; general site-info and file metadata alone are insufficient.')


# These standalone orchestration/qualification tools are not imported or
# executed by the ordinary production dependency graph. Keep every other source
# file, including tests, in the conservative production cache identity.
SHARD_SOURCE_EXCLUSIONS = frozenset((
    'tools/corpus_controller.py', 'tools/test_corpus_controller.py',
    'tools/native_qualification.py', 'tools/test_native_qualification.py',
    'tools/verify_presentation.py', 'tools/test_verify_presentation.py',
    'tools/audit_checkpoint.py',
    'tools/source_definition_audit.py', 'tools/test_source_definition_audit.py',
))
SHARD_SOURCE_EXCLUSIONS |= frozenset(producer_relative_path(name) for name in SHARD_SOURCE_EXCLUSIONS)


def retained_runtime_scope(native_roles):
    """Use the selected Python closure only when native compilation is forbidden."""
    if (_PYTHON_TOOLING is None or native_roles is None
            or getattr(_PREPARED_SOURCE, 'value', None) is not None
            or getattr(_PREPARED_SOURCE, 'request', None) is not None):
        return None
    if not isinstance(native_roles, RetainedNativeToolRoles):
        raise ValueError('Invalid retained native role selection')
    import copy
    restored=checked_restored_original(native_roles)
    if restored is not None:
        return dict(schema='wikidict.retained-runtime-source.v1',kind='restored_original_generation',reference=copy.deepcopy(restored))
    initial = native_roles.initial_sealed_generation
    whole = getattr(native_roles, 'closed_whole_execution', None)
    if initial is None and whole is None:
        return None
    original_context = getattr(native_roles, '_closed_native_context', None)
    adopted_context = native_roles.initial_sealed_context
    if (original_context is None or getattr(native_roles, 'closed_native_origin', None) is None
            or (adopted_context is not None and adopted_context != original_context)
            or native_roles.sealed_expander_recovery is not None
            or native_roles.writer_figure_transition is not None):
        raise ValueError('Retained runtime source requires its validated sealed worker')
    import copy
    return dict(schema='wikidict.retained-runtime-source.v1',
                kind='closed_whole_execution' if whole is not None else 'initial_sealed_generation',
                reference=copy.deepcopy(whole if whole is not None else initial))


def retained_runtime_fingerprints(scope, native_provenance):
    if (_PYTHON_TOOLING is None or not isinstance(scope, dict)
            or set(scope) != {'schema', 'kind', 'reference'}
            or scope['schema'] != 'wikidict.retained-runtime-source.v1'
            or scope['kind'] not in ('initial_sealed_generation', 'closed_whole_execution', 'restored_original_generation')
            or not isinstance(scope['reference'], dict) or not scope['reference']
            or not isinstance(native_provenance, dict) or not native_provenance):
        raise ValueError('Invalid retained runtime source identity')
    selected = _PYTHON_TOOLING.require_unchanged()
    payload = json.dumps(dict(scope=scope, python_tooling=selected,
                              native_tool_roles=native_provenance),
                         sort_keys=True, separators=(',', ':')).encode()
    # Native provenance describes the original immutable producer, never live src/.
    source = hashlib.sha256(b'wikidict.retained-runtime-source.v1\0' + payload).hexdigest()
    production = hashlib.sha256(b'wikidict.retained-runtime-production.v1\0' + payload).hexdigest()
    return source, production, selected


def _source_fingerprints(include_production=False):
    generation=getattr(_PREPARED_SOURCE,'value',None)
    if generation is not None:
        require_build_source(generation.identity)
        return generation.identity['source'],generation.record['workspace_state']['production_source'] if include_production else None
    checksum=hashlib.sha256()
    production=hashlib.sha256(b'wikidict.shard-production-source.v1\0') if include_production else None
    if _PYTHON_TOOLING is not None:
        selected=json.dumps(_PYTHON_TOOLING.require_unchanged(),sort_keys=True,separators=(',',':')).encode()
        checksum.update(b'wikidict.selected-python-tooling.v1\0'+selected+b'\0')
        if production is not None:production.update(b'wikidict.selected-python-tooling.v1\0'+selected+b'\0')
    files=[]
    source_files, source_directories = producer_source_inputs(PROJECT)
    for name in source_files:
        path=PROJECT/name
        if path.is_file(): files.append(path)
    for folder in source_directories:
        root=PROJECT/folder
        if not root.is_dir(): continue
        for directory, _, names in os.walk(root):
            for name in names:
                if os.path.splitext(name)[1] in ('.zig', '.py', '.c', '.h', '.zon'):
                    path = Path(directory, name)
                    if path.is_file():
                        files.append(path)
    for path in sorted(files,key=lambda x:x.relative_to(PROJECT).as_posix()):
        name=path.relative_to(PROJECT).as_posix()
        prefix=name.encode()+b'\0'
        checksum.update(prefix)
        included=production is not None and name not in SHARD_SOURCE_EXCLUSIONS
        if included:production.update(prefix)
        with path.open('rb') as source:
            while chunk:=source.read(1024*1024):
                checksum.update(chunk)
                if included:production.update(chunk)
        checksum.update(b'\0')
        if included:production.update(b'\0')
    return checksum.hexdigest(),production.hexdigest() if production is not None else None


def source_fingerprint():
    """Full audit identity: unchanged path/content framing and source inventory."""
    return _source_fingerprints()[0]


def build_input_identity(items, zig, auxiliary_hashes, interwiki_sha, expansion_timeout_ms, auxiliary_snapshots=None, downloads=None, reviewed_nonlexical=None, *, validate_auxiliary=False, native_roles=None, shard_pages=None):
    selected_shard_pages(shard_pages)
    if validate_auxiliary and auxiliary_hashes is not None:
        raise ValueError('Fresh auxiliary validation does not accept supplied hashes')
    executable=shutil.which(zig)
    if executable is None:raise ValueError('Zig compiler executable is unavailable')
    if native_roles is not None and not isinstance(native_roles, RetainedNativeToolRoles):
        raise ValueError('Invalid retained native role selection')
    runtime_scope = retained_runtime_scope(native_roles)
    provenance = native_roles.provenance() if native_roles is not None else None
    runtime_source = (retained_runtime_fingerprints(runtime_scope, provenance)
                      if runtime_scope is not None else None)
    source = runtime_source[0] if runtime_source is not None else source_fingerprint()
    compiler = Path(executable)
    if native_roles is None:
        compiler_digest = sha256_file(compiler)
    else:
        compiler_digest = native_roles.bind_input(compiler.resolve(strict=True))['sha256']
        if compiler_digest != native_roles.zig_sha256:
            raise ValueError('Selected compiler differs from retained native roles')
    identity=dict(version=1, source=source,
                files=sorted([[i['wiki'],i['date'],i['name'],i['size'],i['sha1']] for i in items]),
                zig_sha256=compiler_digest,
                auxiliary_snapshot_sha256=auxiliary_hashes or {},
                interwiki_map_sha256=interwiki_sha, expansion_timeout_ms=expansion_timeout_ms)
    if selected_shard_pages(shard_pages) != SHARD_PAGES:
        identity['shard_pages']=selected_shard_pages(shard_pages)
    if _PYTHON_TOOLING is not None:
        identity['python_tooling']=(runtime_source[2] if runtime_source is not None
                                    else _PYTHON_TOOLING.require_unchanged())
    if native_roles is not None:
        identity['native_tool_roles']=provenance
    if runtime_scope is not None:
        identity['retained_runtime_source']=runtime_scope
    if validate_auxiliary:
        # Source/toolchain hashing above may take time. Validate current auxiliary
        # bytes afterwards, then derive both identities within this same boundary.
        hashes,captures=_validated_auxiliary_state(auxiliary_snapshots,
            items[0]['wiki'] if items else None,items[0]['date'] if items else None)
        identity['auxiliary_snapshot_sha256']=hashes
        raw = captures.get('figure-sizing-raw')
        if raw is not None and (stored := raw[0].get('_raw_storage')):
            identity['figure_raw_storage'] = stored
        packed_roles = {}
        for role in ('figure-sizing', 'file-metadata'):
            if role in captures:
                stored = captures[role][0].get('_packed_storage', {}).get(auxiliary_snapshot_filename(role))
                if stored is not None:
                    packed_roles[role] = stored
        for role in ('category-stats', 'category-tree'):
            if (path := (auxiliary_snapshots or {}).get(role)) is not None and (measured := packed_category_member(path)):
                if measured[0]['sha256'] != hashes[role]:
                    raise ValueError('Category logical identity changed during build binding')
                identity.setdefault('category_storage', {})[role] = measured[1]
        if packed_roles:
            identity['figure_packed_storage'] = packed_roles
        wikibase_packed = {}
        for role in WIKIBASE_PROVIDER_ROLES & captures.keys():
            name = auxiliary_snapshot_filename(role)
            if (stored := captures[role][0].get('_wikibase_storage', {}).get(name)):
                wikibase_packed[role] = {key: stored[key] for key in ('size','sha256')}
        if wikibase_packed:
            identity['wikibase_packed_storage'] = wikibase_packed
        manifests,artifacts=_project_auxiliary_capture_identities(captures)
    else:
        manifests,artifacts=auxiliary_capture_identities(auxiliary_snapshots,
            items[0]['wiki'] if items else None,items[0]['date'] if items else None)
    if manifests:
        identity['auxiliary_capture_sha256']=manifests
        identity['auxiliary_capture_artifact_sha256']=artifacts
    from prepare_page_redirects import source_identity
    redirects=source_identity(items, downloads if downloads is not None else PROJECT/'data/dumps') if items else None
    if redirects is not None:identity['derived_page_redirects']=redirects
    if reviewed_nonlexical is not None:identity['reviewed_nonlexical_source_review_sha256']=reviewed_nonlexical['sha256']
    return identity


def require_build_identity(recorded, expected):
    if not same_build_value(recorded, expected):
        raise ValueError('Build inputs or compiler changed; rebuild in a new output directory (existing output preserved)')


def persist_build_identity(staging, identity):
    if identity is None:return
    require_build_source(identity)
    path=staging/BUILD_IDENTITY_NAME
    temporary=path.with_suffix('.part')
    record = publication_build_identity(staging, identity, create=True)
    temporary.write_text(build_envelope_text(record))
    os.replace(temporary,path)


@contextmanager
def _remove_partial_stage_on_error(*paths):
    try:
        yield
    except BaseException:
        for path in paths:
            try: unlink_artifact(path, missing_ok=True)
            except OSError: pass
        raise


STAGE_TARGET_BYTES=256*1024
STAGE_MAX_MEMBER_BYTES=64*1024*1024
STAGE_PARALLEL_MAX_BYTES=8*1024*1024
STAGE_PARALLEL_PART_WORKERS=4
STAGE_PART_QUEUE_BYTES=512*1024*1024
STAGE_PARALLEL_BZIP2_MIN_BYTES = 8 * 1024 * 1024


def _stage_input_parts(items, downloads, part_order):
    return [(downloads/i['wiki']/i['date']/i['name'], i) for i in stage_part_items(items,part_order)]


@contextmanager
def _stage_archive_reader(path, decoder, threads, item):
    with path.open('rb') as archive:
        if archive.read(3)!=b'BZh':
            raise ValueError(f'Expected bzip2 dump part: {path}')
        archive.seek(0)
        # Hash exactly the compressed chunks consumed, not a separate opening
        # or a stat of the download. A successful cache always has a manifest.
        stream=CompressedDigestReader(archive) if 'sha1' in item else archive
        if decoder is None:
            with bz2.open(stream,'rb') as source:
                yield source
        else:
            env={k:v for k,v in os.environ.items() if k not in ('LBZIP2','BZIP2','BZIP')}
            # Feed and drain concurrently. Give lbzip2 the very same bytes
            # measured above; no archive copy, uncompressed spool or full-file buffer.
            with subprocess.Popen([decoder,'-dc','-n',str(threads)],stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE,env=env) as process, \
                 concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                def feed():
                    with process.stdin as sink:
                        shutil.copyfileobj(stream,sink,1024*1024)
                try:
                    writer=pool.submit(feed)
                    with process.stdout as source:
                        yield source
                    status=process.wait()
                    if status:
                        raise OSError(f'lbzip2 failed to decode {path} (exit {status})')
                    writer.result()
                finally:
                    if process.poll() is None:process.kill()
        if stream is not archive and (archive.tell()!=item['size'] or
                                      stream.digest.hexdigest()!=item['sha1']):
            raise ValueError(f'Original archive changed or differs from manifest during repack: {path}')


class SplitXmlPage(ValueError):
    pass


class XmlFrames:
    """Yield bounded, page-aligned XML batches in their original byte order."""

    def __init__(self, target, limit, source, *, part_boundary=False, materialize=True):
        self.target = target
        self.limit = limit
        self.source = source
        self.part_boundary = part_boundary
        self.pending = bytearray()
        self.batch = bytearray() if materialize else None
        self.batch_size = 0
        self.pages = 0
        self.xml_bytes = 0

    def _take(self):
        frame = self.batch
        self.batch = bytearray() if frame is not None else None
        self.batch_size = 0
        return frame

    def _append_completed(self, start, end):
        if self.batch is not None and start < end:
            self.batch.extend(memoryview(self.pending)[start:end])

    def feed(self, chunk):
        self.xml_bytes += len(chunk)
        opening, closing = b'<page>', b'</page>'
        scan = max(0, len(self.pending) - len(closing) + 1)
        self.pending.extend(chunk)
        consumed = 0
        batch_start = 0
        try:
            while (end := self.pending.find(closing, scan)) >= 0:
                start = self.pending.find(opening, consumed, end)
                if start < 0:
                    if self.part_boundary:
                        raise SplitXmlPage(self.source)
                    raise ValueError(f'Unexpected XML page close: {self.source}')
                cut = end + len(closing)
                size = cut - consumed
                if size > self.limit:
                    raise ValueError(f'XML page exceeds bounded Zstandard member: {self.source}')
                if self.batch_size + size > self.limit:
                    self._append_completed(batch_start, consumed)
                    batch_start = consumed
                    yield self._take()
                self.batch_size += size
                consumed = scan = cut
                self.pages += 1
                if self.batch_size >= self.target:
                    self._append_completed(batch_start, consumed)
                    batch_start = consumed
                    yield self._take()
        finally:
            self._append_completed(batch_start, consumed)
        del self.pending[:consumed]
        if len(self.pending) > self.limit:
            raise ValueError(f'Unterminated or oversized XML page: {self.source}')

    @staticmethod
    def _has_partial_root_tag(pending):
        from xml_frame_boundaries import RootTagBoundary
        root = RootTagBoundary()
        root.feed(pending)
        return root.pending

    def finish(self):
        opening = b'<page>'
        if self.part_boundary and (opening in self.pending
                                   or any(self.pending.endswith(opening[:n]) for n in range(1, len(opening)))
                                   # A count-only raw BZ2 reader carries the original
                                   # XML across parts. Only emitted Zstd frames lose a split root.
                                   or (self.batch is not None and self._has_partial_root_tag(self.pending))):
            raise SplitXmlPage(self.source)
        if opening in self.pending:
            raise ValueError('Truncated XML page at end of dump')
        if self.batch_size + len(self.pending) > self.limit:
            yield self._take()
        if self.batch is not None:
            self.batch.extend(self.pending)
        self.batch_size += len(self.pending)
        self.pending.clear()
        if self.batch_size:
            yield self._take()


STAGE_PART_ORDER_RANGE = 'page-range-v1'


def stage_part_items(items, part_order=None):
    """An absent order is the historical v2 filename recipe."""
    if part_order not in (None, STAGE_PART_ORDER_RANGE):
        raise ValueError('Unknown staged XML part order')
    ordered=sorted(items,key=lambda item:item['name'])
    if part_order is not None:
        from index_original_dump import page_range_order
        ordered=page_range_order(ordered)
    return ordered


def stage_part_order(record):
    if not isinstance(record,dict):
        raise ValueError('Invalid staged XML marker')
    order=record.get('part_order')
    if order not in (None, STAGE_PART_ORDER_RANGE):
        raise ValueError('Unknown staged XML part order')
    return order


def effective_stage_part_order(items, requested):
    ordered=stage_part_items(items,requested)
    return requested if ordered!=stage_part_items(items) else None


def _stage_seekable_dump_serial(items, downloads, scratch, metadata=None, workers=4, *, part_order=STAGE_PART_ORDER_RANGE):
    """Repack full-namespace dumps into bounded, page-aligned Zstandard frames.

    The downloaded meta-current parts are not indexed by page. A whole part can
    expand past the native reader's 128 MiB member limit, so a part boundary is
    not a safe stream boundary. Keep XML only in bounded memory while writing
    compressed members and their real offsets to scratch.
    """
    if zstd is None:
        raise RuntimeError('Python 3.14 compression.zstd is required for staged Zstandard dumps')
    parts=_stage_input_parts(items,downloads,part_order)
    if not parts: raise ValueError('No dump parts')
    first_source=parts[0][0]
    decoder = None
    if len(parts) == 1 and workers >= 3 and first_source.stat().st_size >= STAGE_PARALLEL_BZIP2_MIN_BYTES:
        decoder = shutil.which('lbzip2')
    if decoder:
        print(f'Decoding {first_source.name} with {decoder} ({workers - 1} workers)', flush=True)
    dump=scratch/'pages.xml.zst'
    index=scratch/'pages-index.txt.bz2'
    framer = XmlFrames(STAGE_TARGET_BYTES, STAGE_MAX_MEMBER_BYTES, first_source)
    started=time.monotonic()
    members=0
    dump_hash=hashlib.sha256()
    frame_sizes=hashlib.sha256()
    # Four ordinary members may compress concurrently. Large pages take the
    # original synchronous path after draining the queue, preserving order.
    max_parallel_bytes=STAGE_PARALLEL_MAX_BYTES
    max_queued_batches=4
    with _remove_partial_stage_on_error(dump,index), \
         dump.open('wb',buffering=0) as out, bz2.open(index,'wb',compresslevel=1) as offsets, \
         concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        queued=deque()

        def write_member(member, raw_len):
            nonlocal members
            info=zstd.get_frame_info(member)
            if info.decompressed_size!=raw_len or zstd.get_frame_size(member)!=len(member):
                raise ValueError('Staged Zstandard member is not one known-size frame')
            offsets.write(f'{out.tell()}:{members+1}:member{members}\n'.encode())
            if out.write(member)!=len(member): raise OSError('Short staged dump write')
            dump_hash.update(member)
            frame_sizes.update(raw_len.to_bytes(8, 'big'))
            members+=1

        def finish_oldest():
            future,raw_len=queued.popleft()
            write_member(future.result(),raw_len)

        def submit(raw):
            if decoder is not None or workers == 1 or len(raw)>max_parallel_bytes:
                while queued: finish_oldest()
                write_member(zstd.compress(raw,level=1),len(raw))
                return
            if len(queued)==max_queued_batches: finish_oldest()
            queued.append((pool.submit(zstd.compress,raw,level=1),len(raw)))

        # Split archives may continue the same XML page in the next part.
        for source,item in parts:
            framer.source = source
            with _stage_archive_reader(source, decoder, workers - 1,item) as inp:
                while chunk:=inp.read(1024*1024):
                    for raw in framer.feed(chunk):
                        submit(raw)
        for raw in framer.finish():
            submit(raw)
        while queued: finish_oldest()
        if members==0:
            write_member(zstd.compress(b'',level=1),0)
    pages, xml_bytes = framer.pages, framer.xml_bytes
    if metadata is not None:
        order=effective_stage_part_order(items,part_order)
        if order is not None:metadata['part_order']=order
        else:metadata.pop('part_order',None)
        metadata.update({'source_pages':pages,'dump_codec':'zstd','dump_stream_kind':'multistream-zstd','dump_size':dump.stat().st_size,'dump_sha256':dump_hash.hexdigest(),
                         'index_size':index.stat().st_size,'index_sha256':sha256_file(index),'frame_sizes_sha256':frame_sizes.hexdigest()})
    print(f'Staged Zstandard dump: pages={pages} members={members} xml_bytes={xml_bytes} compressed_bytes={dump.stat().st_size} seconds={time.monotonic()-started:.1f}',flush=True)
    return dump


class _CancelledParallelStage(Exception):
    pass


class _PartFrameQueue:
    def __init__(self, cancelled, capacity):
        self.items=deque()
        self.bytes=0
        self.capacity=capacity
        self.cancelled=cancelled
        self.condition=threading.Condition()

    def put_frame(self, frame):
        with self.condition:
            while self.bytes and self.bytes+len(frame)>self.capacity and not self.cancelled.is_set():
                self.condition.wait()
            if self.cancelled.is_set(): raise _CancelledParallelStage()
            self.items.append(frame)
            self.bytes+=len(frame)
            self.condition.notify_all()

    def put_control(self, value):
        with self.condition:
            if self.cancelled.is_set():
                return
            self.items.append(value)
            self.condition.notify_all()

    def get(self):
        with self.condition:
            while not self.items and not self.cancelled.is_set():
                self.condition.wait()
            if not self.items: raise _CancelledParallelStage()
            item=self.items.popleft()
            if isinstance(item,bytes): self.bytes-=len(item)
            self.condition.notify_all()
            return item

    def discard_pending(self):
        # A split page keeps the exception traceback alive during serial retry.
        # Release speculative frames before waking blocked producers.
        with self.condition:
            self.items.clear()
            self.bytes = 0
            self.condition.notify_all()


def consume_ordered_part_frames(parts, workers, produce, consume, *, queue_bytes):
    """Drain frames in archive order, allowing at most `workers` producers ahead."""
    cancelled = threading.Event()
    queues = [_PartFrameQueue(cancelled, queue_bytes) for _ in parts]

    def run_part(part, queue):
        try:
            if not cancelled.is_set():
                queue.put_control(produce(part, queue.put_frame))
        except BaseException as exc:
            queue.put_control(exc)

    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futures = []
        try:
            for i in range(min(workers, len(parts))):
                futures.append(pool.submit(run_part, parts[i], queues[i]))
            for i, queue in enumerate(queues):
                while True:
                    item = queue.get()
                    if isinstance(item, bytes):
                        consume(item)
                    elif isinstance(item, BaseException):
                        raise item
                    else:
                        results.append(item)
                        break
                following = i + workers
                if following < len(parts):
                    futures.append(pool.submit(run_part, parts[following], queues[following]))
            for future in futures:
                future.result()
        except BaseException:
            cancelled.set()
            for queue in queues:
                queue.discard_pending()
            for future in futures:
                future.cancel()
            raise
    return results


def _stage_seekable_dump_parallel(items, downloads, scratch, metadata=None, workers=4, *, part_order=STAGE_PART_ORDER_RANGE):
    """Decode independent bzip2 parts concurrently into bounded frame queues.

    At most four part queues can hold frames, each capped at 512 MiB. The
    writer drains the current queue while its producer runs and preserves the
    original part order. No uncompressed or compressed intermediate reaches
    disk. Split XML pages use the existing serial framer instead.
    """
    if zstd is None:
        raise RuntimeError('Python 3.14 compression.zstd is required for staged Zstandard dumps')
    parts=_stage_input_parts(items,downloads,part_order)
    if len(parts)<2: return _stage_seekable_dump_serial(items,downloads,scratch,metadata,workers,part_order=part_order)
    started=time.monotonic()
    dump=scratch/'pages.xml.zst'
    index=scratch/'pages-index.txt.bz2'
    def stage_part(part, write):
        source,item=part
        framer = XmlFrames(STAGE_TARGET_BYTES, STAGE_MAX_MEMBER_BYTES, source, part_boundary=True)

        def emit(raw):
            frame = zstd.compress(raw, level=1)
            info = zstd.get_frame_info(frame)
            if info.decompressed_size != len(raw) or zstd.get_frame_size(frame) != len(frame):
                raise ValueError('Staged Zstandard member is not one known-size frame')
            write(frame)

        with _stage_archive_reader(source,None,0,item) as inp:
            while chunk := inp.read(1024 * 1024):
                for raw in framer.feed(chunk):
                    emit(raw)
        for raw in framer.finish():
            emit(raw)
        return framer.pages, framer.xml_bytes

    try:
        with (_remove_partial_stage_on_error(dump,index), dump.open('wb',buffering=0) as out,
              bz2.open(index,'wb',compresslevel=1) as offsets_out):
            members = 0
            dump_hash = hashlib.sha256()
            frame_sizes = hashlib.sha256()

            def store(frame):
                nonlocal members
                offsets_out.write(f'{out.tell()}:{members+1}:member{members}\n'.encode())
                if out.write(frame) != len(frame):
                    raise OSError('Short staged dump write')
                dump_hash.update(frame)
                frame_sizes.update(zstd.get_frame_info(frame).decompressed_size.to_bytes(8, 'big'))
                members += 1

            totals = consume_ordered_part_frames(parts, workers, stage_part, store, queue_bytes=STAGE_PART_QUEUE_BYTES)
            pages = sum(count for count, _ in totals)
            xml_bytes = sum(size for _, size in totals)
            if members == 0:
                frame = zstd.compress(b'', level=1)
                if zstd.get_frame_info(frame).decompressed_size != 0 or zstd.get_frame_size(frame) != len(frame):
                    raise ValueError('Empty Zstandard frame lacks known size')
                store(frame)
        if metadata is not None:
            order=effective_stage_part_order(items,part_order)
            if order is not None:metadata['part_order']=order
            else:metadata.pop('part_order',None)
            metadata.update({'source_pages':pages,'dump_codec':'zstd','dump_stream_kind':'multistream-zstd',
                             'dump_size':dump.stat().st_size,'dump_sha256':dump_hash.hexdigest(),
                             'index_size':index.stat().st_size,'index_sha256':sha256_file(index),'frame_sizes_sha256':frame_sizes.hexdigest()})
        print(f'Staged parallel Zstandard dump: pages={pages} members={members} xml_bytes={xml_bytes} compressed_bytes={dump.stat().st_size} seconds={time.monotonic()-started:.1f}',flush=True)
        return dump
    except SplitXmlPage:
        unlink_artifact(dump, missing_ok=True)
        unlink_artifact(index, missing_ok=True)
        print('XML page or root tag crosses archive part boundary; using serial stage',flush=True)
        return _stage_seekable_dump_serial(items,downloads,scratch,metadata,workers,part_order=part_order)


def _stage_seekable_dump(items, downloads, scratch, metadata=None, workers=4, *, part_order=STAGE_PART_ORDER_RANGE):
    workers = min(workers, STAGE_PARALLEL_PART_WORKERS, len(os.sched_getaffinity(0)))
    return _stage_seekable_dump_parallel(items,downloads,scratch,metadata,workers,part_order=part_order)


def phase_identity(items):
    first=items[0] if items else None
    if isinstance(first,dict):
        return first.get('wiki','unknown'),first.get('date','unknown')
    return 'unknown','unknown'


def stage_seekable_dump(items, downloads, scratch, metadata=None, workers=4, *, part_order=STAGE_PART_ORDER_RANGE):
    edition,date=phase_identity(items)
    with build_phase(edition,date,'repack',parts=len(items)):
        return _stage_seekable_dump(items,downloads,scratch,metadata,workers,part_order=part_order)


def count_page_index_rows(path):
    return inspect_page_index(path)['rows']


def index_identity(stat):
    return dict(device_major=os.major(stat.st_dev),device_minor=os.minor(stat.st_dev),inode=stat.st_ino,size=stat.st_size,mtime_ns=stat.st_mtime_ns)


def inspect_page_index(path, shard_pages=None, *, reviewed_xml=None, text_frame_map=None, expected_layout=None):
    # For an exact reviewed source, reject changed routes before launching
    # Writer shards. Use the existing count/hash pass, not another index copy.
    if reviewed_xml is not None:
        from page_index_audit import reviewed_index_checks, index_uint, page_fields, split_index_row, stream_declaration
        edges, identities, text_ranges = reviewed_index_checks(reviewed_xml)
    else:
        edges = identities = text_ranges = None
    streamed = False
    reviewing = edges is not None or identities is not None or text_ranges is not None
    frames = None
    interval = selected_shard_pages(shard_pages)
    count = offset = 0
    offsets = {}
    digest = hashlib.sha256()
    with path.open('rb') as source:
        initial = os.fstat(source.fileno())
        identity = index_identity(initial)
        while block := source.read(MAX_PAGE_INDEX_LINE_BYTES):
            # Complete the last row, keeping the same byte limit including LF.
            if not block.endswith(b'\n'):
                tail_bytes = len(block) - (block.rfind(b'\n') + 1)
                tail = source.readline(MAX_PAGE_INDEX_LINE_BYTES + 1 - tail_bytes)
                if tail_bytes + len(tail) > MAX_PAGE_INDEX_LINE_BYTES:
                    raise ValueError('Page index line exceeds size limit')
                block += tail
            digest.update(block)
            # Ordinary blocks need a count, without a separate allocation for each row.
            rows = block.count(b'\n') + (not block.endswith(b'\n'))
            rows_to_shard_end = interval - count % interval
            if (not reviewing and rows <= rows_to_shard_end and not block.startswith((b'\n', b'#')) and b'\n\n' not in block
                    and (b'#' not in block or b'\n#' not in block)):
                if rows_to_shard_end == interval:
                    offsets[count] = offset if count else 0
                count += rows
            else:
                position = offset
                for line in block.split(b'\n'):
                    if expected_layout == 'zstd' and position == 0:
                        from page_index_audit import ZSTD_HEADER
                        if line != ZSTD_HEADER:
                            raise ValueError('Producer index layout differs from selected Zstd input')
                    if reviewing and line.startswith(b'#') and stream_declaration(line, position):
                        if expected_layout == 'raw':
                            raise ValueError('Producer index layout differs from selected absolute XML input')
                        streamed = True
                        if text_ranges is not None and text_frame_map is not None:
                            from page_index_audit import ZSTD_HEADER
                            if line == ZSTD_HEADER:
                                frames = text_frame_map()
                    if line and not line.startswith(b'#'):
                        if reviewing:
                            fields = split_index_row(line, count)
                            if streamed:
                                sid = index_uint(fields.pop(0), 32, count)
                            start, length, page_id, revision, ns = page_fields(fields, count)
                            if text_ranges is not None:
                                if frames is not None:
                                    start = frames.absolute(sid, start, length)
                                text_ranges.observe(page_id, revision, fields, start, length,
                                                    absolute=not streamed or frames is not None)
                            if identities is not None:
                                identities.observe(page_id, revision, ns, fields)
                            if edges is not None and ns == 0:
                                edges.observe(fields[2], fields[3], page_id)
                        if count % interval == 0:
                            offsets[count] = position if count else 0
                        count += 1
                    position += len(line) + 1
            offset += len(block)
        final = os.fstat(source.fileno())
        if index_identity(final) != identity or final.st_ctime_ns != initial.st_ctime_ns:
            raise ValueError('Page index changed during inspection')
    named = path.stat()
    if index_identity(named) != identity or named.st_ctime_ns != initial.st_ctime_ns:
        raise ValueError('Page index replaced during inspection')
    if expected_layout == 'zstd' and not streamed:
        raise ValueError('Producer index layout differs from selected Zstd input')
    if edges is not None:
        edges.finish()
    if identities is not None:
        identities.finish()
    receipts = {}
    if text_ranges is not None:
        receipts['reviewed_text_ranges'] = text_ranges.finish(absolute=not streamed or frames is not None)
    # Keep this local guard outside the native coverage receipt's identity.
    # An in-place rewrite can restore mtime without restoring inode ctime.
    return dict(rows=count, sha256=digest.hexdigest(), identity=identity, ctime_ns=initial.st_ctime_ns, offsets=offsets, **receipts)


def reviewed_index_selection(census, dump, index_root, archive):
    if census is None:
        return {}
    options = dict(reviewed_xml=census)
    if 'original_text_ranges' in census:
        from page_index_audit import staged_text_frame_map
        if archive is not None or Path(dump).name.endswith('.xml.zst'):
            options['expected_layout'] = 'raw' if is_fresh_archive(archive) else 'zstd'
        options['text_frame_map'] = lambda: staged_text_frame_map(
            dump, index_root/'dump-streams.tsv', census['original_text_ranges']['xml_bytes'],
            original_archive=archive is not None)
    return options


def direct_page_coverage(staging, source_pages, census, dump, archive):
    if census is None:
        return validate_page_coverage(staging, source_pages=source_pages)
    review = staging/'.coverage-index'
    index = review/'page-index.tsv'
    selected = reviewed_index_selection(census, dump, review, archive)
    names = ['page-index.tsv']
    if archive is None and Path(dump).name.endswith('.xml.zst'):
        names.append('dump-streams.tsv')
    if (review.is_symlink() or {p.name for p in review.iterdir()} != set(names) or
            any(not stat.S_ISREG((review/name).lstat().st_mode) for name in names)):
        raise ValueError('Unexpected direct build coverage index inputs')
    observed = inspect_page_index(index, **selected)
    if observed['rows'] != source_pages:
        raise ValueError('Direct page index differs from staged source page count')
    coverage = validate_page_coverage(staging, expected=observed)
    require_index_identity(index, observed)
    coverage.update(page_index_sha256=observed['sha256'], page_index_rows=observed['rows'])
    if 'reviewed_text_ranges' in observed:
        coverage['reviewed_text_ranges'] = observed['reviewed_text_ranges']
    # No private index or native work product goes into the publication.
    for name in names:
        (review/name).unlink()
    review.rmdir()
    return coverage


def validate_page_coverage(root, start=0, limit=None, expected=None, offset=0, source_pages=None, require_total=False):
    try:
        with (root/'page-coverage.json').open('rb') as source:
            data=source.read(MAX_PAGE_COVERAGE_BYTES+1)
        if len(data)>MAX_PAGE_COVERAGE_BYTES:
            raise ValueError('Page coverage exceeds size limit')
        record=json.loads(data)
    except (OSError,ValueError) as error:
        raise ValueError(f'Missing or invalid page coverage: {root}') from error
    return validate_page_coverage_record(record, root, start=start, limit=limit, expected=expected,
                                         offset=offset, source_pages=source_pages, require_total=require_total)


def require_index_identity(path, expected):
    current = path.stat()
    if index_identity(current) != expected['identity'] or current.st_ctime_ns != expected['ctime_ns']:
        raise ValueError('Page index changed between shards')


def inactive_private_shards(shards_root):
    """Identify partial shards only after checking all their writer PIDs.

    The edition lock excludes another controller, but subprocesses do not hold
    it. A detached native builder can survive its controller, so lock ownership
    alone is never evidence that its private output is inactive.
    """
    inactive = []
    for partial in shards_root.iterdir():
        matched=re.fullmatch(r'\.[0-9]{8}\.part-([0-9]+)',partial.name)
        if not matched: continue
        if partial.is_symlink() or not partial.is_dir():
            raise ValueError(f'Unsafe partial shard: {partial}')
        pid=int(matched.group(1))
        try:
            with open(f'/proc/{pid}/stat','rb') as process:
                process.read(1)
        except FileNotFoundError:
            pass
        except OSError as error:
            raise ValueError(f'Cannot establish private shard owner death: {partial}') from error
        else:
            raise ValueError(f'Native builder PID still exists; preserve partial shard: {partial}')
        inactive.append(partial)
    return inactive


def cleanup_dead_private_shards(shards_root):
    for partial in inactive_private_shards(shards_root):
        remove_artifact_tree(partial)


def check_internal_shard_writers(workspace):
    shards = workspace / 'shards'
    if not shards.is_symlink() and shards.is_dir():
        inactive_private_shards(shards)


def shard_state(items, registry, now_unix=None, interwiki_snapshot=None, auxiliary_snapshots=None, reviewed_nonlexical=None, *, build_identity=None, shard_pages=None):
    interval=selected_shard_pages(shard_pages)
    if build_identity is not None and 'retained_runtime_source' in build_identity:
        source, production_source = require_build_source(build_identity)
    else:
        source,production_source=_source_fingerprints(include_production=True)
    state={
        'version':SHARD_STATE_VERSION,
        'edition':items[0]['wiki'],
        'date':items[0]['date'],
        'files':[[item['name'],item['size'],item['sha1']] for item in sorted(items,key=lambda x:x['name'])],
        'registry_sha256':sha256_file(registry),
        'source':source,
        'production_source':production_source,
        'shard_pages':interval,
    }
    if now_unix is not None: state['now_unix']=now_unix
    if reviewed_nonlexical is not None:state['reviewed_nonlexical_source_review_sha256']=reviewed_nonlexical['sha256']
    if interwiki_snapshot is not None:
        state['interwiki_map_sha256']=sha256_file(interwiki_snapshot)
    if auxiliary_snapshots:
        hashes,captures=_validated_auxiliary_state(auxiliary_snapshots,items[0]['wiki'],items[0]['date'])
        state['auxiliary_snapshot_sha256']=hashes
        manifests,artifacts=_project_auxiliary_capture_identities(captures)
        if manifests:
            state['auxiliary_capture_sha256']=manifests
            state['auxiliary_capture_artifact_sha256']=artifacts
    return state


def dump_input_fingerprint(items, *, part_order=None):
    """The repack depends on XML input bytes and its staging format only."""
    if not items: raise ValueError('No dump parts')
    files=[]
    for item in sorted(items,key=lambda x:x['name']):
        files.append([item['wiki'],item['date'],item['name'],item['size'],item['sha1']])
    stage_part_items(items,part_order)  # Validate the selected coordinate recipe.
    state={'version':DUMP_STAGING_VERSION,'files':files}
    if part_order is not None:state['part_order']=part_order
    return hashlib.sha256(json.dumps(state,sort_keys=True,separators=(',',':')).encode()).hexdigest()


RAW_SHARD_OWNER = '.wikidict-raw-shards.json'


def external_raw_shards(workspace, path, create=False):
    """Authenticate a private raw-shard directory before using or deleting it."""
    raw=artifact_path(path)
    if not raw.is_absolute() or raw.resolve()!=raw or raw.is_symlink():
        raise ValueError(f'Unsafe external raw shard path: {raw}')
    work=workspace.resolve()
    protected=[work]
    if work.name.endswith('.shards'):
        date=work.name[:-len('.shards')]
        protected.extend((work.with_name(date),work.with_name(date+'.building')))
    if any(raw.is_relative_to(p) or p.is_relative_to(raw) for p in protected):
        raise ValueError(f'External raw shards overlap build paths: {raw}')
    if any((parent/RAW_SHARD_OWNER).exists() or (parent/RAW_SHARD_OWNER).is_symlink()
           for parent in raw.parents):
        raise ValueError(f'External raw shards nested inside another owner: {raw}')
    owner={'version':1,'workspace':str(work),'raw_shards':str(raw)}
    if not raw.exists():
        if not create: return raw
        raw.mkdir(parents=True)
    if not raw.is_dir(): raise ValueError(f'Unsafe external raw shard path: {raw}')
    marker=raw/RAW_SHARD_OWNER
    if marker.is_symlink(): raise ValueError(f'Unsafe raw shard owner marker: {marker}')
    if not marker.exists():
        if not create or any(raw.iterdir()):
            raise ValueError(f'Unowned external raw shard directory: {raw}')
        with marker.open('x') as out: out.write(json.dumps(owner,sort_keys=True)+'\n')
    if not marker.is_file() or read_small_json(marker)!=owner:
        raise ValueError(f'External raw shard owner differs: {raw}')
    return raw


def cleanup_shard_workspace(workspace):
    """Check for live writers before removing internal or recorded external shards."""
    artifact_path(workspace)
    if workspace.is_symlink() or (workspace.exists() and not workspace.is_dir()):
        raise ValueError(f'Unsafe shard workspace: {workspace}')
    if not workspace.exists(): return
    check_internal_shard_writers(workspace)
    state_path=workspace/'state.json'
    if state_path.is_symlink(): raise ValueError(f'Unsafe shard state: {state_path}')
    state=read_build_envelope(state_path) if state_path.is_file() else {}
    if isinstance(state,dict) and state.get('raw_shards_path') is not None:
        raw=external_raw_shards(workspace,state['raw_shards_path'])
        if raw.exists():
            cleanup_dead_private_shards(raw)
            remove_artifact_tree(raw)
    remove_artifact_tree(workspace)


def wikibase_provider_only_change(before, after):
    """Only paired captured Provider identities may differ; code/input keys stay exact."""
    if not isinstance(before, dict) or not isinstance(after, dict):
        return False
    values = []
    for source in (before, after):
        value = json.loads(json.dumps(source))
        value.pop('native_generation', None)
        for field in ('auxiliary_snapshot_sha256', 'auxiliary_capture_sha256',
                      'auxiliary_capture_artifact_sha256'):
            table = value.get(field)
            if (not isinstance(table, dict) or not WIKIBASE_PROVIDER_ROLES <= set(table) or
                    any(not isinstance(table[name], str) or not re.fullmatch('[0-9a-f]{64}', table[name])
                        for name in WIKIBASE_PROVIDER_ROLES)):
                return False
            for name in WIKIBASE_PROVIDER_ROLES:
                del table[name]
        values.append(value)
    return before != after and values[0] == values[1]


def bind_native_generation(workspace, dump, build_identity, *, updating=False):
    """Bind an actually sealed ordinary generation, never infer an old native origin."""
    import extraction_cache as cache
    root = workspace / 'expander' / '.bundle-expander'
    marker = root / cache.COMPLETED_EXPANDER
    digest = sha256_file(marker)
    validation = {'provider_update': True} if updating else {}
    if cache.frozen_runtime_context(root, dump, digest, **validation) is None:
        raise ValueError('Ordinary native generation did not produce its requested seal')
    state_path = workspace / 'state.json'
    state = read_build_envelope(state_path)
    state['native_generation'] = dict(seal_sha256=digest, dump=str(dump),
                                    build_inputs=json.loads(json.dumps(build_identity)))
    # The existing state publication is the last authority before readiness.
    temporary = state_path.with_suffix('.part')
    if os.path.lexists(temporary):
        raise ValueError('Unexpected native generation state transaction')
    try:
        with temporary.open('x') as output:
            output.write(build_envelope_text(state))
        os.replace(temporary, state_path)
    finally:
        temporary.unlink(missing_ok=True)
    if updating:
        if cache.frozen_runtime_context(root, dump, digest, provider_update=True) is None:
            raise ValueError('Updated ordinary Provider generation is incomplete')
        if (root / '.incomplete').read_bytes() != cache.PROVIDER_UPDATE_MARKER:
            raise ValueError('Provider update readiness marker changed')
        (root / '.incomplete').unlink()
    return digest


def shard_cache_identity(state):
    """Compare v3 production inputs while retaining its original audit source."""
    comparable={k:v for k,v in state.items() if k not in ('now_unix','native_generation')}
    if state.get('version')==SHARD_STATE_VERSION:
        for name in ('source','production_source'):
            value=state.get(name)
            if not isinstance(value,str) or re.fullmatch(r'[0-9a-f]{64}',value) is None:
                raise ValueError('Invalid shard source identity: '+name)
        comparable.pop('source')
    return comparable


def sealed_recovery_adopted(workspace, proof, build_identity):
    state_path = workspace / 'state.json'
    original = prepared_metadata(proof['original_state'])
    expected = dict(proof['current_state'], now_unix=original['now_unix'])
    expected['native_generation'] = dict(seal_sha256=proof['seal']['sha256'], dump=proof['dump'],
                                         build_inputs=proof['current_build_identity'])
    return (proof['current_build_identity'] == build_identity and state_path.is_file()
            and not state_path.is_symlink() and read_build_envelope(state_path) == expected)


def recover_sealed_workspace(workspace, expected, now_unix, build_identity, dump, reference, native_roles):
    """Adopt an explicitly selected pre-blob generation before ordinary reset."""
    import extraction_cache as cache
    proof = prepared_metadata(reference)
    state_path = workspace / 'state.json'
    original = prepared_metadata(proof['original_state'])
    closed = prepared_metadata(proof['original_closure'])
    if not all(closed.get(name) is True for name in ('physical_closure', 'cleanup_complete', 'source_guard_after')):
        raise ValueError('Sealed recovery original attempt is not closed')
    validate_now_unix(original.get('now_unix'))
    if (Path(proof['original_state']['path']) == state_path or
            read_build_envelope(state_path) != original or proof['workspace'] != str(workspace) or
            proof['current_state'] != expected or proof['current_build_identity'] != build_identity or
            proof['dump'] != str(dump) or now_unix not in (None, original.get('now_unix'))):
        raise ValueError('Sealed recovery differs from selected state, inputs or source transition')
    def inputs(value):
        return {k:v for k,v in value.items() if k not in ('source', 'production_source', 'now_unix', 'native_generation')}
    if inputs(original) != inputs(expected):
        raise ValueError('Sealed recovery changed ordinary workspace inputs')
    old_identity = proof['original_build_identity']
    if old_identity.get('source') != original.get('source'):
        raise ValueError('Sealed recovery original source differs')
    def build_inputs(value):
        return {k:v for k,v in value.items() if k not in ('source', 'python_tooling', 'native_tool_roles')}
    if build_inputs(old_identity) != build_inputs(build_identity):
        raise ValueError('Sealed recovery changed selected input identities')
    # Source/tooling changes are explicit in the selected proof. Native artifacts
    # and compiler dependencies must still be the actual original qualified roles.
    def compiled_roles(value):
        roles = json.loads(json.dumps(value.get('native_tool_roles')))
        if not isinstance(roles, dict):raise ValueError('Sealed recovery lacks qualified native roles')
        for row in roles.values():
            row.get('dependencies', {}).pop('runtime_source:tools/extraction_cache.py', None)
            row.get('dependencies', {}).pop('extraction_helper', None)
        return roles
    if compiled_roles(old_identity) != compiled_roles(build_identity):
        raise ValueError('Sealed recovery changed qualified native tools')
    native_roles.require_unchanged()
    if native_roles.provenance() != build_identity['native_tool_roles']:
        raise ValueError('Sealed recovery native selection differs')
    # No accepted, partial or published blob output can cross this source boundary.
    for path in (workspace / 'shards', workspace.parent / expected['date'],
                 workspace.parent / (expected['date'] + '.building')):
        if os.path.lexists(path):
            raise ValueError('Sealed recovery requires pre-blob output state')
    raw = expected.get('raw_shards_path')
    if raw is not None:
        raw = external_raw_shards(workspace, raw)
        if any(path.name != RAW_SHARD_OWNER for path in raw.iterdir()):raise ValueError('Sealed recovery has partial raw output')
    root = workspace / 'expander' / '.bundle-expander'
    seal = prepared_metadata(proof['seal'])
    if (Path(proof['seal']['path']) != root / cache.COMPLETED_EXPANDER or
            seal['origin_graph'] != proof['origin_graph']):
        raise ValueError('Sealed recovery selected another compiled origin')
    temporary = state_path.with_suffix('.part')
    if os.path.lexists(temporary):raise ValueError('Unexpected sealed recovery state transaction')
    # The retained bundle role, already compared with its original qualified
    # provenance above, owns the source root used by an ordinary "." graph.
    project_root = old_identity['native_tool_roles'].get('dict-bundle-build', {}).get('source_root')
    cache.finalize_sealed_expander(root, Path(dump), proof['seal']['sha256'], proof['origin_graph'],
                                   helper_transition=proof.get('helper_transition'), project_root=project_root)
    native_roles.require_unchanged()
    prepared_metadata(reference); prepared_metadata(proof['original_state'])
    state = dict(expected, now_unix=original['now_unix'])
    state['native_generation'] = dict(seal_sha256=proof['seal']['sha256'], dump=str(dump),
                                      build_inputs=json.loads(json.dumps(build_identity)))
    temporary = state_path.with_suffix('.part')
    if os.path.lexists(temporary):raise ValueError('Unexpected sealed recovery state transaction')
    created=False
    try:
        with temporary.open('x') as stream:
            created=True
            stream.write(build_envelope_text(state))
        os.replace(temporary, state_path)
    finally:
        if created:temporary.unlink(missing_ok=True)
    return state['now_unix']


WRITER_FIGURE_ROLES = frozenset((*FIGURE_SNAPSHOT_FILES, 'file-metadata'))
WRITER_OBSERVATION_ROLES = frozenset(('figure-sizing', 'figure-sizing-raw'))


def writer_figure_worker_inputs(value, *, state=False):
    """Project only the inputs actually consumed by the sealed worker."""
    result = json.loads(json.dumps(value))
    ignored = ('source', 'production_source', 'now_unix', 'native_generation') if state else ('source', 'python_tooling', 'native_tool_roles', 'retained_runtime_source')
    for name in ignored:
        result.pop(name, None)
    for field, excluded in (('auxiliary_snapshot_sha256', WRITER_OBSERVATION_ROLES),
                            ('auxiliary_capture_sha256', WRITER_FIGURE_ROLES),
                            ('auxiliary_capture_artifact_sha256', WRITER_FIGURE_ROLES)):
        values = result.get(field)
        if not isinstance(values, dict) or not WRITER_FIGURE_ROLES <= set(values):
            raise ValueError('Writer Figure transition lacks the complete selected capture')
        if any(not isinstance(values[name], str) or re.fullmatch(r'[0-9a-f]{64}', values[name]) is None
               for name in WRITER_FIGURE_ROLES):
            raise ValueError('Writer Figure transition has an invalid capture identity')
        if field != 'auxiliary_snapshot_sha256' and len({values[name] for name in WRITER_FIGURE_ROLES}) != 1:
            raise ValueError('Writer Figure transition mixes capture generations')
        for name in excluded:
            values.pop(name)
    return result


def writer_figure_binding(workspace, expected, build_identity, dump, reference, native_roles):
    """Authenticate a selected observation change without changing worker origin."""
    import extraction_cache as cache
    proof = prepared_metadata(reference)
    original = prepared_metadata(proof['original_state'])
    closed = prepared_metadata(proof['original_closure'])
    if not all(closed.get(name) is True for name in ('physical_closure', 'cleanup_complete', 'source_guard_after')):
        raise ValueError('Writer Figure original attempt is not closed')
    configuration = prepared_metadata(proof['original_configuration'])
    result = prepared_metadata(proof['original_result'])
    evidence = closed.get('attempt_evidence', {}).get(proof['original_result']['path'], {})
    if (closed.get('configuration') != proof['original_configuration']
            or proof['original_result'] not in closed.get('attempts', [])
            or evidence.get('result') != proof['original_result']
            or evidence.get('physical_closure') is not True or evidence.get('source_guard_after') is not True
            or result.get('production_started') is not True or result.get('outcome') != 'failed'
            or type(result.get('exit_code')) is not int or result['exit_code'] == 0
            or result.get('edition') != original.get('edition')
            or configuration.get('date') != original.get('date')
            or configuration.get('source', {}).get('fingerprint') != original.get('source')
            or configuration.get('execution_root') != closed.get('execution_root')
            or configuration.get('output') != str(workspace.parent.parent)
            or workspace != Path(configuration['output']) / original.get('edition', '') / (original.get('date', '') + '.shards')):
        raise ValueError('Writer Figure closure does not bind the selected failed workspace')
    from corpus_controller import bound_directory
    if bound_directory(closed['execution_root']['output'], 'Closed Writer Figure output') != workspace.parent.parent:
        raise ValueError('Writer Figure closed output root changed')
    raw = original.get('raw_shards_path')
    if raw is not None:
        raw_root = bound_directory(closed['execution_root']['raw'], 'Closed Writer Figure raw')
        if (configuration.get('raw_shard_root') != str(raw_root)
                or Path(raw) != raw_root / original['edition'] / (original['date'] + '.raw-shards')):
            raise ValueError('Writer Figure closed raw output root changed')
    state_path = workspace / 'state.json'
    if (Path(proof['original_state']['path']) == state_path or proof['workspace'] != str(workspace)
            or proof['dump'] != str(dump) or proof['current_state'] != expected
            or proof['current_build_identity'] != build_identity):
        raise ValueError('Writer Figure transition differs from selected state or inputs')
    validate_now_unix(original.get('now_unix'))
    binding = original.get('native_generation')
    if (not isinstance(binding, dict) or set(binding) != {'seal_sha256', 'dump', 'build_inputs'}
            or binding['dump'] != str(dump)):
        raise ValueError('Writer Figure transition requires an actual completed native generation')
    if writer_figure_worker_inputs(original, state=True) != writer_figure_worker_inputs(expected, state=True):
        raise ValueError('Writer Figure transition changed worker workspace inputs')
    previous = binding['build_inputs']
    original_roles = json.loads(json.dumps(configuration.get('retained_native_roles')))
    if isinstance(original_roles, dict) and 'dict-bundle-build' in original_roles:
        original_roles['dict-bundle-build'].pop('sealed_expander_recovery', None)
    if previous.get('source') != original.get('source') or original_roles != previous.get('native_tool_roles'):
        raise ValueError('Writer Figure original native origin differs from its failed configuration')
    selected = configuration.get('edition_options', {}).get(original['edition'], {})
    staged = selected.get('staged_input_root')
    if staged is None:
        staged_path = workspace / 'input'
    elif isinstance(staged, dict) and set(staged) == {'path', 'device', 'inode', 'uid', 'mode', 'completion'}:
        staged_path = bound_directory({key: value for key, value in staged.items() if key != 'completion'},
                                      'Closed Writer Figure staged input')
        if staged['completion'].get('path') != str(staged_path / '.complete.json'):
            raise ValueError('Writer Figure staged completion identifies another path')
        prepared_metadata(staged['completion'])
    else:
        raise ValueError('Writer Figure failed configuration has invalid staged input custody')
    if selected_staged_dump(staged_path) != Path(dump):
        raise ValueError('Writer Figure failed configuration selects another dump')
    if {name: row.get('sha256') for name, row in selected.get('auxiliary_snapshots', {}).items()} != original.get('auxiliary_snapshot_sha256'):
        raise ValueError('Writer Figure failed configuration selects another input tuple')
    if writer_figure_worker_inputs(previous) != writer_figure_worker_inputs(build_identity):
        raise ValueError('Writer Figure transition changed worker build inputs')
    old_roles = previous.get('native_tool_roles')
    new_roles = build_identity.get('native_tool_roles')
    if (not isinstance(old_roles, dict) or not isinstance(new_roles, dict)
            or set(old_roles) != set(new_roles) or 'dict-blob-build' not in old_roles
            or any(old_roles[name] != new_roles[name] for name in old_roles if name != 'dict-blob-build')):
        raise ValueError('Writer Figure transition changed another native role')
    native_roles.require_unchanged()
    if native_roles.provenance() != new_roles:
        raise ValueError('Writer Figure transition changed qualified roles')
    root = workspace / 'expander' / '.bundle-expander'
    if (Path(proof['seal']['path']) != root / cache.COMPLETED_EXPANDER
            or proof['seal']['sha256'] != binding['seal_sha256']):
        raise ValueError('Writer Figure transition selected another worker seal')
    prepared_metadata(proof['seal'])
    if cache.frozen_runtime_context(root, Path(dump), binding['seal_sha256']) is None:
        raise ValueError('Writer Figure transition worker is not frozen and ready')
    return proof, original, binding


def writer_figure_adopt_workspace(workspace, expected, now_unix, build_identity, dump, reference, native_roles):
    state_path = workspace / 'state.json'
    if state_path.is_symlink() or not state_path.is_file():
        raise ValueError('Unsafe Writer Figure workspace state')
    proof, original, binding = writer_figure_binding(workspace, expected, build_identity, dump, reference, native_roles)
    desired = dict(expected, now_unix=original['now_unix'])
    desired['native_generation'] = dict(binding, writer_figure_transition=reference)
    if now_unix not in (None, original['now_unix']):
        raise ValueError('Writer Figure transition changed build time')
    current = read_build_envelope(state_path)
    if current == desired:
        return current['now_unix']
    if current != original:
        raise ValueError('Writer Figure transition changed original workspace state')
    temporary = state_path.with_suffix('.part')
    if os.path.lexists(temporary):
        raise ValueError('Unexpected Writer Figure state transaction')
    published = workspace.with_name(expected['date'])
    staging = workspace.with_name(expected['date'] + '.building')
    if os.path.lexists(published) or (staging / VERIFIED_MARKER).exists():
        raise ValueError('Writer Figure transition refuses accepted or published output')
    shards = workspace / 'shards'
    if shards.exists():
        if shards.is_symlink() or not shards.is_dir():
            raise ValueError('Unsafe Writer Figure shard output')
        if any(child.name == VERIFIED_MARKER or child.name.endswith('.verified')
               or (child.is_dir() and (child / VERIFIED_MARKER).exists()) for child in shards.iterdir()):
            raise ValueError('Writer Figure transition refuses accepted shard output')
    candidates = [shards, staging, workspace / 'native-blob-tools' / 'bin' / 'dict-blob-build']
    raw = expected.get('raw_shards_path')
    if raw is not None:
        raw = external_raw_shards(workspace, raw)
        candidates.extend(child for child in raw.iterdir() if child.name != RAW_SHARD_OWNER)
    for path in candidates:
        if path.is_dir() and (shard_completion_present(path) or (path / VERIFIED_MARKER).exists()):
            raise ValueError('Writer Figure transition refuses completed output')
        if path == shards and path.is_dir():
            if any(child.is_dir() and shard_completion_present(child) for child in path.iterdir()):
                raise ValueError('Writer Figure transition refuses completed shard output')
    planned = [Path(value) for value in proof['retired_paths']]
    if (len(planned) != len(set(planned)) or any(not path.is_absolute() for path in planned)
            or any(path not in candidates and (raw is None or path.parent != raw or path.name == RAW_SHARD_OWNER)
                   for path in planned)):
        raise ValueError('Writer Figure transition has an invalid retirement inventory')
    archive = workspace.with_name(workspace.name + '.writer-figure-' + proof['original_state']['sha256'][:16])
    journal_path = archive / 'transition.json'
    def stamp(path):
        artifact_path(path)
        info = path.lstat()
        if info.st_uid != os.getuid() or not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)):
            raise ValueError('Unsafe Writer Figure retirement member')
        return [info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_size, info.st_mtime_ns]
    if os.path.lexists(archive):
        if archive.is_symlink() or not archive.is_dir() or archive.stat().st_uid != os.getuid():
            raise ValueError('Unsafe Writer Figure retirement directory')
        journal = read_small_json(journal_path)
        if journal.get('proof') != reference or journal.get('paths') != [str(path) for path in planned]:
            raise ValueError('Writer Figure retirement belongs to another transition')
    else:
        if {path for path in candidates if os.path.lexists(path)} != set(planned):
            raise ValueError('Writer Figure partial output inventory changed')
        rows = [stamp(path) for path in planned]
        if any(row[0] != workspace.stat().st_dev for row in rows):
            raise ValueError('Writer Figure retirement must remain on the workspace filesystem')
        archive.mkdir(mode=0o700)
        journal = dict(proof=reference, paths=[str(path) for path in planned], identities=rows)
        with journal_path.open('x') as stream:
            json.dump(journal, stream, sort_keys=True); stream.write('\n'); stream.flush(); os.fsync(stream.fileno())
    if set(archive.iterdir()) - {journal_path, *(archive / str(index) for index in range(len(planned)))}:
        raise ValueError('Unexpected Writer Figure retirement member')
    # Each rename preserves the failed bytes. A stopped transition resumes only
    # from its exact original inode inventory, before publishing the new state.
    for index, path in enumerate(planned):
        destination = archive / str(index)
        if os.path.lexists(destination):
            if os.path.lexists(path) or stamp(destination) != journal['identities'][index]:
                raise ValueError('Writer Figure retired output changed')
        else:
            if stamp(path) != journal['identities'][index]:
                raise ValueError('Writer Figure output changed before retirement')
            os.rename(path, destination)
            for directory in (path.parent, archive):
                descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
                try: os.fsync(descriptor)
                finally: os.close(descriptor)
    if any(os.path.lexists(path) for path in candidates):
        raise ValueError('Writer Figure output appeared during transition')
    writer_figure_binding(workspace, expected, build_identity, dump, reference, native_roles)
    created = False
    try:
        with temporary.open('x') as stream:
            created = True
            stream.write(build_envelope_text(desired)); stream.flush(); os.fsync(stream.fileno())
        os.replace(temporary, state_path)
        descriptor = os.open(workspace, os.O_RDONLY | os.O_DIRECTORY)
        try: os.fsync(descriptor)
        finally: os.close(descriptor)
    finally:
        if created: temporary.unlink(missing_ok=True)
    return desired['now_unix']


def retained_compilation_source(row, native_roles):
    return retained_compilation_sources(row, native_roles)[1]


def retained_compilation_sources(row, native_roles):
    """Join a closed guard to exact native bytes and recorded helper changes."""
    source = retained_source_manifest(row['source'])
    if source.get('fingerprint', row['source']['sha256']) == row['producer_source']:
        return source, source
    keys = ('compiled_source_authority', 'compilation_recipe', 'actual_emission_result', 'qualification_closure')
    if any(not isinstance(row.get(key), dict) for key in keys):
        raise ValueError('Retained native compilation authority is missing')
    refs = [row[key] for key in keys]
    compiled = retained_source_manifest(refs[0])
    recipe, emitted, closed = [prepared_metadata(ref) for ref in refs[1:]]
    if (recipe.get('source_manifest') != row['source']
            or closed.get('source_manifest') != row['source']
            or recipe.get('native_compilation_source_manifest') != refs[0]
            or closed.get('native_compilation_source_manifest') != refs[0]
            or source.get('native_compilation_origin', refs[0]) != refs[0]
            or compiled.get('fingerprint', refs[0]['sha256']) != row['producer_source']
            or emitted.get('source_authority') != row['compilation_recipe']
            or closed.get('result') != row['actual_emission_result']
            or emitted.get('passed') is not True
            or closed.get('outcome') != 'PASSED-PHYSICALLY-SOURCE-CLOSED'
            or recipe.get('source_head') != source.get('head')):
        raise ValueError('Retained native compilation envelope differs')
    commands = recipe.get('commands', [])
    if (len(commands) != 1 or len(emitted.get('commands', [])) != 1
            or closed.get('commands') != emitted['commands']
            or commands[0].get('argv') != emitted['commands'][0].get('argv')
            or commands[0].get('cwd') != row['source_root']
            or emitted['commands'][0].get('cwd') != row['source_root']
            or emitted['commands'][0].get('returncode') != 0):
        raise ValueError('Retained native compilation command differs')
    argv = commands[0]['argv']
    if argv[:2] != [row['dependencies']['zig']['path'], 'build']:
        raise ValueError('Retained native compilation target differs')
    stop = next((i for i,value in enumerate(argv[2:], 2) if value.startswith('-')), len(argv))
    targets = argv[2:stop]
    if targets not in (['prepare-blob-tools'], ['prepare-captured-writer'], ['prepare-blob-tools', 'cli']):
        raise ValueError('Retained native compilation target differs')
    # These exact native-only targets do not execute the changed orchestration
    # helpers. No cache-report/Python invocation or unknown build option is admitted.
    required = {'-Doptimize=safe', '-Dtarget=x86_64-native', '-Dcpu=baseline',
                '-Dcaptured-source-fingerprint=' + row['producer_source']}
    arguments = argv[stop:]
    seen = set()
    index = 0
    while index < len(arguments):
        value = arguments[index]
        if value in ('--summary', '--search-prefix', '--cache-dir', '--global-cache-dir', '--prefix'):
            if value in seen or index + 1 >= len(arguments):
                raise ValueError('Retained native compilation option differs')
            seen.add(value)
            if value == '--summary' and arguments[index + 1] != 'all':
                raise ValueError('Retained native compilation summary differs')
            index += 2
        elif value in required or value == '-Dtest-optimize=safe' or re.fullmatch(r'-j[1-9][0-9]*', value):
            if value in seen:
                raise ValueError('Duplicate retained native compilation option')
            seen.add(value)
            index += 1
        else:
            raise ValueError('Unreviewed retained native compilation option')
    if not required <= seen:
        raise ValueError('Retained native compilation flags differ')
    def manifest(value):
        files, modes = value['files'], value['modes']
        if (set(files) != set(modes)
                or any(type(mode) is not int or not 0 <= mode <= 0o777 for mode in modes.values())):
            raise ValueError('Retained compilation source membership or modes differ')
        normalized = {}
        for name,descriptor in files.items():
            if (not isinstance(descriptor,dict)
                    or set(descriptor) not in ({'path', 'bytes', 'sha256'}, {'path', 'bytes', 'sha256', 'mode'})
                    or ('mode' in descriptor and descriptor['mode'] != modes[name])):
                raise ValueError('Retained compilation source mode differs')
            normalized[name] = {key: descriptor[key] for key in ('path', 'bytes', 'sha256')}
        return normalized, modes
    files, modes = manifest(compiled)
    final, final_modes = manifest(source)
    if set(files) != set(final) or modes != final_modes:
        raise ValueError('Retained compilation source membership or modes differ')
    bridge = source.get('helper_head_bridge', {}).get('application')
    if bridge is not None:
        applications = [bridge]
    else:
        applications = recipe.get('python_production_bridge')
        if applications != closed.get('python_production_bridge'):
            raise ValueError('Retained helper application authority differs')
        applications = applications if isinstance(applications, list) else [applications]
    if any(files[name] != final[name] for name in files):
        if not applications or any(not isinstance(ref, dict) for ref in applications):
            raise ValueError('Retained helper application authority is missing')
    elif applications == [None]:
        applications = []
    allowed = {
        'tools/build_wiktionaries.py', 'tools/test_build_wiktionaries.py',
        'tools/prepare_figure_metadata.py', 'tools/test_prepare_figure_files.py',
    }
    allowed |= {producer_relative_path(name) for name in allowed}

    def authority(reference, *, relative=False):
        if not isinstance(reference, dict) or set(reference) not in (
                {'path', 'bytes', 'sha256'}, {'path', 'bytes', 'sha256', 'mode'}):
            raise ValueError('Invalid retained qualification descriptor')
        path = Path(reference['path'])
        if '..' in path.parts or path.as_posix() != reference['path']:
            raise ValueError('Unsafe retained qualification path')
        if not path.is_absolute():
            if not relative:
                raise ValueError('Relative retained qualification is not supported')
            path = Path(row['source_root']) / path
        selected = dict(reference, path=str(path))
        if 'mode' in selected and (type(selected['mode']) is not int or
                not 0 <= selected['mode'] <= 0o777 or stat.S_IMODE(path.stat().st_mode) != selected['mode']):
            raise ValueError('Retained qualification mode differs')
        return selected, prepared_metadata({key: selected[key] for key in ('path', 'bytes', 'sha256')})
    for reference in applications:
        application = prepared_metadata(reference)
        refs.append(reference)
        entries = application.get('rows', [])
        names = []
        if not entries:
            raise ValueError('Retained helper application has no source changes')
        # Preserve the qualifications supplied by older active receipts. Native
        # byte equality below never comes from a declared qualification boolean.
        qualified = None
        if 'qualification' in application:
            qualification_ref, qualification = authority(application['qualification'])
            owner_ref, owner = authority(qualification['owner_configuration'], relative=True)
            if (qualification.get('outcome') != 'PASSED-PHYSICALLY-SOURCE-CLOSED'
                    or any(qualification.get(key) is not True for key in ('source_after', 'source_lease_released', 'reaped'))
                    or qualification.get('errors') != 0 or qualification.get('failures') != 0
                    or not isinstance(qualification.get('tests_executed'), int) or qualification['tests_executed'] <= 0
                    or qualification.get('tests_passed') != qualification['tests_executed']):
                raise ValueError('Retained helper application lacks its actual qualification')
            refs.extend([qualification_ref, owner_ref])
            qualified = owner.get('source_refs', [])
        for entry in entries:
            name = entry.get('relative', entry.get('path'))
            before = entry['before']
            after = entry.get('actual_post', entry.get('after'))
            if name not in allowed or name in names or name not in files or not isinstance(after, dict):
                raise ValueError('Retained helper application changed an unreviewed source')
            names.append(name)
            path = str(Path(row['source_root']) / name)
            if (files[name]['path'] != path or final[name]['path'] != path or after.get('path') != path
                    or before.get('path', path) != path
                    or any(before.get(key) != files[name][key] for key in ('bytes', 'sha256'))
                    or before.get('mode') != modes[name] or after.get('mode') != modes[name]):
                raise ValueError('Retained helper application continuity differs')
            if qualified is not None:
                matches = [item for item in qualified
                           if all(item.get(key) == after.get(key) for key in ('bytes', 'sha256', 'mode'))]
                if len(matches) != 1:
                    raise ValueError('Retained helper application endpoints were not qualified')
                refs.append(matches[0])
            files[name] = {key: after[key] for key in ('path', 'bytes', 'sha256')}
    if files != final:
        raise ValueError('Retained native inputs or helper changes differ')
    for reference in [row['source'], *refs]:
        observed = native_roles.bind_input(Path(reference['path']))
        if any(observed[key] != reference[key] for key in ('path', 'bytes', 'sha256')):
            raise ValueError('Retained compilation authority custody differs')
        if 'mode' in reference and observed['mode'] != reference['mode']:
            raise ValueError('Retained compilation authority mode differs')
    return source, compiled


def validate_composite_source_inventory(plan, base, selected, auth_payload):
    """Join a logical compile inventory to the guarded base and exact payloads."""
    if 'source_guard_manifest' not in plan:
        if 'source_payload_files' in plan:
            raise ValueError('Composite source payloads lack their base guard')
        return
    payloads = plan.get('source_payload_files')
    if (plan['source_guard_manifest'] == plan['source_manifest']
            or not isinstance(base, dict) or not isinstance(selected, dict)
            or not isinstance(payloads, dict) or not payloads
            or set(selected) != set(base) | set(payloads)):
        raise ValueError('Composite source inventory or payload membership differs')
    if ('source_member_count' in plan and plan['source_member_count'] != len(selected)) or ('source_guard_member_count' in plan and plan['source_guard_member_count'] != len(base)):
        raise ValueError('Composite source member counts differ')
    roots = {name: source_inventory_key(payloads, name) for name in
             ('build.zig','tools/blob_build.zig','src/encoder/root.zig','src/encoder/blob_root.zig')}
    required = tuple(roots.values())
    if not set(required) <= set(payloads):
        raise ValueError('Composite source lacks its actual selected module roots')
    commands = plan.get('commands')
    root = plan.get('source_root')
    if (not isinstance(commands,list) or len(commands) != 1 or not isinstance(commands[0],dict)
            or not isinstance(root,dict) or not isinstance(root.get('path'),str)):
        raise ValueError('Composite source lacks its actual normal build command')
    argv = commands[0].get('argv'); base_path = root['path']
    if (not isinstance(argv,list) or not all(isinstance(x,str) for x in argv) or len(argv) < 3
            or argv[1] != 'build' or commands[0].get('cwd') != base_path
            or not Path(base_path).is_absolute() or Path(base_path).as_posix() != base_path):
        raise ValueError('Composite source base differs from actual build cwd')
    stop = next((i for i,x in enumerate(argv[2:],2) if x.startswith('-')),len(argv))
    if argv[2:stop] not in (['prepare-blob-tools'],['prepare-captured-writer'],['prepare-blob-tools','cli'],['cli','ffi'],['prepare-captured-writer','cli','ffi'],['prepare-blob-verify'],['prepare-blob-tools','cli','ffi']):
        raise ValueError('Composite build selected another production target')
    if argv.count('--build-file') != 1 or argv.index('--build-file')+1 >= len(argv) or argv[argv.index('--build-file')+1] != payloads['build.zig']['path']:
        raise ValueError('Composite actual build file differs from its payload')
    expected = ['-Dqualified-source-base='+base_path,
        '-Dqualified-writer-root='+payloads[roots['tools/blob_build.zig']]['path'],
        '-Dqualified-encoder-root='+payloads[roots['src/encoder/root.zig']]['path'],
        '-Dqualified-blob-encoder-root='+payloads[roots['src/encoder/blob_root.zig']]['path']]
    if sorted(x for x in argv if x.startswith('-Dqualified-')) != sorted(expected):
        raise ValueError('Composite actual module roots differ from their payloads')
    required_flags = {'-Doptimize=safe','-Dtarget=x86_64-native','-Dcpu=baseline',
        '-Dcaptured-source-fingerprint='+plan['source_manifest']['sha256']}
    seen_flags = set(); index = stop
    while index < len(argv):
        value = argv[index]
        if value in ('--build-file','--summary','--search-prefix','--cache-dir','--global-cache-dir','--prefix'):
            if value in seen_flags or index+1 >= len(argv):
                raise ValueError('Duplicate or incomplete composite build option')
            if value == '--summary' and argv[index+1] != 'all':
                raise ValueError('Composite build summary differs')
            seen_flags.add(value); index += 2
        elif value in required_flags or value in expected or value == '-Dtest-optimize=safe' or (value.startswith('-j') and value[2:].isdigit() and int(value[2:]) > 0):
            if value in seen_flags:
                raise ValueError('Duplicate composite native build option')
            seen_flags.add(value); index += 1
        else:
            raise ValueError('Unreviewed composite native build option')
    if not required_flags | {'--summary','--prefix'} <= seen_flags:
        raise ValueError('Composite native build flags differ')
    paths = set()
    for name in selected:
        if not isinstance(name, str):
            raise ValueError('Unsafe composite source member')
        relative = Path(name)
        if (relative.is_absolute() or '..' in relative.parts
                or relative.as_posix() != name):
            raise ValueError('Unsafe composite source member')
        original, compiled = base.get(name), selected[name]
        if (not isinstance(compiled, dict) or set(compiled) != {'bytes', 'sha256', 'mode'}
                or (original is not None and (not isinstance(original, dict) or set(original) != set(compiled)))):
            raise ValueError('Composite source requires flat private inventories')
        if name not in payloads:
            if original != compiled:
                raise ValueError('Composite source changed outside its payload map')
            continue
        descriptor = payloads[name]
        if (not isinstance(descriptor, dict) or set(descriptor) != {'path', 'bytes', 'sha256', 'mode'}
                or any(descriptor[key] != compiled[key] for key in ('bytes', 'sha256', 'mode'))):
            raise ValueError('Composite source payload does not match compiled bytes')
        path = Path(descriptor['path'])
        if (not path.is_absolute() or '..' in path.parts or path.as_posix() != descriptor['path']
                or descriptor['path'] in paths):
            raise ValueError('Unsafe or duplicate composite source payload path')
        paths.add(descriptor['path'])
        if auth_payload is None:
            continue
        if any(p.is_symlink() for p in (path, *path.parents)):
            raise ValueError('Unsafe composite source payload path')
        before = path.lstat()
        if (not stat.S_ISREG(before.st_mode) or before.st_nlink != 1 or before.st_uid != os.geteuid()
                or stat.S_IMODE(before.st_mode) != descriptor['mode']):
            raise ValueError('Composite source payload mode or ownership differs')
        auth_payload(descriptor)
        after = path.lstat()
        fields = ('st_dev','st_ino','st_mode','st_nlink','st_uid','st_gid','st_size','st_mtime_ns','st_ctime_ns')
        if any(getattr(before,key) != getattr(after,key) for key in fields):
            raise ValueError('Composite source payload changed during authorization')


def initial_sealed_matched_triple(row, native_roles, recipe, closed, source, compiled, *, target):
    """Authenticate the one normal Writer/CLI/Verify install family as a unit."""
    roles = {'writer': ('prepare-captured-writer', 'dict-blob-build', 'tools/blob_build.zig'),
             'cli': ('cli', 'wikidict', 'src/frontend/main.zig'),
             'verify': ('prepare-blob-verify', 'dict-blob-verify', 'tools/blob_verify.zig')}
    roles = {key: (step, name, source_inventory_key(compiled, entry))
             for key, (step, name, entry) in roles.items()}
    selected = [key for key, (step, name, _) in roles.items()
                if step == target and Path(row['artifact']['path']).name == name]
    if len(selected) != 1 or selected[0] not in ('writer', 'verify'):
        raise ValueError('Matched triple requested an unrelated sealed role')
    join_ref = source['matched_role_source_join']
    if (recipe.get('role_source_join') != join_ref or closed.get('role_source_join') != join_ref
            or recipe.get('source_manifest') != row['compiled_source_authority']
            or closed.get('source_manifest') != row['compiled_source_authority']
            or closed.get('source_projection') != recipe.get('canonical_projection')
            or closed.get('source_qualification') != recipe.get('source_qualification')
            or any(closed.get(key) is not True for key in
                   ('normal_roles_emission_passed', 'writer_emission_passed', 'normal_writer_build_completed'))
            or closed.get('errors') != []):
        raise ValueError('Matched triple source or successful emission authority differs')
    join = prepared_metadata(join_ref)
    references = [join_ref, recipe['canonical_projection'], recipe['source_qualification']]
    for reference in references[1:]: prepared_metadata(reference)
    if (join.get('source_manifest') != row['compiled_source_authority']
            or join.get('same_graph_roles') is not True or join.get('wire_source_equal') is not True
            or join.get('new_roles_required') != ['writer', 'cli', 'verify']
            or join.get('artifacts_emitted') is not False
            or join.get('role_roots') != {key:value[2] for key,value in roles.items()}
            or set(join.get('role_members', {})) != set(roles)):
        raise ValueError('Matched triple reached-source membership differs')
    for key, members in join['role_members'].items():
        if (not isinstance(members, dict) or roles[key][2] not in members
                or any(compiled.get(name) != descriptor for name,descriptor in members.items())):
            raise ValueError('Matched triple role does not reach its declared production source')
    # Retained role policies also bind interface-only leaves. Their bytes are
    # checked against the emitted graph without claiming unused imports.
    interface = source.get('interface_only_sources', {})
    if (roles[selected[0]][2] not in row['source_paths']
            or not set(row['source_paths']) <= set(compiled) | set(interface)):
        raise ValueError('Sealed role source or interface authority differs')
    if interface:
        prior_ref = source.get('interface_only_role_binding')
        if not isinstance(prior_ref, dict):
            raise ValueError('Matched triple interface lacks original role authority')
        prior_roles = prepared_metadata(prior_ref)
        prior = prior_roles[roles[selected[0]][1]]
        prior_source_ref = prior['source']
        prior_source = retained_source_manifest(prior_source_ref)
        prior_files = prior_source.get('files', prior_source)
        if (prior.get('previous_role_binding') != row.get('previous_role_binding')
                or prior['source_paths'] != row['source_paths']
                or not set(interface) <= set(retained_inventory_paths(prior_files, RETAINED_NATIVE_ABI_PATHS, optional=True).values())):
            raise ValueError('Matched triple interface changed original role policy')
        for name, descriptor in interface.items():
            if (name in compiled or name not in prior_files
                    or any(descriptor.get(key) != prior_files[name].get(key)
                           for key in ('bytes', 'sha256'))
                    or descriptor.get('mode') != prior_source.get('modes', {}).get(name, prior_files[name].get('mode', 0o644))
                    or native_roles.bind_input(Path(descriptor['path'])) != descriptor):
                raise ValueError('Matched triple interface payload differs from original authority')
            references.append(descriptor)
        references.extend((prior_ref, prior_source_ref))
    wire = join.get('wire_members', {})
    reached = join.get('wire_reached_roles', {})
    required_wire = tuple(source_inventory_key(wire, name) for name in
                          ('src/encoder/presentation_types.zig', 'src/encoder/presentation_codec.zig'))
    if not set(required_wire) <= set(wire) or set(wire) != set(reached):
        raise ValueError('Matched triple has incomplete wire authority')
    for name, descriptor in wire.items():
        actual_roles = [key for key in roles if name in join['role_members'][key]]
        if (compiled.get(name) != descriptor or reached[name] != actual_roles
                or (name in required_wire and set(actual_roles) != set(roles))):
            raise ValueError('Matched triple wire differs across reached roles')
    argv = recipe['argv']
    if (argv[:5] != [row['dependencies']['zig']['path'], 'build',
                    'prepare-captured-writer', 'cli', 'prepare-blob-verify']
            or [value for value in argv if value.startswith('-j')] != ['-j1']
            or argv.count('--prefix') != 1 or argv.index('--prefix') + 1 >= len(argv)):
        raise ValueError('Matched triple command has another target graph')
    prefix = Path(argv[argv.index('--prefix') + 1])
    artifacts = closed.get('installed_artifacts', {})
    expected = recipe.get('expected_install', {})
    if set(artifacts) != set(roles) or set(expected) != set(roles):
        raise ValueError('Matched triple lacks all three installed artifacts')
    for key, (_, name, _) in roles.items():
        descriptor = artifacts[key]
        path = prefix / 'bin' / name
        if (not isinstance(descriptor, dict) or set(descriptor) != {'path','bytes','sha256'}
                or descriptor['path'] != str(path) or expected[key] != str(path)):
            raise ValueError('Matched triple installed artifact location differs')
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o555
                or info.st_nlink != 1 or native_roles.bind_input(path) != dict(descriptor, mode=0o555)):
            raise ValueError('Matched triple installed artifact custody differs')
        references.append(descriptor)
    if row['artifact'] != dict(artifacts[selected[0]], mode=0o555):
        raise ValueError('Sealed role is not the selected actual triple artifact')
    return references


def initial_sealed_phase_reference(reference):
    """Retain an explicit source mode while projecting the metadata API fields."""
    if not isinstance(reference, dict) or set(reference) not in (
            {'path', 'bytes', 'sha256'}, {'path', 'bytes', 'sha256', 'mode'}):
        raise ValueError('Invalid phased metadata descriptor')
    if 'mode' in reference:
        if (type(reference['mode']) is not int or not 0 <= reference['mode'] <= 0o777
                or stat.S_IMODE(Path(reference['path']).stat().st_mode) != reference['mode']):
            raise ValueError('Phased metadata mode changed')
    return {key: reference[key] for key in ('path', 'bytes', 'sha256')}


def initial_sealed_phased_environment(recipe, phases, data_reference):
    environment = recipe['env']
    extra = set(environment) - {'ZIG_GLOBAL_CACHE_DIR'}
    if not extra:
        return
    if extra - {'ZIG_LOCAL_CACHE_DIR', 'WIKIDICT_TEST_FAILURE_OUTPUT_DIR'}:
        raise ValueError('Unreviewed phased Writer environment')
    data = prepared_metadata(initial_sealed_phase_reference(data_reference))
    if data.get('environment') != environment:
        raise ValueError('Phased Writer environment differs from the guarded test data')
    if 'ZIG_LOCAL_CACHE_DIR' in extra:
        cache_path = Path(environment['ZIG_LOCAL_CACHE_DIR'])
        if not cache_path.is_absolute() or '..' in cache_path.parts:
            raise ValueError('Unsafe phased Writer local cache')
        for phase in (phases[0], phases[-1]):
            argv = phase['argv']
            if argv.count('--cache-dir') != 1:
                raise ValueError('Phased Writer requires one explicit local cache per build')
            pos = argv.index('--cache-dir') + 1
            if argv[pos:pos + 1] != [str(cache_path)]:
                raise ValueError('Phased Writer local cache differs from the build command')
    if 'WIKIDICT_TEST_FAILURE_OUTPUT_DIR' in extra:
        controls = Path(recipe['qualification_root']).parent / 'controls'
        if (data.get('output') != str(controls)
                or environment['WIKIDICT_TEST_FAILURE_OUTPUT_DIR'] != str(controls / 'tmp')):
            raise ValueError('Phased Writer failure output differs from the control directory')


def initial_sealed_writer_phases(row, recipe, closed, source, *, target):
    """Select the final Writer in its actual guarded test-then-install command."""
    import shlex
    reference = source['normal_writer_phases']
    phases = prepared_metadata(initial_sealed_phase_reference(reference))
    references = [reference]
    compiled_identity = initial_sealed_phase_reference(row['compiled_source_authority'])
    if (target != 'prepare-captured-writer' or recipe.get('phases') != reference
            or phases.get('tests_before_writer') is not True
            or phases.get('baseline_replayed') is not False
            or type(phases.get('expected_executions')) is not int or phases['expected_executions'] <= 0
            or any(closed.get(key) is not True for key in
                   ('normal_roles_emission_passed', 'writer_emission_passed', 'normal_writer_build_completed', 'focused_native_tests_passed'))
            or closed.get('actual_named_audits') != phases['expected_executions']
            or closed.get('required_named_audits') != phases['expected_executions']
            or closed.get('errors') != []
            or initial_sealed_phase_reference(closed.get('source_manifest')) != compiled_identity
            or initial_sealed_phase_reference(recipe.get('source_manifest')) != compiled_identity
            or closed.get('source_projection') != recipe.get('canonical_projection')
            or closed.get('source_qualification') != recipe.get('source_qualification')):
        raise ValueError('Phased Writer lacks its exact successful qualification')
    selected = phases.get('phases')
    names = ('prepare-tools', 'execute-tools', 'prepare-writer')
    if (not isinstance(selected, list) or len(selected) != 3
            or [phase.get('name') for phase in selected] != list(names)):
        raise ValueError('Phased Writer changed its selected phase order')
    zig = row['dependencies']['zig']['path']
    if (selected[0].get('argv', [])[:3] != [zig, 'build', 'qualification-cache-artifacts']
            or selected[1].get('argv', [])[:4] != ['/usr/bin/python3.14', '-I', '-S', '-B']
            or selected[1]['argv'][-1:] != ['blob_build_tests']
            or selected[2].get('argv', [])[:3] != [zig, 'build', target]):
        raise ValueError('Phased Writer has another executable or target')
    declared = {value['path']: value for value in recipe['source_refs']}
    consume = selected[1]['argv']
    if len(consume) != 8 or consume[4] not in declared:
        raise ValueError('Phased Writer consumer was not guarded')
    references.append(declared[consume[4]])
    try:
        helper, data = [json.loads(value) for value in consume[5:7]]
    except (TypeError, ValueError) as error:
        raise ValueError('Invalid phased Writer consumer inputs') from error
    if data != recipe.get('data'):
        raise ValueError('Phased Writer selected another control input')
    for value in (helper, data):
        if (not isinstance(value, dict) or set(value) not in
                ({'path', 'bytes', 'sha256'}, {'path', 'bytes', 'sha256', 'mode'})
                or any(declared.get(value.get('path'), {}).get(key) != value.get(key)
                       for key in ('path', 'bytes', 'sha256'))):
            raise ValueError('Phased Writer consumer input was not guarded')
        references.append(value)
    if declared.get(reference['path']) != reference:
        # Source guards may omit a documentary mode while preserving bytes.
        actual = declared.get(reference['path'], {})
        if any(actual.get(key) != reference.get(key) for key in ('path', 'bytes', 'sha256')):
            raise ValueError('Writer phases were not guarded by the actual command')
    initial_sealed_phased_environment(recipe, selected, data)
    root = Path(recipe['qualification_root']).parent
    statements = []
    for phase in selected:
        if set(phase) != {'name', 'argv', 'stdout', 'stderr'} or not all(isinstance(arg, str) for arg in phase['argv']):
            raise ValueError('Invalid phased Writer command')
        logs = closed.get('partial_phase_logs', {}).get(phase['name'], {})
        for kind in ('stdout', 'stderr'):
            path = root / (phase['name'] + '.' + kind)
            if phase[kind] != str(path) or logs.get(kind, {}).get('path') != str(path):
                raise ValueError('Phased Writer log has another origin')
            references.append(logs[kind])
        out, err = shlex.quote(phase['stdout']), shlex.quote(phase['stderr'])
        statements.append(f'if {shlex.join(phase["argv"])} > {out} 2> {err}; then cat {out}; cat {err} >&2; else rc=$?; cat {out}; cat {err} >&2; exit "$rc"; fi')
    if recipe.get('argv') != ['/bin/sh', '-ec', '\n'.join(statements)]:
        raise ValueError('Phased Writer actual shell command differs from its selected argv')
    for key in ('canonical_projection', 'source_qualification'):
        prepared_metadata(initial_sealed_phase_reference(recipe[key])); references.append(recipe[key])
    return selected[-1]['argv'], references


def initial_sealed_single_role_start(row, recipe, closed, source, start, native_roles, target):
    """Read the actual standalone role receipts; do not rewrite a legacy receipt."""
    role = source.get('normal_single_role')
    targets = {'writer': ('prepare-captured-writer', 'dict-blob-build'),
               'verify': ('prepare-blob-verify', 'dict-blob-verify')}
    if role not in targets or targets[role] != (target, Path(row['artifact']['path']).name):
        raise ValueError('Standalone role selector differs')
    identity = initial_sealed_phase_reference
    config_ref = closed.get('owner_config')
    config = prepared_metadata(identity(config_ref))
    refs = recipe.get('source_refs')
    required_owner = config.get('required_owner')
    if (not isinstance(refs, list) or len(refs) < 2
            or identity(config.get('input_ref')) != row['compilation_recipe']
            or config.get('output_root') != recipe.get('qualification_root')
            or identity(closed.get('command')) != row['compilation_recipe']
            or not isinstance(required_owner, dict)
            or recipe.get('required_owner', required_owner) != required_owner
            or native_roles.bind_input(Path(required_owner['path'])) != dict(identity(required_owner),
                mode=required_owner.get('mode', stat.S_IMODE(Path(required_owner['path']).stat().st_mode)))):
        raise ValueError('Standalone role owner or command differs')
    if 'source_refs_ref' in start or 'source_refs_ref' in config:
        encoded = json.dumps(refs, sort_keys=True, separators=(',', ':'), ensure_ascii=True).encode()
        if (identity(config.get('source_refs_ref')) != row['compilation_recipe']
                or identity(start.get('source_refs_ref')) != row['compilation_recipe']
                or start.get('source_refs') != refs[:2] or config.get('source_refs') != refs[:2]
                or start.get('source_ref_count') != len(refs)
                or start.get('source_refs_sha256') != hashlib.sha256(encoded).hexdigest()):
            raise ValueError('Standalone compact source authority differs')
    elif start.get('source_refs') != refs or config.get('source_refs') != refs:
        raise ValueError('Standalone full source authority differs')
    if (identity(recipe.get('source_manifest')) != row['compiled_source_authority']
            or identity(closed.get('source_manifest')) != row['compiled_source_authority']
            or closed.get('source_projection') != recipe.get('canonical_projection')
            or closed.get('source_qualification') != recipe.get('qualification')
            or closed.get(role + '_emission_passed') is not True
            or closed.get('normal_writer_build_completed' if role == 'writer' else 'canonical_verify_build_completed') is not True):
        raise ValueError('Standalone emitted role/source authority differs')
    qualification_refs = []
    def collect(value):
        if isinstance(value, dict):
            if {'path','bytes','sha256'} <= set(value):
                qualification_refs.append(value)
            else:
                for item in value.values(): collect(item)
        elif isinstance(value, list):
            for item in value: collect(item)
    collect(recipe['qualification'])
    if not qualification_refs:
        raise ValueError('Standalone qualification references are absent')
    for reference in (recipe['canonical_projection'], *qualification_refs):
        prepared_metadata(identity(reference))
    # Nested qualification ancestry is authenticated by the exact command and
    # successful closure, but is not necessarily a direct compiler input.
    if not any(identity(item) == identity(recipe['canonical_projection']) for item in refs):
        raise ValueError('Standalone projection was not guarded')
    return refs, [config_ref, required_owner, recipe['canonical_projection'], *qualification_refs]


def initial_sealed_single_role_artifact(row, recipe, closed, source, native_roles, prefix):
    role = source['normal_single_role']
    artifact = {key: row['artifact'][key] for key in ('path', 'bytes', 'sha256')}
    installed = closed.get('installed_artifacts', {})
    path = prefix / 'bin' / ('dict-blob-build' if role == 'writer' else 'dict-blob-verify')
    info = path.lstat()
    saved = installed.get('stat')
    current = list(info)
    if (set(installed) != {role, 'stat', 'aliases'} or installed.get('aliases') != {}
            or installed.get(role) != artifact or artifact['path'] != str(path)
            or recipe.get('expected_install') != {role: str(path)}
            or not isinstance(saved, list) or len(saved) != len(current)
            or saved[:7] + saved[8:] != current[:7] + current[8:]
            or row['artifact'].get('mode') != 0o555 or not stat.S_ISREG(info.st_mode)
            or stat.S_IMODE(info.st_mode) != 0o555 or info.st_nlink != 1
            or native_roles.bind_input(path) != dict(artifact, mode=0o555)):
        raise ValueError('Standalone installed artifact or custody differs')
    environment = recipe['env']
    if set(environment) - {'ZIG_GLOBAL_CACHE_DIR', 'TMPDIR'}:
        raise ValueError('Unreviewed standalone role environment')
    if 'TMPDIR' in environment:
        expected = Path(recipe['qualification_root']).parent / 'tmp'
        if environment['TMPDIR'] != str(expected) or not expected.is_absolute() or '..' in expected.parts:
            raise ValueError('Standalone temporary directory escapes its output')


def initial_sealed_direct_writer(row, native_roles, *, target='prepare-captured-writer'):
    """Join one direct normal Writer install to its original guardian receipts."""
    keys = ('compilation_recipe', 'actual_emission_result', 'qualification_closure',
            'source', 'compiled_source_authority')
    references = [row[key] for key in keys]
    recipe, emitted, closed = [prepared_metadata(ref) for ref in references[:3]]
    source, compiled = [retained_source_manifest(ref) for ref in references[3:]]
    single_role = 'normal_single_role' in source
    matched_triple = 'matched_role_source_join' in source
    if single_role and (matched_triple or 'normal_writer_phases' in source):
        raise ValueError('Ambiguous standalone role family')
    merge_only = target == 'prepare-blob-merge'
    phased_writer = 'normal_writer_phases' in source
    reference_identity = initial_sealed_phase_reference if phased_writer or single_role else lambda value: value
    compiled_identity = reference_identity(row['compiled_source_authority'])
    if phased_writer and (merge_only or matched_triple):
        raise ValueError('Phased Writer cannot claim another emission family')
    if merge_only and matched_triple:
        raise ValueError('Merge install cannot claim a Writer triple')
    if (source.get('actual_normal_command') != row['compilation_recipe']
            or source.get('actual_result') != row['actual_emission_result']
            or source.get('actual_closure') != row['qualification_closure']
            or source.get('compiled_source_manifest') != row['compiled_source_authority']
            or source.get('fingerprint') != row['producer_source']
            or row['compiled_source_authority']['sha256'] != row['producer_source']
            or closed.get('result') != row['actual_emission_result']
            or closed.get('outcome') != 'PASSED-PHYSICALLY-SOURCE-CLOSED'
            or not all(closed.get(key) is True for key in (
                'source_after', 'source_lease_released', 'allocation_released',
                'local_proc_absent', 'ps_absent', 'host_namespace_identity_absent'))
            or type(emitted.get('returncode')) is not int or emitted['returncode'] != 0):
        raise ValueError('Direct Writer is not a source-closed successful emission')
    rt = Path(recipe.get('qualification_root', ''))
    if not rt.is_absolute() or rt.as_posix() != str(rt) or '..' in rt.parts:
        raise ValueError('Unsafe direct Writer output root')
    expected_paths = {
        'start': rt / 'direct-runtime01' / 'start.json',
        'owner_result': rt / 'direct-runtime01' / 'owner-result.json',
        'watchdog': rt / 'direct-runtime01' / 'watchdog.json',
        'result': rt / 'result01.json',
    }
    if any(closed.get(key, {}).get('path') != str(path) for key, path in expected_paths.items()):
        raise ValueError('Direct Writer receipts have different execution origins')
    start, owner, watchdog = [prepared_metadata(closed[key]) for key in ('start', 'owner_result', 'watchdog')]
    references.extend(closed[key] for key in ('start', 'owner_result', 'watchdog'))
    resolved_refs = start.get('source_refs')
    if single_role:
        resolved_refs, single_references = initial_sealed_single_role_start(
            row, recipe, closed, source, start, native_roles, target)
        references.extend(single_references)
    elif matched_triple or merge_only or phased_writer:
        config_ref = closed.get('owner_config')
        if not isinstance(config_ref, dict):
            raise ValueError('Matched triple lacks its normal owner configuration')
        config = prepared_metadata(config_ref); references.append(config_ref)
        resolved_refs = recipe.get('source_refs')
        if (reference_identity(config.get('input_ref')) != row['compilation_recipe']
                or reference_identity(config.get('source_refs_ref')) != row['compilation_recipe']
                or reference_identity(start.get('source_refs_ref')) != row['compilation_recipe']
                or not isinstance(resolved_refs, list) or len(resolved_refs) < 2
                or config.get('source_refs') != resolved_refs[:2]
                or start.get('source_refs') != resolved_refs[:2]
                or not isinstance(config.get('required_owner'), dict)
                or config['required_owner'] != recipe.get('required_owner', config['required_owner'])
                or closed.get('selected_owner') != config['required_owner']):
            raise ValueError('Matched triple compact source authority differs')
        encoded_refs = json.dumps(resolved_refs, sort_keys=True, separators=(',', ':'), ensure_ascii=True).encode('utf-8')
        summary = dict(source_ref_count=len(resolved_refs), source_refs_sha256=hashlib.sha256(encoded_refs).hexdigest())
        if any(start.get(key) != value or closed.get(key) != value for key,value in summary.items()):
            raise ValueError('Matched triple source count or digest differs')
        references.append(config['required_owner'])
    if (reference_identity(start.get('input_authority')) != row['compilation_recipe']
            or resolved_refs != recipe.get('source_refs')
            or owner.get('source_after') is not True
            or type(owner.get('returncode')) is not int or owner['returncode'] != 0
            or watchdog.get('child_exit_status') != 0
            or watchdog.get('guardian_exit_status') != 0
            or watchdog.get('runtime_started') is not True
            or watchdog.get('cleanup_complete') is not True
            or watchdog.get('admission_refused') is not False
            or watchdog.get('termination_reason') != 'child_exit'
            or emitted.get('argv') != recipe.get('argv')
            or emitted.get('cwd') != recipe.get('cwd')
            or emitted.get('environment') != recipe.get('env')):
        raise ValueError('Direct Writer command or guarded outcome differs')
    # A transport gap can coexist with known child success and OS absence.
    # It must not become an invented RD reaping receipt.
    if ((closed.get('reaped') is True and (type(closed.get('terminal')) is not int or closed['terminal'] != 0))
            or (closed.get('reaped') is False and closed.get('terminal') is not None)
            or type(closed.get('reaped')) is not bool):
        raise ValueError('Direct Writer transport outcome is inconsistent')
    receipt = closed.get('rd_terminal_receipt')
    receipt_chunk = receipt.get('chunk') if isinstance(receipt, dict) else None
    valid_receipt_chunk = ((type(receipt_chunk) is int and receipt_chunk > 0)
                           or ((phased_writer or single_role) and isinstance(receipt_chunk, str)
                               and re.fullmatch(r'chunk-[1-9][0-9]*', receipt_chunk) is not None))
    if ((closed['reaped'] and (not isinstance(receipt, dict)
                              or type(receipt.get('exit_code')) is not int or receipt['exit_code'] != 0
                              or not valid_receipt_chunk
                              or receipt.get('chunk') != closed.get('reaped_chunk')))
            or (not closed['reaped'] and receipt is not None)):
        raise ValueError('Direct Writer RD receipt differs from its terminal outcome')
    identities = closed.get('identities', [])
    owner_identity = start.get('owner')
    process_identities = [owner_identity,
        dict(pid=watchdog.get('child_pid'), birth=watchdog.get('child_start_time_ticks')),
        dict(pid=watchdog.get('guardian_pid'), birth=watchdog.get('guardian_start_time_ticks'))]
    if any(not isinstance(identity, dict) or set(identity) != {'pid', 'birth'}
           or any(type(identity[key]) is not int or identity[key] <= 0 for key in ('pid', 'birth'))
           or identity not in identities for identity in process_identities):
        raise ValueError('Direct Writer process closure does not cover its actual owner and children')
    argv = recipe['argv']
    if phased_writer:
        argv, phase_references = initial_sealed_writer_phases(row, recipe, closed, source, target=target)
        references.extend(phase_references)
    if matched_triple:
        references.extend(initial_sealed_matched_triple(row, native_roles, recipe, closed, source, compiled, target=target))
    elif target not in (('prepare-captured-writer', 'prepare-blob-verify') if single_role else ('prepare-captured-writer', 'prepare-blob-merge')) or argv[:3] != [row['dependencies']['zig']['path'], 'build', target]:
        raise ValueError('Direct sealed successor requires one Writer target')
    cwd = Path(recipe['cwd'])
    if not cwd.is_absolute() or '..' in cwd.parts:
        raise ValueError('Unsafe direct Writer source root')
    environment = recipe['env']
    if not phased_writer and not single_role and set(environment) - {'ZIG_GLOBAL_CACHE_DIR'}:
        raise ValueError('Unreviewed direct Writer environment')
    if 'ZIG_GLOBAL_CACHE_DIR' in environment and not Path(environment['ZIG_GLOBAL_CACHE_DIR']).is_absolute():
        raise ValueError('Unsafe direct Writer cache')
    required = {'-Doptimize=safe', '-Dtarget=x86_64-native', '-Dcpu=baseline',
                '-Dcaptured-source-fingerprint=' + row['producer_source']}
    seen = set(); prefix = None; build_file = None; index = 5 if matched_triple else 3
    while index < len(argv):
        value = argv[index]
        if value in ('--summary', '--search-prefix', '--cache-dir', '--global-cache-dir', '--prefix') or (merge_only and value == '--build-file'):
            if value in seen or index + 1 >= len(argv):
                raise ValueError('Duplicate or incomplete direct Writer option')
            argument = argv[index + 1]
            if value == '--summary':
                if argument != 'all': raise ValueError('Direct Writer summary differs')
            elif not Path(argument).is_absolute() or '..' in Path(argument).parts:
                raise ValueError('Unsafe direct Writer option path')
            if value == '--prefix': prefix = Path(argument)
            if value == '--build-file': build_file = Path(argument)
            seen.add(value); index += 2
        elif value in required or value == '-Dtest-optimize=safe' or (phased_writer and value == '-Dprepare-test-error-tracing=true') or re.fullmatch(r'-j[1-9][0-9]*', value):
            if value in seen: raise ValueError('Duplicate direct Writer option')
            seen.add(value); index += 1
        else:
            raise ValueError('Unreviewed direct Writer option or target')
    if not required | {'--prefix', '--summary'} <= seen:
        raise ValueError('Direct Writer required options differ')
    artifact = {key: row['artifact'][key] for key in ('path', 'bytes', 'sha256')}
    if single_role:
        initial_sealed_single_role_artifact(row, recipe, closed, source, native_roles, prefix)
    elif merge_only or phased_writer:
        role_key = 'merge' if merge_only else 'writer'
        path = prefix / 'bin' / ('dict-blob-merge' if merge_only else 'dict-blob-build')
        info = path.lstat()
        stored_stat = closed.get('installed_artifact_stats', {}).get(role_key)
        current_stat = list(info)
        if ((merge_only and closed.get('normal_merge_emission_passed') is not True) or closed.get('errors') != []
                or reference_identity(closed.get('source_manifest')) != compiled_identity
                or reference_identity(recipe.get('source_manifest')) != compiled_identity
                or closed.get('installed_artifacts') != {role_key: artifact}
                or recipe.get('expected_install') != {role_key: str(path)}
                or artifact['path'] != str(path) or row['artifact'].get('mode') != 0o555
                or not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o555 or info.st_nlink != 1
                or not isinstance(stored_stat, list) or len(stored_stat) != len(current_stat)
                or stored_stat[:7] + stored_stat[8:] != current_stat[:7] + current_stat[8:]
                or [value for value in argv if value.startswith('-j')] != ['-j1']):
            raise ValueError('Direct Merge installed artifact or successful emission differs')
        if merge_only and (build_file is None or not build_file.is_relative_to(cwd) or build_file.relative_to(cwd).as_posix() not in compiled):
            raise ValueError('Direct Merge build graph is not in its guarded source manifest')
    elif not matched_triple and (closed.get('artifact') != artifact or artifact['path'] != str(prefix / 'bin' / 'dict-blob-build')):
        raise ValueError('Direct Writer installed artifact differs')
    declared = {item['path']: item for item in resolved_refs}
    if len(declared) != len(resolved_refs):
        raise ValueError('Duplicate direct Writer source authority')
    manifest_ref = row['compiled_source_authority']
    if reference_identity(declared.get(manifest_ref['path'])) != compiled_identity:
        raise ValueError('Direct Writer did not guard its source manifest')
    entry_point = 'tools/blob_merge.zig' if merge_only else 'tools/blob_verify.zig' if (matched_triple or single_role) and target == 'prepare-blob-verify' else 'tools/blob_build.zig'
    entry_point = source_inventory_key(compiled, entry_point)
    if entry_point not in compiled or entry_point not in row['source_paths']:
        raise ValueError('Direct role source does not contain its production entry point')
    resolved_files = source.get('resolved_compiled_source_files', compiled)
    if (set(resolved_files) != set(compiled)
            or (resolved_files != compiled and source.get('compiled_aliases_documentary_only') is not True)):
        raise ValueError('Direct target resolved source membership differs')
    for name, descriptor in compiled.items():
        relative = Path(name)
        guarded = declared.get(descriptor.get('path'))
        if (relative.is_absolute() or '..' in relative.parts or relative.as_posix() != name
                or set(descriptor) != {'path', 'bytes', 'sha256', 'mode'}
                or type(descriptor['mode']) is not int
                or not 0 <= descriptor['mode'] <= 0o777
                or not isinstance(guarded, dict)
                or set(guarded) not in ({'path', 'bytes', 'sha256'}, {'path', 'bytes', 'sha256', 'mode'})
                or any(guarded[key] != descriptor[key] for key in ('path', 'bytes', 'sha256'))
                or guarded.get('mode', descriptor['mode']) != descriptor['mode']):
            raise ValueError('Direct Writer compiled source is not guarded')
        if single_role:
            resolved = resolved_files[name]
            if (not isinstance(resolved, dict) or set(resolved) != set(descriptor)
                    or any(resolved[key] != descriptor[key] for key in ('bytes','sha256','mode'))):
                raise ValueError('Standalone historical source descriptor differs')
            # The successful source-after closure authenticates original full
            # compiler facts, including guards unrelated to this role. Only the
            # selected role projection is a current execution dependency.
            continue
        # This receipt family keeps the canonical role root while compiling a
        # sparse view. Bind the actual command root to every declared member,
        # including aliases, rather than treating the fingerprint flag as proof.
        try:
            same_source = (cwd / relative).resolve(strict=True) == Path(descriptor['path']).resolve(strict=True)
        except OSError as error:
            raise ValueError('Direct Writer source view is unavailable') from error
        resolved = resolved_files[name]
        if (not isinstance(resolved, dict) or set(resolved) != set(descriptor)
                or any(resolved[key] != descriptor[key] for key in ('bytes', 'sha256', 'mode'))
                or Path(resolved['path']) != Path(descriptor['path']).resolve(strict=True)
                or not same_source or native_roles.bind_input(Path(resolved['path'])) != resolved):
            raise ValueError('Direct target command source view differs from its guarded regular payload')
    if single_role:
        payloads = row.get('source_payload_files', {})
        if set(payloads) != set(row['source_paths']):
            raise ValueError('Standalone role payload projection differs')
        for name, descriptor in payloads.items():
            expected = compiled.get(name, source.get('interface_only_sources', {}).get(name))
            if (not isinstance(expected, dict) or set(descriptor) != {'path','bytes','sha256','mode'}
                    or any(descriptor[key] != expected.get(key) for key in ('bytes','sha256','mode'))
                    or native_roles.bind_input(Path(descriptor['path'])) != descriptor):
                raise ValueError('Standalone current source payload differs')
    interface = source.get('interface_only_sources', {})
    if (set(interface) & set(compiled)
            or source.get('interface_only_not_claimed_as_compiler_reads') is not True
            or source.get('files') != dict(resolved_files, **interface)
            or not set(row['source_paths']) <= set(source['files'])):
        raise ValueError('Direct Writer source/interface membership differs')
    references.extend(emitted[key] for key in ('stdout', 'stderr'))
    for reference in references:
        observed = native_roles.bind_input(Path(reference['path']))
        if any(observed[key] != reference[key] for key in ('path', 'bytes', 'sha256')):
            raise ValueError('Direct Writer authority changed')
    if native_roles.bind_input(Path(row['artifact']['path'])) != row['artifact']:
        raise ValueError('Direct Writer binary changed')
    native_roles.require_unchanged()
    return argv, references


def initial_sealed_target_emission(row, native_roles, *, target, full_graph=False):
    """Authenticate one actual successful install target; never promote the graph verdict."""
    references = [row[key] for key in ('compilation_recipe', 'actual_emission_result', 'qualification_closure', 'source')]
    recipe, emitted, closed = [prepared_metadata(reference) for reference in references[:3]]
    source = retained_source_manifest(row['source'])
    if 'argv' in recipe and 'actual_normal_command' in source:
        allowed_targets = ('prepare-captured-writer', 'prepare-blob-verify') if ('matched_role_source_join' in source or 'normal_single_role' in source) else ('prepare-captured-writer', 'prepare-blob-merge')
        if target not in allowed_targets or full_graph:
            raise ValueError('Direct guardian successor has an unrelated target')
        return initial_sealed_direct_writer(row, native_roles, target=target)
    retained_compilation_source(row, native_roles)
    guard_reference = recipe.get('source_guard_manifest', row['source'])
    composite = 'source_guard_manifest' in recipe
    if composite:
        base_source = retained_source_manifest(guard_reference)
        if (source.get('head') is not None or closed.get('source_guard_manifest') != guard_reference
                or closed.get('source_payload_files') != recipe.get('source_payload_files')):
            raise ValueError('Composite source closure differs from its guarded payloads')
        # A proven closed emission retains immutable source facts. Source paths
        # are not execution inputs after its complete physical guard closes.
        validate_composite_source_inventory(recipe, base_source, source, None)
        projected = {name:value for name,value in recipe['source_payload_files'].items() if name in row['source_paths']}
        if row.get('source_payload_files', {}) != projected:
            raise ValueError('Composite role payload projection differs from its actual compilation')
        if 'source_path_view' in recipe:
            if closed.get('source_path_view') != recipe['source_path_view']:
                raise ValueError('Composite closed path-view authority differs')
            prepared_metadata(recipe['source_path_view'])
            references.append(recipe['source_path_view'])
        references.append(guard_reference)
    elif 'source_payload_files' in recipe or 'source_guard_manifest' in closed:
        raise ValueError('Incomplete composite source authority')
    source_head = source.get('head')
    if source_head is None:
        binding_reference = recipe.get('private_source_binding')
        baseline_reference = recipe.get('baseline_source_manifest')
        if ('files' in source or 'head' in source
                or not isinstance(binding_reference, dict)
                or not isinstance(baseline_reference, dict)):
            raise ValueError('Initial sealed private source authority is missing')
        binding = prepared_metadata(binding_reference)
        baseline = prepared_metadata(baseline_reference)
        identity = binding.get('source_identity')
        source_head = baseline.get('head')
        if (closed.get('private_source_binding') != binding_reference
                or binding.get('private_manifest') != guard_reference
                or binding.get('canonical_source') != baseline_reference
                or binding.get('source_path') != row['source_root']
                or binding.get('canonical_source_changed') is not False
                or not isinstance(identity, dict)
                or recipe.get('source_root') != dict(identity, path=row['source_root'])
                or not isinstance(source_head, str)
                or re.fullmatch('[0-9a-f]{40}', source_head) is None):
            raise ValueError('Initial sealed private source authority differs')
        references.extend((binding_reference, baseline_reference))
    commands = emitted.get('commands', [])
    if (len(commands) != 1 or len(recipe.get('commands', [])) != 1
            or closed.get('commands') != commands or closed.get('result') != row['actual_emission_result']
            or emitted.get('source_authority') != row['compilation_recipe']
            or recipe.get('source_manifest') != row['source'] or closed.get('source_manifest') != row['source']
            or recipe.get('source_head') != source_head
            or any(closed.get(key) is not True for key in ('source_after', 'whole_source_guard_after',
                'source_lease_released', 'allocation_released', 'reaped', 'local_proc_absent'))):
        raise ValueError('Initial sealed target lacks its actual closed source/command authority')
    command, declared = commands[0], recipe['commands'][0]
    argv = command['argv']
    if (argv != declared['argv'] or command['cwd'] != declared['cwd'] or command['status'] != 'exited'
            or argv[:2] != [row['dependencies']['zig']['path'], 'build']
            or command['cwd'] != row['source_root'] or argv.count('--summary') != 1
            or argv[argv.index('--summary') + 1] != 'all' or argv.count('--prefix') != 1):
        raise ValueError('Initial sealed target command differs')
    targets = []
    for value in argv[2:]:
        if value.startswith('-'): break
        targets.append(value)
    writer_consumer_graph = (target == 'prepare-captured-writer'
                             and targets == ['prepare-captured-writer', 'cli', 'ffi'])
    if (not targets or len(targets) != len(set(targets)) or target not in targets
            or (not full_graph and targets != [target] and not writer_consumer_graph)):
        raise ValueError('Initial sealed target was not requested exactly once')
    failed = command.get('returncode') != 0
    if (type(command.get('returncode')) is not int
            or emitted.get('passed') is not (not failed)
            or closed.get('outcome') != ('FAILED' if failed else 'PASSED')+'-PHYSICALLY-SOURCE-CLOSED'
            or (failed and (closed.get('full_native_pass') is not False or closed.get('full_graph_passed') is not False))):
        raise ValueError('Initial sealed target graph verdict differs')
    fingerprint = '-Dcaptured-source-fingerprint=' + row['producer_source']
    if ([arg for arg in argv if arg.startswith('-Dcaptured-source-fingerprint=')] != [fingerprint]
            or '-Doptimize=safe' not in argv or '-Dtarget=x86_64-native' not in argv or '-Dcpu=baseline' not in argv):
        raise ValueError('Initial sealed target source/optimization flags differ')
    prefix = Path(argv[argv.index('--prefix') + 1])
    role = Path(row['artifact']['path']).name
    allowed_roles = {'prepare-blob-tools': BLOB_TOOL_NAMES, 'prepare-captured-writer': ('dict-blob-build',),
                     'prepare-blob-verify': ('dict-blob-verify',),
                     'prepare-bundle-driver': ('dict-bundle-build',)}
    if role not in allowed_roles.get(target, ()):
        raise ValueError('Initial sealed target has another role')
    if Path(row['artifact']['path']) != prefix / 'bin' / role:
        raise ValueError('Initial sealed target installed another artifact')
    stderr = command.get('stderr')
    if not isinstance(stderr, dict) or set(stderr) != {'path', 'bytes', 'sha256'}:
        raise ValueError('Initial sealed target lacks its complete saved summary')
    observed = native_roles.bind_input(Path(stderr['path']))
    if any(observed[key] != stderr[key] for key in ('path', 'bytes', 'sha256')):
        raise ValueError('Initial sealed target summary changed')
    text = Path(stderr['path']).read_text()
    summaries = list(re.finditer(r'^Build Summary: (\d+)/(\d+) steps succeeded(?: \((\d+) failed\))?\s*$', text, re.MULTILINE))
    if (len(summaries) != 1
            or (int(summaries[0].group(3) or 0) > 0) is not failed):
        raise ValueError('Initial sealed target summary is ambiguous')
    summary = text[summaries[0].end():]
    top = re.findall(r'^([a-z][a-z-]*) (success|failure|transitive failure)(?:[^\n]*)$', summary, re.MULTILINE)
    if (len(top) != len(targets) or {name for name,_ in top} != set(targets)
            or len(dict(top)) != len(top) or dict(top).get(target) != 'success'
            or (not failed and any(status != 'success' for _,status in top))):
        raise ValueError('Initial sealed target has a failed or missing requested target')
    start = re.search(r'^' + re.escape(target) + r' success[^\n]*\n', summary, re.MULTILINE)
    if start is None:
        raise ValueError('Initial sealed target is absent')
    end = re.search(r'^[a-z][a-z-]* (?:success|failure|transitive failure)', summary[start.end():], re.MULTILINE)
    block = summary[start.end():start.end()+end.start()] if end is not None else summary[start.end():]
    if re.search(r'^\s*\+- install ' + role + r' success\s*$', block, re.MULTILINE) is None:
        raise ValueError('Initial sealed install did not succeed')
    production = closed.get('production_roles')
    prepared = closed.get('prepared_artifacts')
    if production is not None or prepared is not None:
        # Both existing closure schemas authenticate actual production outputs;
        # successful requested targets never promote unrelated test verdicts.
        key = {'dict-blob-build':'writer', 'dict-blob-merge':'merge',
               'dict-blob-verify':'verify', 'dict-bundle-build':'driver'}[role]
        if production is not None and prepared is not None:
            raise ValueError('Ambiguous closed production artifact schema')
        artifacts=production if production is not None else prepared
        captured=artifacts.get(key) if isinstance(artifacts,dict) else None
        if (not isinstance(captured,dict)
                or dict(captured.get('reference',{}),mode=captured.get('mode')) != row['artifact']):
            raise ValueError('Initial sealed target lacks its closed production artifact')
        if production is not None:
            if (closed.get('emission_pass') is not True or captured.get('successful_graph_target') is not True
                    or captured.get('source_manifest') != row['source']):
                raise ValueError('Initial sealed target lacks its successful production observation')
            origin_reference=captured['origin_configuration']
        else:
            if failed or closed.get('production_roles_passed') is not True or prepared!=emitted.get('artifacts'):
                raise ValueError('Prepared production artifacts lack a successful complete emission')
            origin_reference=closed.get('owner_configuration')
        origin = prepared_metadata(origin_reference)
        if (closed.get('owner_configuration') != origin_reference
                or origin.get('bindings',{}).get('INPUT_REF') != row['compilation_recipe']):
            raise ValueError('Initial sealed production artifact configuration differs')
        path = Path(row['artifact']['path']); info = path.stat()
        observed_stamp = dict(device=info.st_dev,inode=info.st_ino,mode=stat.S_IMODE(info.st_mode),
            mtime_ns=info.st_mtime_ns,ctime_ns=info.st_ctime_ns,nlink=info.st_nlink)
        if any(captured.get(name) != value for name,value in observed_stamp.items()):
            raise ValueError('Initial sealed production artifact custody differs')
        references.append(origin_reference)
    elif full_graph:
        # Historical post-closure observations retain their original authority.

        # Consume its existing post-closure actual-native/source handoff instead.
        handoff_reference = row.get('qualified_source_handoff')
        if not isinstance(handoff_reference,dict):
            raise ValueError('Initial sealed Writer target lacks its actual artifact observation')
        handoff = prepared_metadata(handoff_reference)
        origin = handoff.get('origin',{})
        if (handoff.get('full_native_pass') is not False
                or origin.get('source_head') != source.get('head')
                or origin.get('source_fingerprint') != row['producer_source']
                or handoff.get('artifacts',{}).get(role) != row['artifact']):
            raise ValueError('Initial sealed Writer target artifact observation differs')
        for origin_key,row_key in (('result','actual_emission_result'),('closure','qualification_closure')):
            descriptor = origin.get(origin_key)
            if (not isinstance(descriptor,dict) or set(descriptor) != {'path','bytes','sha256','mode'}
                    or {key:descriptor[key] for key in ('path','bytes','sha256')} != row[row_key]
                    or native_roles.bind_input(Path(descriptor['path'])) != descriptor):
                raise ValueError('Initial sealed Writer artifact origin descriptor differs')
        references.append(handoff_reference)
    else:
        artifact = emitted.get('artifacts',{}).get(role)
        if (not isinstance(artifact,dict) or not isinstance(artifact.get('reference'),dict)
                or dict(artifact['reference'],mode=artifact.get('mode')) != row['artifact']):
            raise ValueError('Initial sealed driver target artifact observation differs')
    observed = native_roles.bind_input(Path(row['artifact']['path']))
    if observed != row['artifact']:
        raise ValueError('Initial sealed target artifact bytes or mode changed')
    native_roles.require_unchanged()
    return argv, [*references, stderr]


def initial_sealed_blob_successor(original, native_roles):
    """Resume a closed worker with current blob tools; never execute its old driver."""
    import copy
    import extraction_cache as cache
    current = native_roles.records
    old_driver, driver = [copy.deepcopy(value['dict-bundle-build']) for value in (original,current)]
    old_driver['dependencies'].pop('extraction_helper',None)
    live = driver['dependencies'].pop('extraction_helper',None)
    if (old_driver != driver or not isinstance(live,dict)
            or Path(live['path']) != Path(cache.__file__).absolute()
            or native_roles.bind_input(Path(live['path'])) != live):
        raise ValueError('Initial sealed execution changed its original unused driver or live helper')
    allowed = {'artifact','source','producer_source','compiled_source_authority','source_payload_files',
        'source_payload_git','source_root','compilation_recipe','actual_emission_result','qualification_closure',
        'qualification_scope','previous_role_binding','source_paths'}
    references = []
    for name in BLOB_TOOL_NAMES:
        before, after = original[name], current[name]
        if name in ('dict-blob-merge','dict-blob-verify') and after == before:
            # These already-authenticated roles retain their original emission,
            # source projection and artifact. They still join the ABI check below.
            continue
        if not {'previous_role_binding','compilation_recipe','actual_emission_result','qualification_closure'} <= set(after):
            raise ValueError('Initial sealed successor selected different native roles without closed emission authority')
        if ({k:v for k,v in before.items() if k not in allowed} !=
                {k:v for k,v in after.items() if k not in allowed}
                or prepared_metadata(after['previous_role_binding']) != original):
            raise ValueError('Initial sealed blob successor changed native dependencies or role policy')
        # Each role retains its own closed emission; compatibility is checked
        # through the exact interface identities below.
        recipe = prepared_metadata(after['compilation_recipe'])
        commands = recipe.get('commands', [])
        writer_only = (name == 'dict-blob-build' and (
            (len(commands) == 1 and 'prepare-captured-writer' in commands[0].get('argv', []))
            or recipe.get('argv', [])[:3] == [after['dependencies']['zig']['path'], 'build', 'prepare-captured-writer']
            or ('phases' in recipe and recipe.get('argv', [])[:2] == ['/bin/sh', '-ec'])))
        verify_only = (name == 'dict-blob-verify' and (
            recipe.get('argv', [])[:3] == [after['dependencies']['zig']['path'], 'build', 'prepare-blob-verify']
            or (len(commands) == 1 and 'prepare-blob-verify' in commands[0].get('argv', []))
            or recipe.get('argv', [])[2:5] == ['prepare-captured-writer', 'cli', 'prepare-blob-verify']))
        merge_only = (name == 'dict-blob-merge' and recipe.get('argv', [])[:3] ==
                      [after['dependencies']['zig']['path'], 'build', 'prepare-blob-merge'])
        target = 'prepare-captured-writer' if writer_only else 'prepare-blob-verify' if verify_only else 'prepare-blob-merge' if merge_only else 'prepare-blob-tools'
        _, target_references = initial_sealed_target_emission(after,native_roles,target=target,full_graph=not(writer_only or verify_only or merge_only))
        references.extend([after['previous_role_binding'],*target_references])
        source = retained_source_manifest(after['source']); inventory = source.get('files',source)
        if after['source_paths'] != before['source_paths']:
            compiled = (retained_source_manifest(after['compiled_source_authority'])
                        if 'compiled_source_authority' in after else source)
            require_retained_role_projection(name, after['source_paths'], inventory, compiled, full=True)
        for relative in after['source_paths']:
            identity = (dict(inventory[relative], mode=source.get('modes',{}).get(relative,inventory[relative].get('mode',0o644)))
                        if 'source_guard_manifest' in recipe else native_roles.compilation_identity(after,relative))
            if (any(identity[key] != inventory[relative][key] for key in ('bytes','sha256'))
                    or identity['mode'] != source.get('modes',{}).get(relative,inventory[relative].get('mode',0o644))):
                raise ValueError('Initial sealed blob successor compiled payload changed')
    for interface,members,paths in RETAINED_NATIVE_ROLE_ABI_INTERFACES:
        identities = []
        for name in members:
            source = retained_source_manifest(current[name]['source']); inventory = source.get('files',source)
            identities.append({path:(inventory[path]['bytes'],inventory[path]['sha256']) for path in paths})
        if any(value != identities[0] for value in identities[1:]):
            raise ValueError('Initial sealed blob successor changed '+interface+' ABI')
    for reference in references:
        actual = native_roles.bind_input(Path(reference['path']))
        if any(actual[key] != reference[key] for key in ('path','bytes','sha256')):
            raise ValueError('Initial sealed blob successor authority changed')
    native_roles.require_unchanged()


def initial_sealed_role_successor(original, native_roles):
    """Keep the closed worker's origin while authenticating a later blob-stage emission."""
    current = native_roles.records
    import copy
    drivers = [copy.deepcopy(value.get('dict-bundle-build')) for value in (original,current)]
    if all(isinstance(value,dict) and isinstance(value.get('dependencies'),dict) for value in drivers):
        for value in drivers:value['dependencies'].pop('extraction_helper',None)
        if drivers[0] == drivers[1] and any(original.get(name) != current.get(name) for name in BLOB_TOOL_NAMES):
            if set(original) != set(RETAINED_NATIVE_ROLE_NAMES) or set(current) != set(original):
                raise ValueError('Initial sealed execution role membership differs')
            return initial_sealed_blob_successor(original,native_roles)
    if (set(original) != set(RETAINED_NATIVE_ROLE_NAMES) or set(current) != set(original)
            or any(current[name] != original[name] for name in ('dict-blob-merge','dict-blob-verify'))):
        raise ValueError('Initial sealed successor changed a retained role')
    allowed = {'artifact','source','producer_source','compiled_source_authority','source_payload_files',
               'compilation_recipe','actual_emission_result','qualification_closure','qualified_source_handoff',
               'qualification_scope','previous_role_binding','dependencies','embedded_writer'}
    writer, driver = current['dict-blob-build'], current['dict-bundle-build']
    if any(not {'previous_role_binding','compilation_recipe','actual_emission_result','qualification_closure'} <= set(row) for row in (writer,driver)):
        raise ValueError('Initial sealed successor selected different native roles without closed emission authority')
    authority_keys = ('compilation_recipe','actual_emission_result','qualification_closure','source')
    split_targets = any(writer[key] != driver[key] for key in authority_keys)
    if split_targets: allowed.add('source_payload_git')
    for name in ('dict-blob-build','dict-bundle-build'):
        before, after = original[name], current[name]
        if {k:v for k,v in before.items() if k not in allowed} != {k:v for k,v in after.items() if k not in allowed}:
            raise ValueError('Initial sealed successor changed role policy')
        if 'previous_role_binding' not in after:
            raise ValueError('Initial sealed successor lacks its original role binding')
        if prepared_metadata(after['previous_role_binding']) != original:
            raise ValueError('Initial sealed successor names another original role map')
        old_source, new_source = retained_source_manifest(before['source']), retained_source_manifest(after['source'])
        old_inventory, new_inventory = old_source.get('files',old_source), new_source.get('files',new_source)
        required = set(after['source_paths']) if name == 'dict-bundle-build' else {
            path for _,members,paths in RETAINED_NATIVE_ROLE_ABI_INTERFACES if name in members for path in paths}
        old_paths = retained_inventory_paths(old_inventory, required)
        new_paths = retained_inventory_paths(new_inventory, required)
        for path in required:
            old_path, new_path = old_paths[path], new_paths[path]
            if (old_inventory[old_path] == new_inventory[new_path]
                    and old_source.get('modes',{}).get(old_path) == new_source.get('modes',{}).get(new_path)):
                continue
            if not split_targets or name != 'dict-bundle-build' or producer_relative_path(path) != producer_relative_path('tools/extraction_cache.py'):
                raise ValueError('Initial sealed successor changed source ABI or driver policy')
            # The closed worker's producer policy is immutable. Only the separately
            # authenticated imported helper may have moved to a qualified successor.
            import extraction_cache as selected_helper
            old_policy = before['dependencies'].get('runtime_source:tools/extraction_cache.py')
            live = after['dependencies'].get('extraction_helper')
            compiled_helper = native_roles.compilation_identity(before,old_path)
            if (old_policy != after['dependencies'].get('runtime_source:tools/extraction_cache.py')
                    or not isinstance(old_policy,dict) or not isinstance(live,dict)
                    or any(old_inventory[old_path][key] != compiled_helper[key] for key in ('bytes','sha256'))
                    or compiled_helper['mode'] != old_source.get('modes',{}).get(old_path,old_inventory[old_path].get('mode',0o644))
                    or any(new_inventory[new_path][key] != live[key] for key in ('bytes','sha256'))
                    or Path(live['path']).resolve() != Path(selected_helper.__file__).resolve()
                    or native_roles.bind_input(Path(live['path'])) != live):
                raise ValueError('Initial sealed successor changed original helper policy or live helper')
    if writer['dependencies'] != original['dict-blob-build']['dependencies']:
        raise ValueError('Initial sealed successor changed Writer native dependencies')
    omitted = {'blobs','pipeline_paths','extraction_helper'}
    if ({k:v for k,v in driver['dependencies'].items() if k not in omitted} !=
            {k:v for k,v in original['dict-bundle-build']['dependencies'].items() if k not in omitted}
            or driver.get('embedded_writer') != writer['artifact']
            or driver['dependencies'].get('blobs') != writer['artifact']):
        raise ValueError('Initial sealed successor changed retained native dependencies')
    if split_targets:
        _, writer_references = initial_sealed_target_emission(writer, native_roles,
            target='prepare-blob-tools', full_graph=True)
        argv, driver_references = initial_sealed_target_emission(driver, native_roles,
            target='prepare-bundle-driver')
        references = [*writer_references, *driver_references]
        for row in (writer,driver):
            source = retained_source_manifest(row['source']); inventory = source.get('files',source)
            for path in row['source_paths']:
                identity = native_roles.compilation_identity(row,path)
                if (any(identity[key] != inventory[path][key] for key in ('bytes','sha256'))
                        or identity['mode'] != source.get('modes',{}).get(path,inventory[path].get('mode',0o644))):
                    raise ValueError('Initial sealed target compiled payload custody differs')
    else:
        references = [writer[key] for key in ('compilation_recipe','actual_emission_result','qualification_closure','source')]
        if any(driver[key] != writer[key] for key in ('compilation_recipe','actual_emission_result','qualification_closure','source')):
            raise ValueError('Initial sealed successor has split emission authority')
        recipe, emitted, closed, source = [prepared_metadata(row) for row in references]
        if (closed.get('outcome') != 'PASSED-PHYSICALLY-SOURCE-CLOSED'
                or not all(closed.get(k) is True for k in ('passed','source_after','whole_source_guard_after','source_lease_released','allocation_released','writer_retained_driver_emission_passed'))
                or closed.get('result') != writer['actual_emission_result'] or not emitted.get('passed')
                or emitted.get('source_authority') != writer['compilation_recipe']
                or recipe.get('source_manifest') != writer['source'] or closed.get('source_manifest') != writer['source']
                or recipe.get('source_head') != source.get('head')
                or closed.get('commands') != emitted.get('commands')
                or len(emitted.get('commands',[])) != 2):
            raise ValueError('Initial sealed successor emission is not independently closed')
        for index,(name,target) in enumerate((('dict-blob-build','prepare-captured-writer'),('dict-bundle-build','prepare-bundle-driver'))):
            row=emitted['commands'][index]; command=recipe['commands'][index]; artifact=emitted['artifacts'][name]
            if (row.get('returncode') != 0 or row['argv'] != command['argv'] or row['cwd'] != command['cwd']
                    or row['argv'][1:3] != ['build',target] or row['argv'][0] != writer['dependencies']['zig']['path']
                    or dict(artifact['reference'],mode=artifact['mode']) != current[name]['artifact']):
                raise ValueError('Initial sealed successor emitted another artifact or graph')
        argv=emitted['commands'][1]['argv']
    for option,key in (('worker-object','worker_object'),('value-leaf-bc','value_leaf_bc'),('worker-main-c','worker_main_c'),('modules','modules'),('llvm','llvm'),('blobs','blobs')):
        prefix='-Dbundle-driver-'+option+'='
        if [arg for arg in argv if arg.startswith(prefix)] != [prefix+driver['dependencies'][key]['path']]:
            raise ValueError('Initial sealed successor lacks exact retained driver arguments')
    pipeline=driver['dependencies']['pipeline_paths']
    observed=native_roles.bind_input(Path(pipeline['path']))
    if observed != pipeline:
        raise ValueError('Initial sealed successor pipeline metadata changed')
    pattern=r'^pub const ([a-z_]+): \[\]const u8 = ("[^"\n]*");$'
    text=Path(pipeline['path']).read_text()
    options=re.findall(pattern,text,re.MULTILINE)
    expected={key:driver['dependencies'][key]['path'] for key in ('worker_object','value_leaf_bc','worker_main_c','modules','llvm','blobs','zig')}
    expected.update(clang='clang',project_root='.')
    if (re.sub(pattern,'',text,flags=re.MULTILINE).strip() or len(options)!=len(expected)
            or {key:json.loads(value) for key,value in options}!=expected):
        raise ValueError('Initial sealed successor pipeline paths differ')
    for reference in references:
        observed=native_roles.bind_input(Path(reference['path']))
        if any(observed[k] != reference[k] for k in ('path','bytes','sha256')):
            raise ValueError('Initial sealed successor authority changed')


def initial_sealed_context_options(selected, native_roles, *, root=None, seal_reference=None, original_dump=None):
    """Retain the exact existing custody authorities selected for this worker."""
    options = {}
    references = []
    for name in ('snapshot_metadata_refresh', 'metadata_custody_refresh', 'extraction_metadata_refresh'):
        if name in selected:
            reference = selected[name]
            options[name] = prepared_metadata(reference)
            references.append(reference)
    if 'extraction_metadata_refresh' in options:
        if any(name in selected for name in ('file_metadata_provider_update', 'sitelinks_provider_update')):
            raise ValueError('Initial extraction custody cannot mix Provider updates')
        references.append(options['extraction_metadata_refresh']['cache_manifest'])
    if 'metadata_custody_refresh' in options:
        if any(name in selected for name in ('file_metadata_provider_update', 'sitelinks_provider_update')):
            raise ValueError('Initial metadata custody cannot mix Provider updates')
        receipt = options['metadata_custody_refresh']
        operation = prepared_metadata(receipt['operation'])
        native = prepared_metadata(receipt['native_validation'])
        references.extend([receipt['operation'], receipt['native_validation'],
                           operation['observations'], operation['source_manifest'], native['compatibility']])
        if operation.get('output_manifest') is not None:
            references.append(operation['output_manifest'])
    for reference in references:
        observed = native_roles.bind_input(Path(reference['path']))
        if any(observed[key] != reference[key] for key in ('path', 'bytes', 'sha256')):
            raise ValueError('Initial metadata custody authority changed')
    if 'restored_indexes' in selected:
        import extraction_cache as cache
        if root is None or seal_reference is None:
            raise ValueError('Restored indexes require their original prepared context')
        if any(name in selected for name in ('file_metadata_provider_update', 'sitelinks_provider_update', 'extraction_metadata_refresh')):
            raise ValueError('Restored indexes cannot mix Provider or extraction refresh')
        reference = selected['restored_indexes']
        selection = prepared_metadata(reference)
        binding = cache.restored_index_binding(root, selection, seal_reference['sha256'],
            previous=getattr(native_roles, '_restored_index_binding', None))
        for item in (reference, selection['cache_manifest']):
            observed = native_roles.bind_input(Path(item['path']))
            if any(observed[key] != item[key] for key in ('path', 'bytes', 'sha256')):
                raise ValueError('Restored index authority changed')
        seal = prepared_metadata(seal_reference)
        assets = {name: (size, digest) for name, size, digest in seal['identity']['assets']}
        # The binding has already hashed each unique inode. Carry both names in
        # the ordinary dispatch readset without a second corpus-sized read.
        for filename, custody in binding[4]:
            path = Path(filename)
            if path.name not in cache.RESTORED_INDEX_NAMES:
                native_roles.bind_input(path)
                continue
            stamp = custody[0][0]
            identity = dict(path=str(path), bytes=assets[path.name][0], sha256=assets[path.name][1], mode=stat.S_IMODE(stamp[2]))
            if path in native_roles.inputs and (native_roles.inputs[path] != stamp
                    or native_roles.input_identities[path] != identity):
                raise ValueError('Restored index differs from an existing input binding')
            native_roles.inputs[path] = stamp
            native_roles.input_identities[path] = identity
        cache._require_restored_indexes(binding, Path(root), seal_reference['sha256'])
        native_roles._restored_index_binding = binding
        options['restored_indexes'] = binding
    if 'restored_dump' in selected:
        import extraction_cache as cache
        if root is None or seal_reference is None or original_dump is None:
            raise ValueError('Restored dump requires its original prepared context')
        binding = cache.restored_dump_binding(root, selected['restored_dump'], seal_reference['sha256'],
            previous=getattr(native_roles, '_restored_dump_binding', None), restored_indexes=options.get('restored_indexes'))
        source = json.loads(binding[3]); restored = json.loads(binding[6])
        if (original_dump['path'] != source['path']
                or original_dump['bytes'] != restored['bytes']
                or original_dump['sha256'] != restored['sha256']):
            raise ValueError('Restored dump differs from its original preparation')
        # Carry the freshly authenticated physical input through the existing
        # parent/child dispatch readset; do not hash the same dump a second time.
        path = Path(binding[1]); stamp = binding[4]
        identity = dict(path=str(path), bytes=stamp[3], sha256=restored['sha256'], mode=stat.S_IMODE(stamp[2]))
        if path in native_roles.inputs and (native_roles.inputs[path] != stamp
                or native_roles.input_identities[path] != identity):
            raise ValueError('Restored dump differs from an existing input binding')
        native_roles.inputs[path] = stamp
        native_roles.input_identities[path] = identity
        native_roles._restored_dump_binding = binding
        options['restored_dump'] = binding
    return options


def require_initial_custody_inputs(options, auxiliary_snapshots, build_identity):
    """A failed known event can restore only its original selected complete tuple."""
    receipt = options.get('metadata_custody_refresh')
    if receipt is None:
        return
    operation = prepared_metadata(receipt['operation'])
    observations = prepared_metadata(operation['observations'])
    if observations.get('operation') != 'materialize-complete':
        return
    failed = operation.get('outcome') == 'FAILED-PHYSICALLY-SOURCE-CLOSED'
    source = operation['source_manifest']
    allowed = {Path(source['path']).parent:source}
    if not failed:
        output = operation['output_manifest']
        allowed[Path(output['path']).parent] = output
    paths = {}
    for name in (*FIGURE_SNAPSHOT_FILES, 'file-metadata'):
        path = Path((auxiliary_snapshots or {}).get(name, ''))
        if not path.is_absolute():
            raise ValueError('Initial known custody requires its complete selected Figure tuple')
        paths[name] = path.resolve(strict=True)
    roots = {path.parent for path in paths.values()}
    if len(roots) != 1 or next(iter(roots)) not in allowed:
        raise ValueError('Failed metadata custody cannot adopt another Figure output')
    selected = allowed[next(iter(roots))]
    manifests = build_identity.get('auxiliary_capture_sha256', {})
    if any(manifests.get(name) != selected['sha256'] for name in paths):
        raise ValueError('Initial known custody selected another Figure manifest')


def initial_sealed_generation(reference, native_roles):
    """Read a selected closed direct preparation, without inventing old shard state."""
    selected = prepared_metadata(reference)
    if (not {'preparation_result','preparation_closure'} <= set(selected)
            or not set(selected) <= {'preparation_result','preparation_closure','snapshot_metadata_refresh','metadata_custody_refresh','extraction_metadata_refresh','file_metadata_provider_update','sitelinks_provider_update','restored_dump','restored_indexes'}):
        raise ValueError('Invalid initial sealed generation selection')
    if 'file_metadata_provider_update' in selected and 'sitelinks_provider_update' in selected:
        raise ValueError('Mixed initial Provider update families')
    result = prepared_metadata(selected['preparation_result'])
    closed = prepared_metadata(selected['preparation_closure'])
    plan = prepared_metadata(result['input_authority'])
    if (not all(result.get(k) is True for k in ('passed', 'source_after', 'inputs_after'))
            or result.get('pages_executed') != 0 or result.get('whole_dictionary') is not False
            or result.get('native_generation_state_created') is not False
            or closed.get('outcome') != 'PASSED-PHYSICALLY-SOURCE-CLOSED'
            or not all(closed.get(k) is True for k in ('source_after', 'source_lease_released', 'allocation_released'))
            or closed.get('pages_executed') != 0
            or closed.get('native_generation_state_created') is not False
            or closed.get('preparation_result') != selected['preparation_result']
            or plan['roles'] != result['role_map']
            or result.get('installed_tools') != closed.get('installed_tools')):
        raise ValueError('Initial sealed preparation is not independently closed')
    original_roles = prepared_metadata(plan['roles'])
    # The dedicated imported helper is live Python, not compiled producer
    # policy. Keep every original runtime_source/ABI/artifact field exact.
    import copy
    comparisons = [copy.deepcopy(value) for value in (original_roles,native_roles.records)]
    for value in comparisons:
        value['dict-bundle-build']['dependencies'].pop('extraction_helper',None)
    if comparisons[0] != comparisons[1]:
        initial_sealed_role_successor(original_roles, native_roles)
    workspace = Path(plan['workspace'])
    if (not workspace.is_absolute() or workspace.resolve() != workspace
            or any(p.is_symlink() for p in (workspace, *workspace.parents))
            or not workspace.is_dir() or plan['repository'] != str(PROJECT)):
        raise ValueError('Unsafe initial sealed workspace')
    root = workspace / 'expander' / '.bundle-expander'
    for key, name in (('completed_expander_seal', '.completed-expander.json'),
                      ('worker', 'dict-bundle-expander'), ('metadata', 'lua-program.meta'),
                      ('source_receipt', 'extraction-source.json')):
        if (result[key] != closed.get(key) or result[key]['path'] != str(root / name)):
            raise ValueError('Initial sealed preparation changed its output origin')
    if result['expander'] != str(root):
        raise ValueError('Initial sealed preparation selected another expander')
    native_roles.require_unchanged()
    return selected, result, plan, workspace


def initial_page_language_providers(plan, expected, build_identity, snapshots, providers, native_roles):
    """Join selected capture companions to the exact closed native input authority."""
    names={'page-language.raw.json','page-language.html'} & set(providers)
    names={name for name in names if providers[name] is not None}
    if not names:return {}
    path=Path((snapshots or {}).get('page-language',''))
    if not path.is_absolute():raise ValueError('Initial sealed page-language capture is not selected')
    capture=validated_auxiliary_capture('page-language',path,expected['edition'],expected['date'])
    if capture is None:raise ValueError('Initial sealed page-language capture is not validated')
    manifest,inventory=capture
    manifests,artifacts=_project_auxiliary_capture_identities({'page-language':(*capture,auxiliary_manifest_filename('page-language',path))})
    if (manifest['output_sha256']!=build_identity.get('auxiliary_snapshot_sha256',{}).get('page-language')
            or manifest['namespace_registry_sha256']!=build_identity.get('auxiliary_snapshot_sha256',{}).get('namespace-registry')
            or any(identity.get('auxiliary_capture_sha256',{}).get('page-language')!=manifests['page-language']
                   or identity.get('auxiliary_capture_artifact_sha256',{}).get('page-language')!=artifacts['page-language']
                   for identity in (expected,build_identity))):
        raise ValueError('Initial sealed page-language capture identity differs')
    # Every selected member, including the manifest and logical snapshot, must
    # already be declared by the independently closed preparation at this path.
    for filename,digest in inventory.items():
        member=path.with_name(filename)
        observed=native_roles.bind_input(member)
        descriptor={key:observed[key] for key in ('path','bytes','sha256')}
        if (observed['sha256']!=digest or
                sum(row==descriptor for row in plan.get('inputs',[]))!=1):
            raise ValueError('Initial sealed page-language member is not a closed preparation input')
    result={}
    for name in names:
        row=manifest['artifacts'].get(name)
        if row is None or providers[name]!=[row['bytes'],row['sha256']]:
            raise ValueError('Initial sealed page-language provider differs from capture')
        result[name]=row['sha256']
    return result


def initial_external_writer_language(hashes, providers):
    """True only for a selected Writer capture and three sealed absent Providers."""
    if 'page-language' not in (hashes or {}):
        return False
    return all(name in providers and providers[name] is None for name in
               ('page-language.json', 'page-language.raw.json', 'page-language.html'))


def initial_sealed_worker_hashes(hashes, providers):
    """Keep sealed worker Providers distinct from the selected Writer Book."""
    result = dict(hashes or {})
    sealed_book = providers.get('figure-page-observations.json')
    if sealed_book is None:
        result.pop('figure-page-observations', None)
    elif 'figure-page-observations' in result:
        result['figure-page-observations'] = sealed_book[1]
    if initial_external_writer_language(result, providers):
        result.pop('page-language')
    return result


def initial_sealed_writer_book(expected, build_identity, snapshots, providers, native_roles):
    hashes = build_identity.get('auxiliary_snapshot_sha256', {})
    if 'figure-page-observations' not in hashes:
        return dict(hashes)
    path = Path((snapshots or {}).get('figure-page-observations', ''))
    if not path.is_absolute():
        raise ValueError('Initial Writer Book is not explicitly selected')
    capture = validated_auxiliary_capture('figure-page-observations', path, expected['edition'], expected['date'])
    if capture is None:
        raise ValueError('Initial Writer Book lacks validated capture authority')
    manifest, inventory = capture
    manifest_name = auxiliary_manifest_filename('figure-page-observations', path)
    if manifest_name not in inventory:
        raise ValueError('Initial Writer Book lacks its capture manifest')
    manifests, artifacts = _project_auxiliary_capture_identities({
        'figure-page-observations': (manifest, inventory, manifest_name)})
    for identity in (expected, build_identity):
        if (manifest['output_sha256'] != identity.get('auxiliary_snapshot_sha256', {}).get('figure-page-observations')
                or manifest['namespace_registry_sha256'] != identity.get('auxiliary_snapshot_sha256', {}).get('namespace-registry')
                or identity.get('auxiliary_capture_sha256', {}).get('figure-page-observations') != manifests['figure-page-observations']
                or identity.get('auxiliary_capture_artifact_sha256', {}).get('figure-page-observations') != artifacts['figure-page-observations']):
            raise ValueError('Initial Writer Book capture identity differs')
    for filename, digest in inventory.items():
        relative = Path(filename)
        if relative.is_absolute() or any(part in ('.', '..') for part in relative.parts):
            raise ValueError('Initial Writer Book capture escapes its package')
        if native_roles.bind_input(path.parent / relative)['sha256'] != digest:
            raise ValueError('Initial Writer Book capture bytes changed')
    observed = native_roles.bind_input(path)
    if observed['sha256'] != hashes['figure-page-observations']:
        raise ValueError('Initial Writer Book snapshot differs')
    book = prepared_metadata({key: observed[key] for key in ('path', 'bytes', 'sha256')})
    if (book.get('wiki') != expected['edition'] or book.get('date') != expected['date']
            or book.get('namespace_sha256') != hashes.get('namespace-registry')
            or book.get('defaults_sha256') != hashes.get('figure-siteinfo')):
        raise ValueError('Initial Writer Book namespace or site authority differs')
    native_roles.require_unchanged()
    return initial_sealed_worker_hashes(hashes, providers)


def initial_sealed_writer_inputs(expected, build_identity, snapshots, providers, native_roles):
    """Authenticate explicit Writer-only inputs without rewriting a sealed worker."""
    hashes = initial_sealed_writer_book(expected, build_identity, snapshots, providers, native_roles)
    selected = build_identity.get('auxiliary_snapshot_sha256', {}).get('page-language')
    if selected is None:
        return hashes
    sealed = providers.get('page-language.json')
    if sealed is not None and sealed[1] == selected:
        return hashes  # Existing closed preparation/companion checks still apply.
    if not initial_external_writer_language(build_identity.get('auxiliary_snapshot_sha256'), providers):
        raise ValueError('External Writer language snapshot cannot replace sealed language Providers')
    path = Path((snapshots or {}).get('page-language', ''))
    if not path.is_absolute():
        raise ValueError('External Writer language snapshot is not explicitly selected')
    capture = validated_auxiliary_capture('page-language', path, expected['edition'], expected['date'])
    if capture is None:
        raise ValueError('External Writer language snapshot lacks validated capture authority')
    manifest, inventory = capture
    manifest_name = auxiliary_manifest_filename('page-language', path)
    if manifest_name not in inventory:
        raise ValueError('External Writer language snapshot lacks its capture manifest')
    manifests, artifacts = _project_auxiliary_capture_identities({'page-language': (manifest, inventory, manifest_name)})
    for identity in (expected, build_identity):
        if (manifest['output_sha256'] != identity.get('auxiliary_snapshot_sha256', {}).get('page-language')
                or manifest['namespace_registry_sha256'] != identity.get('auxiliary_snapshot_sha256', {}).get('namespace-registry')
                or identity.get('auxiliary_capture_sha256', {}).get('page-language') != manifests['page-language']
                or identity.get('auxiliary_capture_artifact_sha256', {}).get('page-language') != artifacts['page-language']):
            raise ValueError('External Writer language capture identity differs')
    for filename, digest in inventory.items():
        relative = Path(filename)
        if relative.is_absolute() or any(part in ('.', '..') for part in relative.parts):
            raise ValueError('External Writer language capture escapes its package')
        if native_roles.bind_input(path.parent / relative)['sha256'] != digest:
            raise ValueError('External Writer language capture bytes changed')
    if native_roles.bind_input(path)['sha256'] != selected:
        raise ValueError('External Writer language snapshot differs')
    native_roles.require_unchanged()
    hashes.pop('page-language', None)
    return hashes


def initial_sealed_writer_snapshot_args(initial_reference, closed_whole, snapshots, providers=None):
    """Keep the established Book route; external language requires sealed absence."""
    result = []
    if (closed_whole is not None or
            (initial_reference is not None and 'figure-page-observations' in (snapshots or {}))):
        result += ['--figure-page-observations-snapshot', str(snapshots['figure-page-observations'])]
    if (initial_reference is not None and
            initial_external_writer_language(snapshots, providers or {})):
        result += ['--page-language-snapshot', str(snapshots['page-language'])]
    return result


def initial_sealed_input_inventory(workspace, plan, seal, native_roles, *, build_identity=None, auxiliary_snapshots=None):
    """Authenticate co-located preparation inputs against their original seal.

    These are read-only inputs, never a second source of output authority.
    Cache receipts must agree with the linked generation before their exact
    nested inventory can belong to the retained preparation.
    """
    import extraction_cache as cache
    workspace = Path(workspace)
    allowed = set()
    providers = seal['identity']['providers']
    def regular(path):
        path = Path(path)
        if (not path.is_relative_to(workspace) or path == workspace
                or any(p.is_symlink() for p in (path, *path.parents))):
            raise ValueError('Unsafe initial sealed input path')
        st = path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid():
            raise ValueError('Unsafe initial sealed input file')
        return st
    def content(path, expected):
        before = regular(path)
        stamp = lambda st: (st.st_dev, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
        if ([before.st_size, sha256_file(path)] != list(expected)
                or stamp(before) != stamp(regular(path))):
            raise ValueError('Initial sealed input bytes changed: ' + str(path))
        allowed.add(Path(path))
    # The original preparation may have copied complete capture receipts next
    # to a Provider. Bind each companion through that same normal capture
    # validator and the selected ordinary capture hashes, never its filename.
    arguments = plan['expander_args']
    for name, source in (auxiliary_snapshots or {}).items():
        flag = '--' + name + '-snapshot'
        positions = [i for i, arg in enumerate(arguments) if arg == flag]
        # A Writer-only capture or a later replacement need not appear in the
        # original expander arguments. It contributes no owned workspace files.
        if not positions and not any(arg.startswith(flag + '=') for arg in arguments):
            continue
        if (len(positions) != 1 or positions[0] + 1 >= len(arguments)
                or any(arg.startswith(flag + '=') for arg in arguments)):
            raise ValueError('Initial sealed Provider lacks its original argument')
        target = Path(arguments[positions[0] + 1])
        if not target.is_relative_to(workspace):
            continue
        descriptor = providers.get(auxiliary_snapshot_filename(name))
        if descriptor is None:
            raise ValueError('Initial sealed capture has no sealed Provider')
        # A captured API response can be normalized before becoming a native
        # Provider (notably site-info). Authenticate the original argv input
        # here; initial_sealed_writer_inputs owns the source-to-Provider join.
        source = Path(source)
        source_digest = (build_identity or {}).get('auxiliary_snapshot_sha256', {}).get(name)
        if not isinstance(source_digest, str):
            raise ValueError('Initial sealed capture lacks its ordinary input binding')
        content(target, [source.stat().st_size, source_digest])
        capture = validated_auxiliary_capture(name, Path(source))
        if capture is None:
            continue
        _, members = capture
        if (build_identity is None
                or members[auxiliary_manifest_filename(name, Path(source))]
                    != build_identity.get('auxiliary_capture_sha256', {}).get(name)
                or auxiliary_artifact_digest(members)
                    != build_identity.get('auxiliary_capture_artifact_sha256', {}).get(name)):
            raise ValueError('Initial sealed capture differs from original ordinary inputs')
        for member, digest in members.items():
            relative = Path(member)
            if relative.is_absolute() or '..' in relative.parts:
                raise ValueError('Unsafe initial sealed capture member')
            original = Path(source).parent / relative
            content(target.parent / relative, [original.stat().st_size, digest])
    # Other co-located Provider inputs retain their precise sealed bytes.
    for name, descriptor in providers.items():
        path = workspace / name
        if os.path.lexists(path) and path not in allowed:
            if descriptor is None or Path(name).name != name:
                raise ValueError('Unexpected initial sealed Provider input')
            content(path, descriptor)
    def original_selection():
        selection = prepared_metadata({k: plan['selection'][k] for k in ('path', 'bytes', 'sha256')})
        manifest = prepared_metadata({k: selection['manifest'][k] for k in ('path', 'bytes', 'sha256')})
        return selection, manifest
    staged_selection = None
    dump = Path(plan['dump']['path'])
    if dump.is_relative_to(workspace):
        stage = dump.parent
        if stage != workspace / 'input' or dump.name != 'pages.xml.zst':
            raise ValueError('Unexpected initial sealed staged input location')
        staged_selection = original_selection()
        _, manifest = staged_selection
        parts = [row for row in manifest['files'] if row['name'].endswith('.xml.bz2')]
        staged, stamps = validated_staged_dump(parts, stage)
        if ([staged['dump_sha256'], staged['index_sha256']] != seal['identity']['verified_input']
                or staged['dump_sha256'] != plan['dump']['sha256']):
            raise ValueError('Initial sealed stage differs from original source')
        allowed.update(stamps)
        args = plan['expander_args']
        flag = '--extraction-cache-root'
        if args.count(flag) != 1 or any(arg.startswith(flag + '=') for arg in args):
            raise ValueError('Initial sealed extraction cache lacks original argument')
        index = args.index(flag)
        if index + 1 == len(args) or args[index + 1] != str(stage / 'extraction-cache'):
            raise ValueError('Initial sealed extraction cache location differs')
        cache_root = stage / 'extraction-cache'
        dependencies = native_roles.records['dict-bundle-build']['dependencies']
        expected = cache.identity(Path(dependencies['modules']['path']), *seal['identity']['verified_input'],
            providers['namespace-registry.tsv'][1],
            None if providers.get('transclusion-redirects.tsv') is None else providers['transclusion-redirects.tsv'][1],
            None if providers.get('page-redirects.tsv') is None else providers['page-redirects.tsv'][1])
        key = hashlib.sha256(json.dumps(expected, sort_keys=True).encode()).hexdigest()
        generation = cache_root / key
        marker = generation / '.complete.json'
        regular(marker)
        names = []
        if not cache.validate(generation, expected, validated_names=names):
            raise ValueError('Initial sealed extraction cache changed')
        assets = {name: [size, digest] for name, size, digest in seal['identity']['assets']}
        for name in names:
            if name not in assets:
                raise ValueError('Initial sealed extraction cache has an unsealed asset')
            content(generation / name, assets[name])
        allowed.add(marker)
        linked = seal['link']
        entries = list(cache.object_entries(linked['object_inputs']['identity']))
        if [name for name, _ in entries] != [row[0] for row in linked['ordered_objects']]:
            raise ValueError('Initial sealed object order differs')
        for (_, identity), (_, size, digest) in zip(entries, linked['ordered_objects']):
            directory = cache.object_cache_path(cache_root, identity)
            receipt = directory / '.complete.json'
            regular(receipt)
            record = cache.read_marker(receipt)
            if (not isinstance(record, dict)
                    or record.get('provenance') != linked['object_inputs']['provenance']
                    or cache.validated_object(directory, identity) != [size, digest]):
                raise ValueError('Initial sealed cached object differs from original link')
            allowed.update((receipt, directory / 'object.o'))
    # The preparation also owns these normal SQL-derived Provider receipts.
    # Their source identities and output checks mirror the existing cache
    # hit contracts; neither helper is allowed to regenerate a missing file.
    def original_source_digest(name):
        source = producer_source_path(native_roles.records['dict-bundle-build']['source_root'], 'tools/' + name)
        refs = [row for row in plan.get('inputs', []) if row.get('path') == str(source)]
        if len(refs) != 1 or any(p.is_symlink() for p in (source, *source.parents)):
            raise ValueError('Initial derived input lacks its original generator')
        row = refs[0]
        before = source.stat()
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid()
                or before.st_size != row['bytes'] or sha256_file(source) != row['sha256']
                or (before.st_dev, before.st_ino, before.st_mtime_ns, before.st_ctime_ns)
                    != tuple(getattr(source.stat(), key) for key in ('st_dev','st_ino','st_mtime_ns','st_ctime_ns'))):
            raise ValueError('Initial derived input generator changed')
        return row['sha256']
    def proof_json(path):
        before = regular(path)
        if before.st_size > 1024 * 1024:
            raise ValueError('Oversized initial derived input receipt')
        raw = path.read_bytes()
        after = regular(path)
        if ((before.st_dev,before.st_ino,before.st_size,before.st_mtime_ns,before.st_ctime_ns)
                != (after.st_dev,after.st_ino,after.st_size,after.st_mtime_ns,after.st_ctime_ns)):
            raise ValueError('Initial derived input receipt changed')
        return json.loads(raw)
    for field, provider, folder, receipt_name in (
            ('page_links','wikibase-page-links.tsv','derived-page-links','complete.json'),
            ('page_redirects','page-redirects.tsv','derived-page-redirects','page-redirects.provenance.json')):
        descriptor = plan.get(field)
        if not isinstance(descriptor,dict) or not Path(descriptor['path']).is_relative_to(workspace):
            continue
        target = workspace / folder / provider
        if (descriptor['path'] != str(target)
                or [descriptor['bytes'],descriptor['sha256']] != providers.get(provider)):
            raise ValueError('Initial derived input differs from original sealed Provider')
        content(target, providers[provider])
        receipt = target.with_name(receipt_name)
        record = proof_json(receipt)
        if field == 'page_links':
            selection, manifest = staged_selection if staged_selection is not None else original_selection()
            import prepare_wikibase_page_links as links
            wiki,date = manifest['files'][0]['wiki'],manifest['files'][0]['date']
            rows = [row for row in manifest['files'] if row['name'] == wiki+'-'+date+'-page_props.sql.gz']
            if len(rows) != 1:
                raise ValueError('Initial page links lack their original SQL selection')
            source = Path(selection['downloads']) / wiki / date / rows[0]['name']
            before = source.stat()
            with source.open('rb') as stream:
                source_sha1 = hashlib.file_digest(stream,'sha1').hexdigest()
            after = source.stat()
            if (before.st_size != rows[0]['size'] or source_sha1 != rows[0]['sha1']
                    or (before.st_dev,before.st_ino,before.st_mtime_ns,before.st_ctime_ns)
                        != (after.st_dev,after.st_ino,after.st_mtime_ns,after.st_ctime_ns)):
                raise ValueError('Initial page-link SQL input changed')
            supplement = (auxiliary_snapshots or {}).get('wikibase-page-links')
            supplement_manifest = links.validate_snapshot(supplement,wiki,date) if supplement is not None else None
            expected_identity = dict(schema=links.SCHEMA,
                source={key:rows[0][key] for key in links.SOURCE_FIELDS},
                generator_sha256=original_source_digest('prepare_wikibase_page_links.py'),
                parser_sha256=original_source_digest('category_tree_snapshot.py'),
                namespace_registry_sha256=providers['namespace-registry.tsv'][1],
                supplement_artifacts=links.capture_artifacts(supplement,supplement_manifest) if supplement is not None else None)
            raw = target.read_bytes()
            parsed = links.read_wire(raw)
            if (record.get('input_identity') != expected_identity
                    or record.get('output_sha256') != descriptor['sha256']
                    or record.get('output_bytes') != len(raw) or record.get('row_count') != len(parsed)):
                raise ValueError('Initial page-link receipt differs from original inputs')
        else:
            import prepare_page_redirects as redirects
            identity = (build_identity or {}).get('derived_page_redirects')
            if (not isinstance(identity,dict)
                    or identity.get('generator_sha256') != original_source_digest('prepare_page_redirects.py')
                    or identity.get('parser_sha256') != original_source_digest('category_tree_snapshot.py')
                    or record.get('identity') != identity
                    or record.get('output') != redirects.validate_wire(target,identity)):
                raise ValueError('Initial redirect receipt differs from original inputs')
        allowed.add(receipt)
    directories = set()
    for path in allowed:
        directories.update(p for p in path.parents if p != workspace and p.is_relative_to(workspace))
    found = {}
    for path in allowed | directories:
        st = path.lstat()
        if (path.is_symlink() or st.st_uid != os.geteuid()
                or (not stat.S_ISDIR(st.st_mode) if path in directories else not stat.S_ISREG(st.st_mode))):
            raise ValueError('Unsafe initial sealed input inventory')
        found[str(path)] = (st.st_dev, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
    for directory in directories:
        if set(directory.iterdir()) != {p for p in allowed | directories if p.parent == directory}:
            raise ValueError('Initial sealed inputs have partial or unexpected output')
    return found


def require_initial_page_links_absent(expected, build_identity, auxiliary_snapshots, arguments, providers, root):
    """Join explicit plan absence to ordinary source selection and the sealed input."""
    role = 'wikibase-page-links'
    flag = '--' + role + '-snapshot'
    if any(arg == flag or arg.startswith(flag + '=') for arg in arguments):
        raise ValueError('Initial page-link absence conflicts with original arguments')
    if auxiliary_snapshots is not None and (
            not isinstance(auxiliary_snapshots, dict) or role in auxiliary_snapshots):
        raise ValueError('Initial page-link absence conflicts with ordinary auxiliary selection')
    for identity in (expected, build_identity):
        for field in ('auxiliary_snapshot_sha256', 'auxiliary_capture_sha256',
                      'auxiliary_capture_artifact_sha256'):
            selection = identity.get(field, {})
            if not isinstance(selection, dict) or role in selection:
                raise ValueError('Initial page-link absence conflicts with ordinary auxiliary selection')

    wiki, date = expected.get('edition'), expected.get('date')
    if (not isinstance(wiki, str) or not re.fullmatch(r'[a-z0-9_]+wiktionary', wiki)
            or not isinstance(date, str) or not re.fullmatch(r'[0-9]{8}', date)):
        raise ValueError('Invalid ordinary page-link dump selection')

    def roster(rows, prefix):
        if not isinstance(rows, list) or not rows:
            raise ValueError('Missing ordinary page-link dump selection')
        files = {}
        for row in rows:
            if not isinstance(row, list) or len(row) != len(prefix) + 3 or row[:len(prefix)] != prefix:
                raise ValueError('Invalid ordinary page-link dump selection')
            name, size, digest = row[-3:]
            if (not isinstance(name, str) or not re.fullmatch(r'[A-Za-z0-9_.-]+', name)
                    or name in ('.', '..') or name in files or type(size) is not int or size <= 0
                    or not isinstance(digest, str) or not re.fullmatch(r'[0-9a-f]{40}', digest)):
                raise ValueError('Invalid ordinary page-link dump selection')
            files[name] = (size, digest)
        return files

    files = roster(expected.get('files'), [])
    if files != roster(build_identity.get('files'), [wiki, date]):
        raise ValueError('Ordinary page-link dump selections differ')
    if f'{wiki}-{date}-page_props.sql.gz' in files:
        raise ValueError('Initial page-link absence conflicts with selected page_props')
    filename = auxiliary_snapshot_filename(role)
    if filename not in providers or providers[filename] is not None or os.path.lexists(root / filename):
        raise ValueError('Initial page-link absence conflicts with sealed Provider')


def initial_sealed_archive_stamps(workspace, selected_workspace, expected, build_identity, plan, result, identity, root, dump, arguments):
    """Join the physical original archive to the closed logical extraction coordinates."""
    import extraction_cache as cache

    archive = build_identity.get('original_archive_input')
    if (not isinstance(archive, dict) or set(archive) != {'marker', 'selection'}
            or expected.get('original_archive_input') != archive):
        raise ValueError('Initial sealed original archive differs from ordinary selection')
    marker, selection = archive['marker'], archive['selection']
    if (not isinstance(marker, dict) or not isinstance(marker.get('path'), str)
            or not isinstance(selection, dict) or selection.get('version') != ORIGINAL_BZIP2_INPUT_VERSION):
        raise ValueError('Initial sealed original archive requires a bridge marker')
    marker_path = Path(marker['path'])
    inputs = plan.get('inputs')
    if (marker_path.name != '.complete.json' or str(marker_path) != marker['path']
            or not isinstance(inputs, list)
            or [ref for ref in inputs if isinstance(ref, dict) and ref.get('path') == marker['path']] != [marker]):
        raise ValueError('Initial sealed original archive marker differs from closed preparation')
    marker_stamp = _staged_path_stamp(marker_path)
    if prepared_metadata(marker) != selection:
        raise ValueError('Initial sealed original archive marker differs from ordinary selection')

    wiki, date = expected.get('edition'), expected.get('date')
    rows = build_identity.get('files')
    if (not isinstance(wiki, str) or not re.fullmatch(r'[a-z0-9_]+wiktionary', wiki)
            or not isinstance(date, str) or not re.fullmatch(r'[0-9]{8}', date)
            or not isinstance(rows, list) or not rows
            or any(not isinstance(row, list) or len(row) != 5 or row[:2] != [wiki, date]
                   or not isinstance(row[2], str) or not re.fullmatch(r'[A-Za-z0-9_.-]+', row[2])
                   or row[2] in ('.', '..') or type(row[3]) is not int or row[3] <= 0
                   or not isinstance(row[4], str) or not re.fullmatch(r'[0-9a-f]{40}', row[4]) for row in rows)
            or len({row[2] for row in rows}) != len(rows)
            or sorted(row[2:] for row in rows) != expected.get('files')):
        raise ValueError('Initial sealed original archive dump roster differs')
    parts = current_xml_inputs([dict(wiki=w, date=d, name=name, size=size, sha1=sha1)
                               for w, d, name, size, sha1 in rows])
    if not parts:
        raise ValueError('Initial sealed original archive lacks selected XML parts')
    block, source = original_archive_paths(selection)
    if Path(dump) != block or plan['dump'] != selection['block_directory']:
        raise ValueError('Initial sealed physical block descriptor differs')

    def operand(flag):
        positions = [i for i, value in enumerate(arguments) if value == flag]
        if (len(positions) != 1 or not 2 <= positions[0] < len(arguments) - 1
                or not arguments[positions[0] + 1] or arguments[positions[0] + 1].startswith('--')
                or any(value.startswith(flag + '=') for value in arguments)):
            raise ValueError('Initial sealed original archive argument differs: ' + flag)
        return arguments[positions[0] + 1]

    cache_root = Path(operand('--extraction-cache-root'))
    for path in (marker_path.parent, block, source, cache_root):
        if (not path.is_absolute() or any(path.is_relative_to(owned) or owned.is_relative_to(path)
                                        for owned in (workspace, selected_workspace))):
            raise ValueError('Initial sealed original archive overlaps owned preparation or output')
    _, stamps = validated_original_archive(parts, marker_path.parent, selection)
    if stamps[marker_path] != marker_stamp:
        raise ValueError('Initial sealed original archive marker changed during authentication')
    stamps[cache_root] = _staged_path_stamp(cache_root, directory=True)
    logical = [selection['dump_sha256'], selection['index_sha256']]
    pages = selection['source_pages']  # The stock validator checks the exact integer type.
    if (identity.get('verified_input') != logical
            or arguments[:2] != [str(block), str(root.parent)]
            or operand('--bzip2-source-directory') != str(source)
            or operand('--verified-dump-sha256') != logical[0]
            or operand('--verified-index-sha256') != logical[1]
            or not 0 <= pages < 2**64 or operand('--verified-source-pages') != str(pages)):
        raise ValueError('Initial sealed original archive logical input or arguments differ')

    source_binding = cache.completed_source_binding(root, dump)
    receipt = source_binding['receipt']
    receipt_ref = result['source_receipt']
    if (source_binding != identity.get('source') or receipt.get('version') != 3
            or source_binding['receipt_bytes'] != [receipt_ref['bytes'], receipt_ref['sha256']]
            or receipt['transport']['block_directory_sha256'] != list(bytes.fromhex(plan['dump']['sha256']))):
        raise ValueError('Initial sealed original archive SourceReceipt differs')
    transport = root / 'source-transport.json'
    transport_ref = dict(path=str(transport), bytes=transport.stat().st_size,
                         sha256=bytes(receipt['transport']['descriptor_sha256']).hex())
    if prepared_metadata(transport_ref) != dict(format='wikidict-source-transport-v1', transport='bzip2-blocks',
                                               block_directory=str(block), source_directory=str(source)):
        raise ValueError('Initial sealed original archive transport directory differs')
    return stamps


def adopt_initial_sealed_workspace(workspace, expected, now_unix, build_identity, dump, reference, native_roles, auxiliary_snapshots=None):
    """Create genuine ordinary initial state for an explicitly selected sealed worker."""
    import extraction_cache as cache
    selected, result, plan, selected_workspace = initial_sealed_generation(reference, native_roles)
    if (workspace.is_relative_to(selected_workspace) or selected_workspace.is_relative_to(workspace)
            or dump is None or str(dump) != selected.get('restored_dump', plan['dump'])['path']
            or build_identity is None or expected.get('source') != build_identity.get('source')
            or native_roles.provenance() != build_identity.get('native_tool_roles')
            or plan['zig_sha256'] != build_identity.get('zig_sha256')
            or expected.get('auxiliary_snapshot_sha256', {}) != build_identity.get('auxiliary_snapshot_sha256', {})
            or expected.get('interwiki_map_sha256') != build_identity.get('interwiki_map_sha256')):
        raise ValueError('Initial sealed generation differs from ordinary inputs or tools')
    root = selected_workspace / 'expander' / '.bundle-expander'
    seal_reference = (selected.get('sitelinks_provider_update',selected.get('file_metadata_provider_update'))['current_seal'] if (selected.get('file_metadata_provider_update') is not None or selected.get('sitelinks_provider_update') is not None) else result['completed_expander_seal'])
    seal = prepared_metadata(seal_reference)
    context_options = {}
    expected_context = seal
    if (selected.get('file_metadata_provider_update') is not None or selected.get('sitelinks_provider_update') is not None):
        if getattr(native_roles,'_closed_native_context',None)!=(root,Path(dump),seal_reference['sha256']):
            raise ValueError('Initial Provider update differs from its authenticated constructor')
        expected_context=getattr(native_roles,'closed_native_origin',None)
        if expected_context is None:raise ValueError('Initial Provider update lacks a closed native origin')
    context_options = initial_sealed_context_options(selected, native_roles,
        root=root, seal_reference=seal_reference, original_dump=plan['dump'])
    if context_options:
        if context_options != getattr(native_roles, '_closed_native_context_options', {}):
            raise ValueError('Initial metadata custody differs from its authenticated constructor')
        expected_context = getattr(native_roles, 'closed_native_origin', None)
        if expected_context is None:
            raise ValueError('Initial metadata custody lacks its closed native origin')
    elif getattr(native_roles, '_closed_native_context_options', {}):
        raise ValueError('Initial metadata custody selection changed')
    require_initial_custody_inputs(context_options, auxiliary_snapshots, build_identity)
    selected_role = native_roles.records['dict-bundle-build']
    dependencies = selected_role['dependencies']
    graph = seal['origin_graph']
    source_root = Path(selected_role['source_root'])
    expected_provenance=('ordinary-sitelinks-provider-update' if selected.get('sitelinks_provider_update') is not None else 'ordinary-file-metadata-provider-update' if (selected.get('file_metadata_provider_update') is not None or selected.get('sitelinks_provider_update') is not None) else 'ordinary-linked-expander')
    if (seal.get('provenance') != expected_provenance
            or not source_root.is_absolute() or source_root.resolve() != source_root
            or any(path.is_symlink() for path in (source_root, *source_root.parents))
            or not source_root.is_dir()
            or graph.get('project_root') not in ('.', str(source_root))):
        raise ValueError('Initial sealed native graph has an unbound project root')
    source_stamp = source_root.stat()
    source_identity = (source_stamp.st_dev, source_stamp.st_ino, source_stamp.st_mode, source_stamp.st_uid)
    # Ordinary default drivers record cache paths relative to their bound
    # working directory. Normalize observations only; retain the exact seal.
    observation_graph = dict(graph, project_root=str(source_root))
    for field, dependency in (('extractor', 'modules'), ('llvm', 'llvm'), ('runtime', 'worker_object'),
                              ('leaf', 'value_leaf_bc'), ('main_c', 'worker_main_c'), ('zig', 'zig')):
        value = graph.get(field)
        if not isinstance(value, str) or not value:
            raise ValueError('Initial sealed native graph differs from selected role')
        path = Path(value)
        if not path.is_absolute():
            if '..' in path.parts:
                raise ValueError('Initial sealed native graph escapes its project root')
            path = source_root / path
        if any(node.is_symlink() for node in (path, *path.parents)):
            raise ValueError('Initial sealed native graph contains a symlink')
        path = Path(os.path.normpath(str(path)))
        if (str(path) != dependencies[dependency]['path']
                or (getattr(native_roles,'closed_native_origin',None) is None
                    and native_roles.bind_input(path) != dependencies[dependency])):
            raise ValueError('Initial sealed native graph differs from selected role')
        observation_graph[field] = str(path)
    providers = seal['identity']['providers']
    worker_hashes = initial_sealed_writer_inputs(expected, build_identity, auxiliary_snapshots, providers, native_roles)
    snapshots = {auxiliary_snapshot_filename(name): digest for name, digest in worker_hashes.items()}
    # Historical preparations used either registry role. The authenticated
    # original command, not hash membership, determines which one was named.
    registry = plan.get('registry')
    arguments = plan.get('expander_args')
    if (not isinstance(registry, dict) or not isinstance(registry.get('path'), str)
            or not registry['path'] or not isinstance(arguments, list)
            or any(not isinstance(value, str) for value in arguments)):
        raise ValueError('Initial sealed registry role is not bound by original arguments')
    registry_roles = []
    for name in ('namespace-registry', 'language-registry'):
        flag = '--' + name + '-snapshot'
        positions = [index for index, value in enumerate(arguments) if value == flag]
        if (len(positions) != 1 or positions[0] + 1 >= len(arguments)
                or not arguments[positions[0] + 1]
                or arguments[positions[0] + 1].startswith('--')
                or any(value.startswith(flag + '=') for value in arguments)):
            raise ValueError('Initial sealed registry role is not bound by original arguments')
        if arguments[positions[0] + 1] == registry['path']:
            registry_roles.append(name)
    if len(registry_roles) != 1:
        raise ValueError('Initial sealed registry role is not bound by original arguments')
    if (registry.get('sha256') != expected.get('auxiliary_snapshot_sha256', {}).get(registry_roles[0])
            or expected.get('registry_sha256') != expected.get('auxiliary_snapshot_sha256', {}).get('language-registry')
            or plan['interwiki']['sha256'] != expected.get('interwiki_map_sha256')):
        raise ValueError('Initial sealed registry or interwiki source differs')
    snapshots.update({'interwiki-map.tsv': expected.get('interwiki_map_sha256'),
                      'page-redirects.tsv': plan['page_redirects']['sha256']})
    if 'page_links' not in plan:
        raise ValueError('Initial sealed plan lacks explicit page-link selection')
    if plan['page_links'] is None:
        require_initial_page_links_absent(expected, build_identity, auxiliary_snapshots, arguments, providers, root)
    else:
        snapshots['wikibase-page-links.tsv'] = plan['page_links']['sha256']
    snapshots.update(initial_page_language_providers(plan,expected,build_identity,auxiliary_snapshots,providers,native_roles))
    for name in sorted(providers.keys() | snapshots.keys()):
        sealed = providers.get(name)
        if sealed is None:
            if name in snapshots:
                raise ValueError(f'Selected input is absent from the seal: {name}')
        elif name not in snapshots:
            raise ValueError(f'Selection omits sealed input: {name}')
        elif sealed[1] != snapshots[name]:
            raise ValueError(f'Selected input digest differs from the seal: {name}')
    archive_stamps = {}
    if ('original_archive_input' in expected or 'original_archive_input' in build_identity
            or any(arg == '--bzip2-source-directory' or arg.startswith('--bzip2-source-directory=') for arg in arguments)):
        archive_stamps = initial_sealed_archive_stamps(workspace, selected_workspace, expected, build_identity,
            plan, result, seal['identity'], root, dump, arguments)
    elif seal['identity']['verified_input'][0] != plan['dump']['sha256']:
        raise ValueError('Selected dump digest differs from the seal')
    # This existing validator authenticates native mode/toolchain/ABI provenance,
    # source/index/sidecars and physical asset inventory without rehashing payloads.
    if (os.path.lexists(root / '.incomplete')
            or cache.frozen_runtime_context(root, dump, seal_reference['sha256'],**context_options) != expected_context):
        raise ValueError('Initial sealed generation is not finalized')
    # A closed, ready generation cannot enter post-link finalization again.
    # Preserve the exact authenticated closed producer without recomputing
    # unused current compiler source; other callers retain their original check.
    closed_origin=getattr(native_roles,'closed_native_origin',None)
    producer=(closed_origin['identity']['producer'] if closed_origin is not None else
              cache.completed_producer_identity(observation_graph)[0])
    after = source_root.stat()
    if (producer != seal['identity']['producer']
            or (after.st_dev, after.st_ino, after.st_mode, after.st_uid) != source_identity):
        raise ValueError('Initial sealed native producer changed')
    native_roles.require_unchanged()
    checked_context = (getattr(native_roles, 'initial_sealed_context', None)
                       or getattr(native_roles, '_closed_native_context', None))
    if closed_origin is not None and checked_context is not None:
        # require_unchanged just replayed the full frozen-context validator and
        # compared its result with this exact origin. Reuse only that same call's
        # pins here; the earlier and final adoption validators remain separate.
        if (checked_context != (root, Path(dump), seal_reference['sha256'])
                or getattr(native_roles, '_closed_native_context_options', {}) != context_options
                or getattr(native_roles, 'closed_native_origin', None) is not closed_origin
                or closed_origin != expected_context):
            raise ValueError('Initial sealed checked context differs from adoption')
    elif cache.frozen_runtime_context(root, dump, seal_reference['sha256'],**context_options) != expected_context:
        raise ValueError('Initial sealed generation is not finalized')
    assets = {name: (size, digest) for name, size, digest in seal['identity']['assets']}
    for key, name in (('worker', 'dict-bundle-expander'), ('metadata', 'lua-program.meta'),
                      ('source_receipt', 'extraction-source.json')):
        if assets.get(name) != (result[key]['bytes'], result[key]['sha256']):
            raise ValueError('Initial sealed output proof differs from native assets')
    state_path = workspace / 'state.json'
    if state_path.is_symlink():
        raise ValueError('Unsafe initial sealed state')
    binding = dict(seal_sha256=seal_reference['sha256'], dump=str(dump), build_inputs=build_identity, retained_expander_root=str(root))
    # Only the expander and the exact required tool copies belong to this
    # preparation. Read-only origins remain outside its owned inventory.
    def inventory():
        found = initial_sealed_input_inventory(selected_workspace, plan, seal, native_roles,
            build_identity=build_identity, auxiliary_snapshots=auxiliary_snapshots)
        extra_roots = {Path(name).relative_to(selected_workspace).parts[0] for name in found}
        directories = [selected_workspace]
        if copied_roles:
            directories.extend((selected_workspace / 'native-blob-tools', selected_workspace / 'native-blob-tools' / 'bin'))
        for path in directories:
            st = path.lstat()
            if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid():
                raise ValueError('Unsafe initial sealed preparation directory')
            found[str(path)] = (st.st_dev, st.st_ino, st.st_mode, st.st_mtime_ns, st.st_ctime_ns)
        if ({p.name for p in selected_workspace.iterdir()} != (({'expander', 'native-blob-tools'} if copied_roles else {'expander'}) | extra_roots)
                or (copied_roles and ({p.name for p in (selected_workspace / 'native-blob-tools').iterdir()} != {'bin'}
                    or {p.name for p in (selected_workspace / 'native-blob-tools' / 'bin').iterdir()} != copied_roles))):
            raise ValueError('Initial sealed workspace has partial or unexpected output')
        return found
    raw_path = expected.get('raw_shards_path')
    if raw_path is not None:
        raw_input = Path(raw_path)
        if raw_input.is_relative_to(selected_workspace) or selected_workspace.is_relative_to(raw_input):
            raise ValueError('Ordinary raw shards overlap retained sealed input')
        raw = external_raw_shards(workspace, raw_path)
        if not state_path.exists() and raw.exists() and any(p.name != RAW_SHARD_OWNER for p in raw.iterdir()):
            raise ValueError('Initial sealed adoption has partial raw shards')
    if set(result['installed_tools']) != set(BLOB_TOOL_NAMES):
        raise ValueError('Initial sealed installed role inventory differs')
    # The closed result names each Blob tool. The original role map binds its
    # read-only origin; writable origins require the exact owned install copy.
    original_roles = prepared_metadata(plan['roles'])
    installed_tools, copied_roles = {}, set()
    for name in RETAINED_NATIVE_ROLE_NAMES:
        expected_artifact = original_roles[name]['artifact']
        private_path = selected_workspace / 'native-blob-tools' / 'bin' / name
        descriptor = result['installed_tools'].get(name)
        if descriptor is None:
            # Older closed all-copied preparations omit the Driver descriptor.
            # Preserve that exact legacy copy, not arbitrary extra tool paths.
            legacy_copy = copied_roles == set(BLOB_TOOL_NAMES) and os.path.lexists(private_path)
            path = private_path if expected_artifact['mode'] != 0o555 or legacy_copy else Path(expected_artifact['path'])
            descriptor = dict(expected_artifact, path=str(path))
        if any(descriptor[k] != expected_artifact[k] for k in ('bytes', 'sha256')):
            raise ValueError('Initial sealed installed role differs')
        if descriptor['path'] == str(private_path):
            copied_roles.add(name)
        elif descriptor['path'] != expected_artifact['path'] or expected_artifact['mode'] != 0o555:
            raise ValueError('Initial sealed installed role differs')
        installed_tools[name] = descriptor
    before = inventory()
    for descriptor in installed_tools.values():
        actual = native_roles.bind_input(Path(descriptor['path']))
        if any(actual[k] != descriptor[k] for k in ('path', 'bytes', 'sha256')) or actual['mode'] != 0o555:
            raise ValueError('Initial sealed installed role bytes or mode changed')
    native_roles.require_unchanged()
    prepared_metadata(reference); prepared_metadata(selected['preparation_result']); prepared_metadata(selected['preparation_closure'])
    if inventory() != before or cache.frozen_runtime_context(root, dump, seal_reference['sha256'],**context_options) != expected_context:
        raise ValueError('Initial sealed workspace changed during adoption')
    if any(_staged_path_stamp(path, directory=stat.S_ISDIR(stamp[2])) != stamp for path, stamp in archive_stamps.items()):
        raise ValueError('Initial sealed original archive changed during adoption')
    native_roles.initial_sealed_context = (root, Path(dump), seal_reference['sha256'])
    if os.path.lexists(state_path):
        state = read_build_envelope(state_path)
        epoch = state.get('now_unix')
        validate_now_unix(epoch)
        if (epoch is None or now_unix not in (None, epoch)
                or state != dict(expected, now_unix=epoch, native_generation=binding)):
            raise ValueError('Initial sealed ordinary state differs')
        return epoch
    if workspace.exists():
        if workspace.is_symlink() or not workspace.is_dir() or any(workspace.iterdir()):
            raise ValueError('Initial sealed adoption has partial ordinary workspace')
    else:
        workspace.mkdir(parents=True, mode=0o700)
    epoch = now_unix if now_unix is not None else int(time.time())
    state = dict(expected, now_unix=epoch, native_generation=binding)
    temporary = state_path.with_suffix('.part')
    if os.path.lexists(temporary):
        raise ValueError('Unexpected initial sealed state transaction')
    try:
        with temporary.open('x') as stream:
            stream.write(build_envelope_text(state))
        # Publish without replacing a concurrent state or following a symlink.
        os.link(temporary, state_path)
    finally:
        temporary.unlink(missing_ok=True)
    return epoch


def closed_whole_worker_inputs(value, *, state=False):
    """Keep sealed worker inputs exact; Book and replay observations belong to Writer."""
    result=writer_figure_worker_inputs(value,state=state)
    for field in ('auxiliary_snapshot_sha256','auxiliary_capture_sha256','auxiliary_capture_artifact_sha256'):
        result[field].pop('figure-page-observations',None)
    if state:result.pop('raw_shards_path',None)
    return result


def adopt_closed_whole_workspace(workspace,expected,now_unix,build_identity,dump,reference,native_roles):
    """Bind a fresh ordinary output to an authenticated failed-whole worker."""
    import copy
    if (native_roles is None or native_roles.closed_whole_execution!=reference
            or native_roles.initial_sealed_generation is not None
            or native_roles.closed_native_origin is None
            or getattr(native_roles,'_closed_whole_workspace_state',None)is None):
        raise ValueError('Closed whole adoption lacks its original history')
    original_context=native_roles._closed_native_context
    if native_roles.initial_sealed_context not in (None,original_context):
        raise ValueError('Closed whole adoption selected a different sealed worker')
    root,original_dump,seal_sha=original_context
    original=native_roles._closed_whole_workspace_state
    old_workspace=root.parent.parent
    # provenance() verifies the selected seal, loader and tool identities together.
    if (Path(dump)!=original_dump or workspace==old_workspace
            or workspace.is_relative_to(old_workspace) or old_workspace.is_relative_to(workspace)
            or build_identity is None or expected.get('source')!=build_identity.get('source')
            or native_roles.provenance()!=build_identity.get('native_tool_roles')
            or expected.get('edition')!=original.get('edition') or expected.get('date')!=original.get('date')
            or now_unix!=original.get('now_unix')
            or closed_whole_worker_inputs(expected,state=True)!=closed_whole_worker_inputs(original,state=True)
            or closed_whole_worker_inputs(build_identity)!=closed_whole_worker_inputs(original['native_generation']['build_inputs'])):
        raise ValueError('Closed whole adoption changed worker inputs, source, root or epoch')
    state_path=workspace/'state.json'
    binding=dict(seal_sha256=seal_sha,dump=str(dump),build_inputs=copy.deepcopy(build_identity),
                 retained_expander_root=str(root),closed_whole_execution=copy.deepcopy(reference))
    desired=dict(expected,now_unix=now_unix,native_generation=binding)
    if os.path.lexists(state_path):
        if state_path.is_symlink() or read_build_envelope(state_path)!=desired:
            raise ValueError('Closed whole ordinary state differs')
    else:
        if workspace.exists():
            if workspace.is_symlink() or not workspace.is_dir() or any(workspace.iterdir()):
                raise ValueError('Closed whole adoption has partial ordinary workspace')
        else:workspace.mkdir(parents=True,mode=0o700)
        raw_path=expected.get('raw_shards_path')
        if raw_path is not None:
            raw=external_raw_shards(workspace,raw_path)
            if raw.exists() and any(path.name!=RAW_SHARD_OWNER for path in raw.iterdir()):
                raise ValueError('Closed whole adoption has partial raw output')
        temporary=state_path.with_suffix('.part')
        if os.path.lexists(temporary):raise ValueError('Unexpected closed whole state transaction')
        prepared_metadata(reference)
        native_roles.require_unchanged()
        try:
            with temporary.open('x')as stream:stream.write(build_envelope_text(desired))
            os.link(temporary,state_path)
        finally:temporary.unlink(missing_ok=True)
    native_roles.require_unchanged()
    native_roles.initial_sealed_context=original_context
    return now_unix



import copy

def checked_restored_original(native_roles):
    """A typed role adapter authenticates a closed preparation; no failed-build history."""
    selected=getattr(native_roles,'restored_original_generation',None)
    if selected is None:return None
    if (not isinstance(native_roles,RetainedNativeToolRoles)
            or any(getattr(native_roles,name,None) is not None for name in
                   ('initial_sealed_generation','closed_whole_execution','sealed_expander_recovery','writer_figure_transition'))):
        raise ValueError('Mixed restored-original authority')
    context=native_roles.checked_restored_original()
    required={'reference','root','dump','seal_sha256','now_unix','source_pages','edition','date','providers','shared_inputs'}
    if (not isinstance(context,dict) or set(context)!=required or context['reference']!=selected
            or type(context['source_pages']) is not int or context['source_pages']<0
            or type(context['now_unix']) is not int
            or not re.fullmatch('[0-9a-f]{64}',context['seal_sha256'])):
        raise ValueError('Invalid restored-original context')
    root=Path(context['root']);dump=Path(context['dump'])
    if (root.name!='.bundle-expander' or root.parent.name!='expander'
            or not root.is_absolute() or root.resolve()!=root or not root.is_dir()
            or not (os.statvfs(root).f_flag&os.ST_RDONLY)
            or not dump.is_absolute() or not dump.is_file()
            or os.path.lexists(root/'.incomplete')
            or sha256_file(root/'.completed-expander.json')!=context['seal_sha256']):
        raise ValueError('Restored original custody differs')
    native_roles.require_unchanged()
    return context


def restored_original_binding(context,build_identity):
    return dict(seal_sha256=context['seal_sha256'],dump=context['dump'],
                build_inputs=build_identity,retained_expander_root=context['root'],
                restored_original=copy.deepcopy(context))


def adopt_restored_original_workspace(workspace,expected,now_unix,build_identity,dump,native_roles):
    context=checked_restored_original(native_roles)
    if (context is None or now_unix!=context['now_unix'] or str(dump)!=context['dump']
            or build_identity is None or expected.get('source')!=build_identity.get('source')
            or expected.get('edition')!=context['edition'] or expected.get('date')!=context['date']
            or native_roles.provenance()!=build_identity.get('native_tool_roles')):
        raise ValueError('Restored original ordinary selection differs')
    runtime={auxiliary_snapshot_filename(k):v for k,v in build_identity.get('auxiliary_snapshot_sha256',{}).items()}
    runtime['interwiki-map.tsv']=build_identity.get('interwiki_map_sha256')
    runtime['page-redirects.tsv']=expected.get('page_redirects_sha256')
    if runtime!=context['providers']:
        raise ValueError('Restored original provider coverage differs')
    source=Path(context['root']).parent.parent
    if (workspace.resolve()!=workspace or workspace==source
            or workspace.is_relative_to(source) or source.is_relative_to(workspace)):
        raise ValueError('Restored original output overlaps source')
    binding=restored_original_binding(context,build_identity)
    desired=dict(expected,now_unix=now_unix,native_generation=binding)
    state_path=workspace/'state.json'
    if os.path.lexists(state_path):
        if state_path.is_symlink() or read_build_envelope(state_path)!=desired:
            raise ValueError('Restored original state differs')
    else:
        if workspace.exists():
            if workspace.is_symlink() or not workspace.is_dir() or any(workspace.iterdir()):
                raise ValueError('Restored original adoption has partial output')
        else:workspace.mkdir(parents=True,mode=0o700)
        temporary=state_path.with_suffix('.part')
        if os.path.lexists(temporary):raise ValueError('Restored original transaction exists')
        native_roles.require_unchanged()
        try:
            with temporary.open('x')as stream:stream.write(build_envelope_text(desired))
            os.link(temporary,state_path)
        finally:temporary.unlink(missing_ok=True)
    native_roles._restored_adopted_state=(workspace,copy.deepcopy(desired))
    return now_unix


def require_restored_original_state(native_roles,workspace,build_identity,now_unix):
    context=checked_restored_original(native_roles)
    selected=getattr(native_roles,'_restored_adopted_state',None)
    if (context is None or selected is None or selected[0]!=workspace
            or selected[1]['now_unix']!=now_unix
            or selected[1]['native_generation']!=restored_original_binding(context,build_identity)
            or read_build_envelope(workspace/'state.json')!=selected[1]):
        raise ValueError('Restored original adoption changed')
    return context


def selected_ordinary_window(window,total,interval):
    if window is None:return 0,total
    if (not isinstance(window,dict) or set(window)!={'start','limit'}
            or any(type(window[k]) is not int for k in window)
            or window['start']<0 or window['limit']<=0
            or window['start']%interval or window['start']+window['limit']>total):
        raise ValueError('Invalid ordinary page window')
    return window['start'],window['start']+window['limit']


def prepare_shard_workspace(workspace, expected, now_unix=None, raw_shards_path=None, *, provider_update=None, build_identity=None, dump=None, sealed_recovery=None, native_roles=None, writer_figure_transition=None, initial_generation=None, auxiliary_snapshots=None, closed_whole_execution=None, restored_original_generation=None):
    expected=dict(expected)
    if 'raw_shards_path' in expected: raise ValueError('Raw shard path must be supplied explicitly')
    artifact_path(workspace)
    selected=str(Path(raw_shards_path).absolute()) if raw_shards_path is not None else None
    if selected is not None: expected['raw_shards_path']=selected
    embedded=expected.pop('now_unix',None)
    if now_unix is None: now_unix=embedded
    elif embedded is not None and embedded!=now_unix: raise ValueError('Conflicting build timestamps')
    validate_now_unix(now_unix)
    expected_comparable=shard_cache_identity(expected)
    generation=getattr(_PREPARED_SOURCE,'value',None)
    if generation is not None:
        generation.require_unchanged(full_context=False)
        original=generation.record['workspace_state']
        if (workspace!=generation.workspace or expected_comparable!=shard_cache_identity(original)
                or now_unix not in (None,generation.record['now_unix'])):
            raise ValueError('Own-cap retry requires the exact original prepared workspace and epoch')
        return generation.record['now_unix']
    if workspace.is_symlink(): raise ValueError(f'Unsafe shard workspace: {workspace}')
    if restored_original_generation is not None:
        if (any(value is not None for value in (initial_generation,sealed_recovery,writer_figure_transition,closed_whole_execution,provider_update))
                or restored_original_generation!=getattr(native_roles,'restored_original_generation',None)):
            raise ValueError('Mixed restored original adoption')
        return adopt_restored_original_workspace(workspace,expected,now_unix,build_identity,dump,native_roles)
    if closed_whole_execution is not None:
        if any(value is not None for value in (initial_generation,sealed_recovery,writer_figure_transition)):
            raise ValueError('Closed whole adoption cannot borrow another transition')
        return adopt_closed_whole_workspace(workspace,expected,now_unix,build_identity,dump,closed_whole_execution,native_roles)
    if initial_generation is not None:
        if sealed_recovery is not None or writer_figure_transition is not None:
            raise ValueError('Initial sealed adoption cannot borrow another transition')
        return adopt_initial_sealed_workspace(workspace, expected, now_unix, build_identity, dump, initial_generation, native_roles, auxiliary_snapshots)
    if writer_figure_transition is not None:
        if sealed_recovery is not None or generation is not None:
            raise ValueError('Writer Figure transition requires an ordinary completed worker')
        return writer_figure_adopt_workspace(workspace, expected, now_unix, build_identity, dump, writer_figure_transition, native_roles)
    existing=None
    state_path=workspace/'state.json'
    if state_path.is_symlink(): raise ValueError(f'Unsafe shard state: {state_path}')
    if state_path.is_file():
        try: existing=read_build_envelope(state_path)
        except (OSError,json.JSONDecodeError): existing=None
        if isinstance(existing,dict) and existing.get('version')==2 and expected.get('version')==SHARD_STATE_VERSION:
            raise ValueError('Legacy shard source identity requires a new workspace; existing output preserved')
        if (is_fresh_archive_identity(existing) or is_fresh_archive_identity(expected)) and (
                not isinstance(existing,dict) or existing.get('original_archive_input')!=expected.get('original_archive_input')):
            raise ValueError('Fresh archive transport differs from resumable workspace; choose a new workspace (existing output preserved)')
        comparable=shard_cache_identity(existing) if isinstance(existing,dict) else None
        if isinstance(existing,dict) and existing.get('raw_shards_path')!=selected:
            previous=existing.get('raw_shards_path')
            unchanged={k:v for k,v in comparable.items() if k!='raw_shards_path'}=={k:v for k,v in expected_comparable.items() if k!='raw_shards_path'}
            if previous is not None or unchanged:
                raise ValueError('Raw shard location differs from resumable workspace; preserve it or choose a new workspace')
        if comparable==expected_comparable and type(existing.get('now_unix')) is int and 0<existing['now_unix']<=(1<<63)-1 and (now_unix is None or existing['now_unix']==now_unix):
            if sealed_recovery is not None:
                proof=prepared_metadata(sealed_recovery)
                if (proof['current_state']!=expected or proof['current_build_identity']!=build_identity
                        or existing.get('native_generation')!=dict(seal_sha256=proof['seal']['sha256'],
                            dump=str(dump),build_inputs=build_identity)):
                    raise ValueError('Adopted sealed recovery identity changed')
                prepared_metadata(proof['original_state']);prepared_metadata(proof['seal'])
                native_roles.require_unchanged()
                if native_roles.provenance()!=build_identity['native_tool_roles']:
                    raise ValueError('Adopted sealed recovery native selection changed')
            if selected is not None: external_raw_shards(workspace,selected,create=True)
            return existing['now_unix']
    if sealed_recovery is not None:
        return recover_sealed_workspace(workspace, expected, now_unix, build_identity, dump, sealed_recovery, native_roles)
    check_internal_shard_writers(workspace)
    if (provider_update is not None and existing is not None and
            wikibase_provider_only_change(comparable, expected_comparable)):
        binding=existing.get('native_generation')
        if (isinstance(binding,dict) and set(binding)=={'seal_sha256','dump','build_inputs'} and
                dump is not None and binding['dump']==str(dump) and
                wikibase_provider_only_change(binding['build_inputs'],build_identity)):
            import extraction_cache as native_cache
            root=workspace/'expander'/'.bundle-expander'
            proof=native_cache.prepare_wikibase_provider_update(root,Path(dump),binding['seal_sha256'])
            if proof is not None:
                # No worker is admitted inside the edition-locked reset. A
                # crash leaves an unready generation that ordinary build replaces.
                with (root/'.incomplete').open('xb') as marker:
                    marker.write(native_cache.PROVIDER_UPDATE_MARKER)
                provider_update.update(proof)
    if workspace.exists():
        if not workspace.is_dir() or workspace.is_symlink(): raise ValueError(f'Unsafe shard workspace: {workspace}')
        cache=workspace/'input'
        if cache.is_symlink(): raise ValueError(f'Unsafe cached dump path: {cache}')
        if selected is not None:
            raw=external_raw_shards(workspace,selected,create=True)
            cleanup_dead_private_shards(raw)
            remove_artifact_tree(raw)
        # Compiler/registry changes invalidate the expander and shards, but
        # the verified compressed XML repack has independent inputs.
        for child in workspace.iterdir():
            if child.name=='input' and child.is_dir(): continue
            if provider_update and child.name=='expander': continue
            if child.is_dir() and not child.is_symlink(): remove_artifact_tree(child)
            else: unlink_artifact(child)
    else:
        workspace.mkdir(parents=True)
    if selected is not None: external_raw_shards(workspace,selected,create=True)
    now_unix=now_unix if now_unix is not None else int(time.time())
    state=dict(expected,now_unix=now_unix)
    temp=state_path.with_suffix('.part')
    temp.write_text(build_envelope_text(state))
    os.replace(temp,state_path)
    return now_unix


ORIGINAL_BZIP2_INPUT_VERSION = 'wikidict-original-bzip2-input-v1'
# Public CLI preference only; the internal build() API remains opt-in.
ORIGINAL_ARCHIVES_CLI_DEFAULT = True
FRESH_BZIP2_INPUT_VERSION = 'wikidict-original-bzip2-fresh-input-v1'
FRESH_BZIP2_COORDINATE_VERSION = 'original-bzip2-global-xml-v1'


def is_fresh_archive(record):
    return isinstance(record,dict) and record.get('version')==FRESH_BZIP2_INPUT_VERSION


def is_fresh_archive_identity(identity):
    selected=identity.get('original_archive_input') if isinstance(identity,dict) else None
    return isinstance(selected,dict) and is_fresh_archive(selected.get('selection'))


def _staged_path_stamp(path, *, directory=False):
    info=path.lstat()
    if (path.resolve(strict=True)!=path or any(p.is_symlink() for p in (path,*path.parents))
            or not (stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode))):
        raise ValueError('Unsafe original archive input path')
    return (info.st_dev,info.st_ino,info.st_mode,info.st_size,info.st_mtime_ns,info.st_ctime_ns)


def original_archive_record(root):
    if root is None:return None
    record=read_small_json(Path(root)/'.complete.json')
    return record if isinstance(record,dict) and record.get('version') in (ORIGINAL_BZIP2_INPUT_VERSION,FRESH_BZIP2_INPUT_VERSION) else None


def original_archive_paths(record):
    ref=record.get('block_directory')
    if (not isinstance(ref,dict) or set(ref)!={'path','bytes','sha256'}
            or type(ref['bytes']) is not int or not 0<ref['bytes']<=64*1024*1024
            or not isinstance(ref['sha256'],str) or re.fullmatch('[0-9a-f]{64}',ref['sha256']) is None):
        raise ValueError('Invalid original block directory reference')
    paths=[]
    for text in (ref['path'],record.get('source_directory')):
        if not isinstance(text,str) or not Path(text).is_absolute() or str(Path(text))!=text:
            raise ValueError('Original archive paths must be direct absolute paths')
        paths.append(Path(text))
    return paths


def validated_original_archive(items,root,record):
    fresh=is_fresh_archive(record)
    fields={'version','input_sha256','source_pages','block_directory','source_directory'}
    if not fresh:
        fields.update(('dump_size','dump_sha256','index_size','index_sha256'))
        if 'part_order' in record:fields.add('part_order')
        if 'frame_sizes_sha256' in record:fields.add('frame_sizes_sha256')
        stage_part_order(record)
    if (set(record)!=fields or record['input_sha256']!=dump_input_fingerprint(items)
            or type(record['source_pages']) is not int or record['source_pages']<0):
        raise ValueError('Original archive marker differs from selected inputs')
    for label in (() if fresh else ('dump','index')):
        if (type(record[label+'_size']) is not int or record[label+'_size']<=0
                or not isinstance(record[label+'_sha256'],str)
                or re.fullmatch('[0-9a-f]{64}',record[label+'_sha256']) is None):
            raise ValueError('Invalid original archive logical identity')
    block,source=original_archive_paths(record)
    marker=root/'.complete.json'
    before={root:_staged_path_stamp(root,directory=True),marker:_staged_path_stamp(marker),
            block:_staged_path_stamp(block),source:_staged_path_stamp(source,directory=True)}
    ref=record['block_directory']
    if before[block][3]!=ref['bytes'] or sha256_file(block)!=ref['sha256']:
        raise ValueError('Original block directory bytes differ')
    directory=read_small_json(block,64*1024*1024)
    if not isinstance(directory,dict) or directory.get('format')!='wikidict-bzip2-blocks-v1':
        raise ValueError('Invalid original block directory format')
    bridge=directory.get('zstd_frame_bridge')
    if fresh:
        if ('zstd_frame_bridge' in directory or type(directory.get('source_pages')) is not int
                or directory['source_pages']!=record['source_pages']):
            raise ValueError('Fresh block directory count or coordinate authority differs')
    elif (not isinstance(bridge,dict) or any(bridge.get(key)!=record[field] for key,field in (
            ('dump_bytes','dump_size'),('dump_sha256','dump_sha256'),
            ('offset_index_bytes','index_size'),('offset_index_sha256','index_sha256')))):
        raise ValueError('Original block directory logical bridge differs')
    from index_original_dump import check_reviewed_archive_coordinates, matches_archive_parts
    if not matches_archive_parts(items,directory.get('parts'),fresh=fresh,part_order=stage_part_order(record)):
        raise ValueError('Original block directory parts differ from manifest')
    check_reviewed_archive_coordinates(items,directory,record['source_pages'],stage=record)
    for item in items:
        name,size=item['name'],item['size']
        if not isinstance(name,str) or Path(name).name!=name or name in ('.','..'):
            raise ValueError('Invalid original archive part name')
        path=source/name
        before[path]=_staged_path_stamp(path)
        if before[path][3]!=size:raise ValueError('Original archive part size differs')
    if read_small_json(marker)!=record:
        raise ValueError('Original archive marker changed')
    for path,identity in before.items():
        if _staged_path_stamp(path,directory=path in (root,source))!=identity:
            raise ValueError('Original archive input changed during validation')
    # Physical SHA1 verification remains in the ordinary verify_downloads phase.
    return record,before


def selected_staged_dump(root):
    record=original_archive_record(root)
    return original_archive_paths(record)[0] if record is not None else Path(root)/'pages.xml.zst'


def original_archive_args(record):
    return ['--bzip2-source-directory',record['source_directory']] if record is not None else []


def validated_staged_dump(items, cache):
    """Authenticate an existing repack; never create, repair or retire it."""
    cache=Path(cache)
    archive=original_archive_record(cache)
    if archive is not None:return validated_original_archive(items,cache,archive)
    paths=[cache/name for name in ('pages.xml.zst','pages-index.txt.bz2','.complete.json')]
    if cache.is_symlink() or not cache.is_dir() or any(p.is_symlink() for p in paths):
        raise ValueError('Unsafe staged input root')
    def stamp(path):
        info=path.lstat()
        if not stat.S_ISREG(info.st_mode):raise ValueError('Staged input is not a regular file')
        return (info.st_dev,info.st_ino,info.st_mode,info.st_size,info.st_mtime_ns,info.st_ctime_ns)
    before={path:stamp(path) for path in paths}
    dump,index,marker=paths
    record=read_small_json(marker)
    valid=isinstance(record,dict) and record.get('version')==DUMP_STAGING_VERSION and record.get('input_sha256')==dump_input_fingerprint(items,part_order=stage_part_order(record))
    valid=valid and record.get('dump_codec')=='zstd' and record.get('dump_stream_kind')=='multistream-zstd'
    valid=valid and type(record.get('source_pages')) is int and record['source_pages']>=0
    for label,path in (('dump',dump),('index',index)):
        valid=valid and type(record.get(label+'_size')) is int and record[label+'_size']>0
        valid=valid and before[path][3]==record[label+'_size']
    if valid:
        census = reviewed_archive_census(items)
        if census is None:
            valid = all(sha256_file(path)==record.get(key+'_sha256') for key,path in (('dump',dump),('index',index)))
        else:
            from page_index_audit import check_reviewed_repack
            check_reviewed_repack(dump,index,record,census)
    if not valid or before!={path:stamp(path) for path in paths}:
        raise ValueError('Staged input identity or bytes differ')
    return record,before


def selected_staged_input_root(items, root, output, raw_shard_root=None, extraction_cache_root=None):
    # Cheap ownership preflight runs before build() creates even its lock path.
    if root is None:return None
    root=Path(root).absolute()
    if root.resolve(strict=True)!=root or any(p.is_symlink() for p in (root,*root.parents)):
        raise ValueError('Borrowed staged input must be a direct existing directory')
    edition,date=phase_identity(items)
    parent=Path(output).absolute()/edition
    protected=[parent/date,parent/(date+'.building'),parent/(date+'.shards')]
    state=parent/(date+'.shards')/'state.json'
    if state.is_symlink():raise ValueError('Unsafe recorded shard owner')
    if state.is_file():
        recorded=read_build_envelope(state)
        raw=recorded.get('raw_shards_path') if isinstance(recorded,dict) else None
        if raw is not None:
            if not isinstance(raw,str):raise ValueError('Invalid recorded raw shard owner')
            protected.append(Path(raw).absolute())
    if raw_shard_root is not None:protected.append(Path(raw_shard_root).absolute())
    if extraction_cache_root is not None:protected.append(Path(extraction_cache_root).absolute())
    protected=[variant for path in protected for variant in (path,path.resolve())]
    # Reject overlapping ownership before inspecting the borrowed receipt.
    if any(root.is_relative_to(path) or path.is_relative_to(root) for path in protected):
        raise ValueError('Borrowed staged input overlaps owned build paths')
    archive=original_archive_record(root)
    if archive is not None:
        block,source=original_archive_paths(archive)
        _staged_path_stamp(block);_staged_path_stamp(source,directory=True)
        if any(path.is_relative_to(p) or p.is_relative_to(path) for path in (block,source) for p in protected):
            raise ValueError('Borrowed staged input overlaps owned build paths')
    return root


def current_xml_inputs(items):
    return [item for item in items if '-pages-meta-current' in item['name']
            and re.search(r'\.xml(?:-p[0-9]+p[0-9]+)?\.bz2$', item['name'])]


@contextmanager
def borrowed_staged_input(items, root, output, raw_shard_root=None, extraction_cache_root=None, *, downloads=None):
    """Hold a selected external input read-only across success and failure."""
    root=selected_staged_input_root(items,root,output,raw_shard_root,extraction_cache_root)
    if root is None:
        yield None,None
        return
    xml=current_xml_inputs(items)
    record,before=validated_staged_dump(xml,root)
    if record['version']==DUMP_STAGING_VERSION:
        _verify_repack_source(xml,downloads,root/'pages.xml.zst',record,owned=False)
    def check():
        for path,expected in before.items():
            info=path.lstat()
            actual=(info.st_dev,info.st_ino,info.st_mode,info.st_size,info.st_mtime_ns,info.st_ctime_ns)
            if (any(p.is_symlink() for p in (path,*path.parents)) or actual!=expected
                    or path.resolve(strict=True)!=path or root.resolve(strict=True)!=root):
                raise ValueError('Borrowed staged input changed during build')
    try:
        yield root,check
    finally:
        # If build execution also failed, Python retains that original exception
        # as __context__; never replace its diagnostic files or process receipt.
        check()


def require_reviewed_archive_compatibility(reviewed, staged_input_root):
    if reviewed is not None and original_archive_record(staged_input_root) is not None:
        raise ValueError('Reviewed nonlexical rows require their exact physical staged dump and page index; '
                         'original archive transport is not supported with this review')


def select_original_archive_input(items, downloads, output, workers, *, staged_input_root=None,
                                  extraction_cache_root=None, raw_shard_root=None, retained_roles=None):
    """Create a fresh archive selection only when no ordinary work would be displaced."""
    if staged_input_root is not None:return staged_input_root,{}
    edition,date=phase_identity(items)
    parent=Path(output).absolute()/edition
    container=parent/(date+'.original-input')
    selected=container/'input'
    prior=[parent/date,parent/(date+'.building'),parent/(date+'.shards')]
    if any(os.path.lexists(path) for path in prior):
        state=next((p for p in (prior[2]/'state.json',prior[0]/'complete.json',prior[1]/'complete.json') if p.is_file()),None)
        record=read_build_envelope(state) if state is not None else None
        identity=record.get('build_inputs',record) if isinstance(record,dict) else None
        archive=identity.get('original_archive_input') if isinstance(identity,dict) else None
        if archive is None:
            if not (os.path.lexists(selected) or os.path.lexists(container/'blocks.json')):
                return None,{}  # Existing legacy work retains its ordinary route.
            # The input marker is committed before workspace state. A crash
            # can leave only empty newly created work directories beside it.
            # Anything more needs an explicit source choice, not a transport
            # switch or deletion of unverified progress.
            if state is not None or os.path.lexists(prior[0]):
                raise ValueError('Original input conflicts with unverified existing work; select its staged input explicitly (existing files preserved)')
            for path in prior[1:]:
                if os.path.lexists(path) and (path.is_symlink() or path.resolve()!=path or not path.is_dir()
                                             or path.stat().st_uid!=os.getuid()
                                             or next(path.iterdir(),None) is not None):
                    raise ValueError('Original input has unverified existing work; select its staged input explicitly (existing files preserved)')
        elif (not isinstance(archive,dict) or not isinstance(archive.get('marker'),dict)
                or archive['marker'].get('path')!=str(selected/'.complete.json')):
            raise ValueError('Existing archive work requires its original staged input selection')
        for path in prior:
            if os.path.lexists(path) and (path.is_symlink() or path.resolve()!=path or not path.is_dir()
                                         or path.stat().st_uid!=os.getuid()):
                raise ValueError('Unsafe existing original archive work (existing files preserved)')
        if (extraction_cache_root is not None or any(getattr(retained_roles,name,None) is not None for name in
                ('initial_sealed_generation','closed_whole_execution','sealed_expander_recovery'))):
            raise ValueError('Existing original input requires an explicit staged selection with retained tools or cache (existing files preserved)')
        if not (selected/'.complete.json').is_file():
            raise ValueError('Existing archive work is missing its retained input marker')
        # Read-only validation must precede lock-file or output creation.
        selected_staged_input_root(items,selected,output,raw_shard_root,extraction_cache_root)
        selection=original_archive_record(selected)
        if selection is None:
            raise ValueError('Original archive staging requires a complete archive marker')
        validated_staged_dump(current_xml_inputs(items),selected)
        if archive is not None and archive!=dict(marker=prepared_metadata_ref(selected/'.complete.json'),selection=selection):
            raise ValueError('Existing archive work differs from its original staged input selection (existing files preserved)')
        return selected,{}
    if (extraction_cache_root is not None or any(getattr(retained_roles,name,None) is not None for name in
            ('initial_sealed_generation','closed_whole_execution','sealed_expander_recovery'))):
        return None,{}
    artifact_path(container)
    if container.resolve()!=container or any(p.is_symlink() for p in (container,*container.parents)):
        raise ValueError('Unsafe original archive staging path')
    xml=current_xml_inputs(items)
    if not xml:raise ValueError('No full-namespace current XML in snapshot')
    source=Path(downloads).absolute()/edition/date
    _staged_path_stamp(source,directory=True)
    protected=[source]
    if raw_shard_root is not None:protected.append(Path(raw_shard_root).absolute())
    if any(container.is_relative_to(p) or p.is_relative_to(container) for p in protected):
        raise ValueError('Original archive staging overlaps selected inputs or raw output')
    container.mkdir(parents=True,exist_ok=True)
    with acquire_build_resource_lock(container/'.input.lock'):
        if os.path.lexists(selected):
            selected_staged_input_root(items,selected,output,raw_shard_root,extraction_cache_root)
            if original_archive_record(selected) is None:
                raise ValueError('Original archive staging requires a complete archive marker')
            validated_staged_dump(xml,selected)
            return selected,{}
        import index_original_dump
        if os.path.lexists(container/'blocks.json'):
            raise ValueError('Orphan original block directory has no authenticated input marker')
        before={source/item['name']:_staged_path_stamp(source/item['name']) for item in xml}
        with tempfile.TemporaryDirectory(prefix='.pending-input-',dir=container) as temporary:
            pending=Path(temporary);blocks=pending/'blocks.json';ready=pending/'input'
            with build_phase(edition,date,'original_archive_index'):
                directory=index_original_dump.write_directory(xml,Path(downloads),blocks,workers,count_pages=True)
            if any(_staged_path_stamp(path)!=stamp for path,stamp in before.items()):
                raise ValueError('Original archives changed during indexing')
            # Bind the producer's result before changing only its final location.
            checksum=hashlib.sha256()
            for fragment in json.JSONEncoder(separators=(',',':')).iterencode(directory):
                checksum.update(fragment.encode())
            checksum.update(b'\n')
            expected=checksum.hexdigest()
            # The reader authenticates and parses the persisted directory next;
            # do not overlap it with another whole JSON string/bytes or old tree.
            del directory
            marker=index_original_dump.prepare_build_input(ready,blocks,expected,xml,Path(downloads))
            os.rename(blocks,ready/'blocks.json')
            marker['block_directory']['path']=str(selected/'blocks.json')
            with (ready/'.complete.json').open('w') as stream:
                json.dump(marker,stream,separators=(',',':'));stream.write('\n')
                stream.flush();os.fsync(stream.fileno())
            descriptor=os.open(ready,os.O_RDONLY|os.O_DIRECTORY)
            try:os.fsync(descriptor)
            finally:os.close(descriptor)
            os.rename(ready,selected)
            descriptor=os.open(container,os.O_RDONLY|os.O_DIRECTORY)
            try:os.fsync(descriptor)
            finally:os.close(descriptor)
        verified=before
        selected_staged_input_root(items,selected,output,raw_shard_root,extraction_cache_root)
        validated_staged_dump(xml,selected)
        return selected,verified


def verify_original_download(source, item, indexed):
    """Reuse only this invocation's successful index hash and unchanged physical identity."""
    if source in indexed:
        if _staged_path_stamp(source)!=indexed[source] or indexed[source][3]!=item['size']:
            raise ValueError('Indexed original archive changed before ordinary verification')
        return
    if not source.is_file() or source.stat().st_size!=item['size'] or digest(source)!=item['sha1']:
        raise ValueError(f'Missing or unverified download: {source}')


def _repack_has_consumers(workspace,state=None):
    # Inspect only the selected workspace's direct members. Unknown downstream
    # outputs may depend on these coordinates too; never delete them to guess.
    if not workspace.is_dir():return False
    if os.path.lexists(workspace/'input'/'extraction-cache'):return True
    if state is None and (workspace/'state.json').is_file():
        try:state=read_build_envelope(workspace/'state.json')
        except (OSError,ValueError):return True
    raw=state.get('raw_shards_path') if isinstance(state,dict) else None
    if raw is not None:
        if not isinstance(raw,str) or not Path(raw).is_absolute():return True
        path=Path(raw)
        if os.path.lexists(path):
            if path.is_symlink() or not path.is_dir():return True
            try:
                members=path.iterdir()
                member=next(members,None)
                if member is not None:
                    if member.name!=RAW_SHARD_OWNER or next(members,None) is not None:return True
                    # A verified custody marker has no shard offsets and may
                    # already exist when the ordinary first repack starts.
                    external_raw_shards(workspace,path)
            except (OSError,ValueError):return True
    return any(path.name not in ('input','state.json','state.part') for path in workspace.iterdir())


def normal_repack_selection(items, workspace, *, clean_new=False):
    """Select a recipe before any reset; retain one verified stage read."""
    xml=current_xml_inputs(items)
    if effective_stage_part_order(xml,STAGE_PART_ORDER_RANGE) is None:
        return None,None  # All 193 identical-order editions keep stock behavior.
    cache=workspace/'input';marker=cache/'.complete.json';checked=None
    if marker.is_file():stage_part_order(read_small_json(marker))
    if cache.is_dir():
        try:checked=validated_staged_dump(xml,cache)
        except (OSError,ValueError,json.JSONDecodeError):pass
    state_present=(workspace/'state.json').is_file()
    state=read_build_envelope(workspace/'state.json') if state_present else {}
    recorded=state.get('stage_part_order')
    if recorded not in (None,STAGE_PART_ORDER_RANGE):
        raise ValueError('Unknown workspace staged XML part order')
    consumers=_repack_has_consumers(workspace,state)
    if checked is not None:
        order=stage_part_order(checked[0])
        if state_present and recorded!=order and consumers:
            raise ValueError('Staged XML part order differs from existing workspace; restore the selected stage')
        return order,checked
    if consumers:
        raise ValueError('Existing workspace requires its authenticated staged dump; restore it before replay (existing files preserved)')
    if recorded is not None:
        expected=[[item['name'],item['size'],item['sha1']]for item in sorted(items,key=lambda row:row['name'])]
        edition,date=phase_identity(items)
        if state.get('version')!=SHARD_STATE_VERSION or state.get('edition')!=edition or state.get('date')!=date or state.get('files')!=expected:
            raise ValueError('Workspace part-order ledger does not bind these inputs')
        return recorded,None
    return effective_stage_part_order(xml,STAGE_PART_ORDER_RANGE) if clean_new else None,None


def _checked_repack(items,cache,checked):
    record,before=checked
    expected={cache/name for name in ('pages.xml.zst','pages-index.txt.bz2','.complete.json')}
    if set(before)!=expected or read_small_json(cache/'.complete.json')!=record:
        raise ValueError('Verified staged dump changed before reuse')
    changed=False
    for path,want in before.items():
        value=path.lstat()
        actual=(value.st_dev,value.st_ino,value.st_mode,value.st_size,value.st_mtime_ns,value.st_ctime_ns)
        if path.is_symlink():raise ValueError('Verified staged dump changed before reuse')
        changed=changed or actual!=want
    # An owned workspace reset can unlink aliases and change ctime. Recheck
    # actual bytes on any drift; do not invent a custody refresh or reject a
    # valid cache merely because that reset happened after the first check.
    if changed:return validated_staged_dump(items,cache)
    return record,before


def _repack_stream_identity(record):
    # A receipt for the owned producer's specific verified input and output
    # pair; relabelling only input_sha256 must not carry this result forward.
    return ['compressed-stream-sha1-v2',record['input_sha256'],record['dump_sha256'],record['index_sha256'],record['source_pages']]


def _verify_repack_source(items,downloads,dump,record,*,owned):
    # Reviewed editions already matched the original decoded SHA-256 in
    # validated_staged_dump. Never trust a borrowed marker to vouch for its
    # own source. Old owned seals are read without rewriting or copying them.
    if reviewed_archive_census(items) is not None:
        return
    if owned and record.get('archive_verification')==_repack_stream_identity(record):
        return
    if downloads is None:
        raise ValueError('Original downloads are required to verify a borrowed repack')
    from page_index_audit import FramePageMarkers, check_source_repack
    original_hash=hashlib.sha256()
    original_pages=FramePageMarkers()
    original_size=0
    for source,item in _stage_input_parts(items,downloads,stage_part_order(record)):
        with _stage_archive_reader(source,None,0,item) as original:
            while chunk:=original.read(1024*1024):
                original_hash.update(chunk)
                original_pages.feed(chunk)
                original_size+=len(chunk)
    census=dict(decoded_xml_sha256=original_hash.hexdigest(),pages=original_pages.finish('original XML'))
    check_source_repack(dump,dump.parent/'pages-index.txt.bz2',record,census,original_size,len(items))


def cached_shard_dump(items, downloads, workspace, workers=4, *, part_order=None, _validated=None):
    """Reuse only a completed, content-verified repack for these XML inputs."""
    part_order=effective_stage_part_order(items,part_order)
    edition,date=phase_identity(items)
    cache=workspace/'input'
    dump=cache/'pages.xml.zst'
    index=cache/'pages-index.txt.bz2'
    marker=cache/'.complete.json'
    with build_phase(edition,date,'cache_verification') as result:
        if cache.is_symlink(): raise ValueError(f'Unsafe cached dump path: {cache}')
        input_hash=dump_input_fingerprint(items,part_order=part_order)
        sensitive=effective_stage_part_order(items,STAGE_PART_ORDER_RANGE) is not None
        record=None
        if _validated is not None:
            record,_=_checked_repack(items,cache,_validated)
        elif sensitive and marker.is_file():
            stage_part_order(read_small_json(marker))
        if _validated is None and cache.is_dir() and not any(path.is_symlink() for path in (dump,index,marker)):
            try:
                record,_=validated_staged_dump(items,cache)
            except (FileNotFoundError,ValueError):
                if reviewed_archive_census(items) is not None and _repack_has_consumers(workspace):
                    raise  # An existing consumer may depend on this exact repack.
        if record is not None:
            # A valid stage in isolation need not be the stage selected for
            # this build. Never hand its offsets to the wrong workspace plan.
            if record['version']!=DUMP_STAGING_VERSION or record['input_sha256']!=input_hash:
                raise ValueError('Verified repack differs from selected inputs or part order')
            _verify_repack_source(items,downloads,dump,record,owned=True)
            result.update(cache_hit=True,compressed_bytes=record['dump_size'])
            print(f'Reusing verified staged dump: {dump}',flush=True)
            return dump
        result['cache_hit']=False
    if sensitive and _repack_has_consumers(workspace):
        raise ValueError('Existing workspace requires its authenticated staged dump; restore it before replay (existing files preserved)')
    if os.path.lexists(cache/'extraction-cache'):
        raise ValueError('Replacing the staged dump would discard its extraction cache; existing files preserved')
    if not sensitive and any(os.path.lexists(p) for p in (dump,index,marker)) and _repack_has_consumers(workspace):
        raise ValueError('Cannot replace a damaged staged dump while existing consumers may depend on its frame offsets')
    def populate(destination):
        metadata={}
        stage_seekable_dump(items,downloads,destination,metadata,workers,
                            **({'part_order':part_order} if part_order is not None or sensitive else {}))
        record=dict(metadata,version=DUMP_STAGING_VERSION,input_sha256=input_hash)
        record['archive_verification']=_repack_stream_identity(record)
        census=reviewed_archive_census(items)
        if census is not None:
            from page_index_audit import check_reviewed_repack
            check_reviewed_repack(destination/dump.name,destination/index.name,record,census)
        pending=destination/'.complete.part'
        pending.write_text(json.dumps(record,sort_keys=True)+'\n')
        os.replace(pending,destination/marker.name)

    try:
        prior=read_small_json(marker)
    except FileNotFoundError:
        replace_sealed=False
    except ValueError:
        replace_sealed=True  # Cannot establish the prior identity; preserve it on failure.
    else:
        replace_sealed=not isinstance(prior,dict) or prior.get('input_sha256')!=input_hash
    if replace_sealed:
        # Different selected inputs. Do not destroy an older generation if the
        # new archive changes, disk fills, or decoding is interrupted. Stage
        # once; exchange directory names only after the new marker is closed.
        known={dump.name,index.name,marker.name}
        if (_repack_has_consumers(workspace) or
                any(p.name not in known or p.is_symlink() or not p.is_file() for p in cache.iterdir())):
            raise ValueError('Cannot replace a repack with existing consumers or unknown files')
        # Keep private candidates beside the workspace, not among the
        # downstream consumers whose presence must block replacement. An
        # interrupted attempt is never reused or removed by another build.
        replacement=artifact_path(workspace.parent/('.repack-'+uuid.uuid4().hex))
        artifact_path(cache)
        replacement.mkdir()
        try:
            populate(replacement)
            _atomic_rename(replacement,cache,2,'Atomic repack replacement is unavailable')
        finally:
            remove_artifact_tree(replacement)
    else:
        if cache.exists():
            if not cache.is_dir(): raise ValueError(f'Unsafe cached dump path: {cache}')
            remove_artifact_tree(cache)
        cache.mkdir()
        populate(cache)
    return dump


def expander_ready(root, auxiliary_hashes=None, interwiki_sha=None, page_links_sha=None, page_redirects_sha=None):
    marker=root/'.incomplete'
    expander=root/'.bundle-expander'
    try: ready=marker.read_text()=='expander ready'
    except OSError: return False
    if not (ready and not (expander/'.incomplete').exists() and (expander/'page-index.tsv').is_file() and (expander/'dict-bundle-expander').is_file() and (expander/'namespace-registry.tsv').is_file()):return False
    try:
        if interwiki_sha is not None and sha256_file(expander/'interwiki-map.tsv')!=interwiki_sha:return False
        if interwiki_sha is None and (expander/'interwiki-map.tsv').exists():return False
        if page_links_sha is not None and sha256_file(expander/'wikibase-page-links.tsv')!=page_links_sha:return False
        if page_links_sha is None and 'wikibase-page-links' not in (auxiliary_hashes or {}) and (expander/'wikibase-page-links.tsv').exists():return False
        if page_redirects_sha is not None and sha256_file(expander/'page-redirects.tsv')!=page_redirects_sha:return False
        if page_redirects_sha is None and (expander/'page-redirects.tsv').exists():return False
        return all(sha256_file(expander/(auxiliary_snapshot_filename(name)))==digest for name,digest in (auxiliary_hashes or {}).items()
                   if name!='wikibase-page-links' or page_links_sha is None)
    except OSError:return False


def run_checked(command, *, env=None):
    subprocess.run(command,cwd=PROJECT,check=True,env=env)


def phase_event(edition, date, name, event, **fields):
    try:
        record=dict(edition=edition,date=date,phase=name,event=event,**fields)
        print('BUILD_PHASE '+json.dumps(record,sort_keys=True,separators=(',',':')),flush=True)
    except Exception:
        # Observability must never change the result of a build stage.
        pass


@contextmanager
def build_phase(edition, date, name, *, measure_reaped_children=False, **fields):
    started=time.monotonic()
    # Inclusive CPU of this process (all its threads), excluding child processes.
    try: cpu_started=time.process_time()
    except Exception: cpu_started=None
    child_start = None
    if measure_reaped_children:
        try: child_start = resource.getrusage(resource.RUSAGE_CHILDREN)
        except OSError: pass
    phase_event(edition,date,name,'start',**fields)
    result=dict(fields)
    status='failure'
    try:
        yield result
        status='success'
    finally:
        cpu_fields={}
        if child_start is not None:
            # Process-wide window may include concurrent edition children.
            try:
                usage = resource.getrusage(resource.RUSAGE_CHILDREN)
                cpu_fields['process_reaped_children_cpu_seconds'] = round(
                    usage.ru_utime - child_start.ru_utime + usage.ru_stime - child_start.ru_stime, 6)
                cpu_fields['process_reaped_children_input_blocks'] = usage.ru_inblock - child_start.ru_inblock
                cpu_fields['process_reaped_children_major_faults'] = usage.ru_majflt - child_start.ru_majflt
            except OSError: pass
        if cpu_started is not None:
            try: cpu_fields['self_cpu_seconds']=round(time.process_time()-cpu_started,6)
            except Exception: pass  # Optional timing cannot replace the stage result.
        phase_event(edition,date,name,'end',status=status,seconds=round(time.monotonic()-started,3),**(result|cpu_fields))


def timed_run(command, edition, date, phase, *, native_working_directory=None, env=None, **fields):
    if native_working_directory is not None:
        fields=dict(fields,native_working_directory=str(native_working_directory))
    with build_phase(edition,date,phase,**fields):
        if native_working_directory is None:
            if env is None:run_checked(command)
            else:run_checked(command,env=env)
        else:
            subprocess.run(command,cwd=native_working_directory,check=True,env=env)


BLOB_TOOL_NAMES = ('dict-blob-build', 'dict-blob-merge', 'dict-blob-verify')


def require_native_tool_directory(prefix):
    for path in (prefix/'bin',prefix,*prefix.parents):
        if path.is_symlink() or (path.exists() and not path.is_dir()):
            raise ValueError('Invalid native blob tool installation directory: '+str(path))


def require_private_native_tool(path):
    info=path.lstat()
    if not stat.S_ISREG(info.st_mode) or not info.st_mode & 0o111 or info.st_nlink!=1:
        raise ValueError('Native blob tool must be a private regular executable: '+str(path))
    return info


def native_tool_stamp(path):
    for parent in (path.parent, *path.parent.parents):
        if parent.is_symlink():
            raise ValueError('Prepared native tool parent is a symlink: '+str(parent))
    info=path.lstat()
    if not stat.S_ISREG(info.st_mode) or not info.st_mode & 0o111 or info.st_mode & 0o222:
        raise ValueError('Prepared native tool is not a read-only executable: '+str(path))
    return (info.st_dev,info.st_ino,info.st_size,info.st_mtime_ns,info.st_ctime_ns,info.st_mode)


def figure_compatibility_paths(snapshots):
    snapshots=snapshots or {}
    if not set(FIGURE_SNAPSHOT_FILES).intersection(snapshots):return None
    require_figure_inputs(snapshots,required=True)
    names=('namespace-registry',*FIGURE_SNAPSHOT_FILES)
    if any(name not in snapshots for name in names):
        raise ValueError('Figure compatibility requires the selected namespace input')
    paths=tuple(Path(snapshots[name]) for name in names)
    if any(not path.is_absolute() for path in paths):
        raise ValueError('Figure compatibility requires absolute selected paths')
    return paths


def check_figure_compatibility(tool, paths, edition, date):
    if paths is None:return
    if len(paths)!=5:raise ValueError('Incomplete Figure compatibility input tuple')
    def identities():
        values=[]
        for path in paths:
            path=Path(path)
            info=path.lstat()
            if not path.is_absolute() or not stat.S_ISREG(info.st_mode):
                raise ValueError('Unsafe Figure compatibility input')
            values.append((info.st_dev,info.st_ino,info.st_mode,info.st_size,info.st_mtime_ns,info.st_ctime_ns))
        return tuple(values)
    before=identities()
    # This is the selected Writer's bounded capability check, not acceptance of
    # file records or batch bodies. Ordinary Writer replay remains mandatory.
    tool.run(['--check-figure-compatibility',*(str(path) for path in paths)],
        edition,date,'figure_input_compatibility',compatibility_only=True,full_input_validation=False)
    if identities()!=before:raise ValueError('Figure compatibility inputs changed during check')


class PreparedBlobTool:
    def __init__(self, path):
        self.path=path
        self.stamp=native_tool_stamp(path)
        self.runtime_identity=None
        if getattr(_PREPARED_SOURCE,'request',None) is not None:
            import extraction_cache as cache
            self.runtime_identity=cache.tool_identity(path)
            self.sha256=self.runtime_identity['extractor_sha256']
        else:
            self.sha256=sha256_file(path)
        self.require_unchanged()

    def require_unchanged(self):
        if native_tool_stamp(self.path)!=self.stamp:
            raise ValueError('Prepared native tool changed: '+str(self.path))

    def command(self, args):
        retained=getattr(self,'retained_roles',None)
        if retained is not None:
            retained.require_unchanged()
            retained.require_command(self.path.name, args)
        self.require_unchanged()
        return [str(self.path),*args]

    @contextmanager
    def invocation(self, args):
        generation=getattr(_PREPARED_SOURCE,'value',None)
        if generation is not None:
            generation.require_unchanged(full_context=False)
            if generation.tools.get(self.path.name) is not self:
                raise ValueError('Native command does not use the authorized prepared tool')
        command=self.command(args)
        try:
            yield command,getattr(self,'native_working_directory',None)
        finally:
            self.require_unchanged()
            if generation is not None:generation.require_unchanged(full_context=False)
            retained=getattr(self,'retained_roles',None)
            if retained is not None:retained.require_unchanged()

    def run(self, args, edition, date, phase, **fields):
        if 'native_working_directory' in fields:
            raise ValueError('Selected native working directory cannot be overridden')
        with self.invocation(args) as (command,directory):
            if directory is not None:
                fields=dict(fields,native_working_directory=directory)
            timed_run(command,edition,date,phase,**fields)


RETAINED_NATIVE_ROLE_NAMES = (*BLOB_TOOL_NAMES, 'dict-bundle-build')
RETAINED_EXPANDER_ABI_PATHS = (
    'src/lua/abi/globals.zig', 'src/lua/abi/static_fields.zig',
    'src/lua/runtime/llvm_abi.zig', 'src/lua/runtime/static_literal_format.zig',
    'src/lua/program_metadata.zig')
RETAINED_NATIVE_ABI_PATHS = (
    'src/encoder/blob_format.zig', 'src/encoder/blob_catalog.zig',
    'src/encoder/presentation_codec.zig', 'src/encoder/presentation_types.zig',
    'src/lua/bundle_protocol.zig', 'src/ffi/dict.h',
    'src/lua/runtime/value_leaf.zig', *RETAINED_EXPANDER_ABI_PATHS)
# Existing extraction_cache ABI_FILES, LIVE_LEAF_SOURCE_PATHS and completed
# producer policy. These are actually read at build time, unlike Writer source.
# These are process interfaces, not replacements for each artifact's complete
# authenticated compilation projection. The merger copies opaque payloads;
# the retained bundle driver is restricted to expander-only commands.
RETAINED_NATIVE_ROLE_ABI_INTERFACES = (
    ('blob-envelope', ('dict-blob-build', 'dict-blob-merge', 'dict-blob-verify'),
     ('src/encoder/blob_format.zig', 'src/encoder/blob_catalog.zig')),
    ('presentation-wire', ('dict-blob-build', 'dict-blob-verify'),
     ('src/encoder/presentation_codec.zig', 'src/encoder/presentation_types.zig')),
    # The Writer communicates with the selected worker through this wire
    # protocol. Blob tools never execute or import the worker's Lua C ABI.
    # Each role still authenticates its complete original source projection;
    # the driver separately binds its own live ABI and paired runtime inputs.
    ('expansion-wire', ('dict-blob-build', 'dict-bundle-build'),
     ('src/lua/bundle_protocol.zig',)),
)
RETAINED_BUNDLE_RUNTIME_SOURCES = (
    *RETAINED_EXPANDER_ABI_PATHS, 'src/lua/value_leaf_build.zig',
    'src/lua/runtime/value_leaf.zig', 'build.zig', 'tools/bundle_build.zig',
    'tools/extraction_cache.py')
RETAINED_BUNDLE_DEPENDENCIES = frozenset((
    'pipeline_paths', 'modules', 'llvm', 'worker_object', 'value_leaf_bc',
    'worker_main_c', 'zig', 'clang', 'extraction_helper'))


def retained_inventory_paths(inventory, names, *, optional=False):
    """Join recorded names across layouts without inventing source members."""
    recorded = {}
    for name in inventory:
        current = producer_relative_path(name)
        if current in recorded:
            raise ValueError('Ambiguous retained source inventory path: ' + name)
        recorded[current] = name
    selected, requested = {}, set()
    for name in names:
        current = producer_relative_path(name)
        if current in requested:
            raise ValueError('Ambiguous retained source requirement: ' + name)
        requested.add(current)
        if current not in recorded:
            if optional:
                continue
            raise ValueError('Missing retained source inventory path: ' + name)
        selected[name] = recorded[current]
    return selected


def require_retained_role_projection(role, projection, inventory, compiled, *, full=False):
    entry_point = {
        'dict-blob-build': 'tools/blob_build.zig', 'dict-blob-merge': 'tools/blob_merge.zig',
        'dict-blob-verify': 'tools/blob_verify.zig', 'dict-bundle-build': 'tools/bundle_build.zig',
    }[role]
    abi = retained_inventory_paths(inventory, RETAINED_NATIVE_ABI_PATHS, optional=True)
    required = set(abi.values())
    if role in BLOB_TOOL_NAMES and (full or len(abi) != len(RETAINED_NATIVE_ABI_PATHS)):
        # A blob-only build need not compile the worker. Authenticate its
        # entire emitted graph and each interface it actually exchanges.
        required = set(retained_inventory_paths(inventory,
            (path for _, members, paths in RETAINED_NATIVE_ROLE_ABI_INTERFACES
             if role in members for path in paths)).values())
        required.update(inventory)
        required.update(retained_inventory_paths(inventory, compiled.get('files', compiled)).values())
    elif len(abi) != len(RETAINED_NATIVE_ABI_PATHS):
        raise ValueError('Retained native role lacks its source/ABI projection')
    required.add(source_inventory_key(inventory, entry_point))
    if not isinstance(projection, list) or not all(isinstance(p, str) for p in projection):
        raise ValueError('Retained native role lacks its source/ABI projection')
    selected = set(projection)
    if len(selected) != len(projection) or not required <= selected or not selected.issubset(inventory):
        raise ValueError('Retained native role lacks its source/ABI projection')


class RetainedNativeToolRoles:
    restored_original_generation = None

    def checked_restored_original(self):
        raise ValueError('Restored original requires its authenticated typed adapter')

    """Select caller-qualified roles, retaining their original source authority.

    This is a tool-selection boundary, not a qualification assessor. The caller
    must join its existing qualification and observed command/dependency proof.
    No receipt status or new schema is invented here. Original compilation
    payloads are authenticated from retained bytes/Git on ordinary paths. An
    exact closed initial generation retains those authenticated source facts
    without rereading unused compiler payloads; execution dependencies stay guarded.
    """
    def __init__(self, roles, *, zig_sha256=None, compiler_path=None):
        import copy
        if set(roles) != set(RETAINED_NATIVE_ROLE_NAMES):
            raise ValueError('Incomplete retained native tool roles')
        self.records = copy.deepcopy(roles)
        self.writer_reviewed_alias_sha256 = None
        self.initial_sealed_context = None
        self.initial_sealed_generation = self.records['dict-bundle-build'].pop('initial_sealed_generation', None)
        self.closed_whole_execution = self.records['dict-bundle-build'].pop('closed_whole_execution', None)
        self._closed_native_context_options = {}
        self.sealed_expander_recovery = self.records['dict-bundle-build'].pop('sealed_expander_recovery', None)
        self.writer_figure_transition = self.records['dict-blob-build'].pop('writer_figure_transition', None)
        if self.writer_figure_transition is not None and self.sealed_expander_recovery is not None:
            raise ValueError('Writer observation and pre-blob recovery transitions are distinct')
        if self.initial_sealed_generation is not None and (self.sealed_expander_recovery is not None or self.writer_figure_transition is not None):
            raise ValueError('Initial sealed adoption requires its own selection')
        if self.closed_whole_execution is not None and any(value is not None for value in (self.initial_sealed_generation,self.sealed_expander_recovery,self.writer_figure_transition)):
            raise ValueError('Closed whole execution requires its own selection')
        self.tools, self.inputs, self.input_identities, self.directories = {}, {}, {}, {}
        if (zig_sha256 is None) == (compiler_path is None):
            raise ValueError('Select one retained compiler identity')
        if compiler_path is not None:
            zig_sha256 = self.bind_input(compiler_path)['sha256']
        self.zig_sha256 = zig_sha256
        self.compilation_payloads = {}
        self.closed_native_origin=(self.closed_whole_origin() if self.closed_whole_execution is not None else
                                   self.closed_execution_origin() if self.initial_sealed_generation is not None else None)
        # Several roles often name the same compiled sources. Share their reads
        # for this selection only; these files can retire after verification.
        self._compilation_digests = {}
        shared_interfaces, shared_runtime = {}, None
        for role, row in self.records.items():
            artifact = row['artifact']
            path = Path(artifact['path'])
            if path.name != role or not path.is_absolute():
                raise ValueError('Retained native tool has the wrong role')
            if row['zig_sha256'] != zig_sha256:
                raise ValueError('Retained native tool compiler differs')
            source, compiled = retained_compilation_sources(row, self)
            inventory = source.get('files', source)
            compilation_reference = row['source'] if compiled == source else row['compiled_source_authority']
            fingerprint = compiled.get('fingerprint', compilation_reference['sha256'])
            if fingerprint != row['producer_source']:
                raise ValueError('Retained native tool source authority differs')
            root = Path(row['source_root'])
            if not root.is_absolute() or root.resolve() != root:
                raise ValueError('Unsafe retained native source root')
            if self.initial_sealed_generation is None:
                st=root.stat()
                self.directories[root]=(st.st_dev,st.st_ino,st.st_mode,st.st_uid)
            projection = row['source_paths']
            require_retained_role_projection(role, projection, inventory, compiled)
            payloads=row.get('source_payload_files',{})
            if not isinstance(payloads,dict) or not set(payloads)<=set(projection):
                raise ValueError('Retained source payload mapping differs from projection')
            payload_paths=[value.get('path') for value in payloads.values() if isinstance(value,dict)]
            if (len(payload_paths)!=len(payloads) or any(not isinstance(path,str) for path in payload_paths)
                    or len(set(payload_paths))!=len(payload_paths)):
                raise ValueError('Duplicate or unbound retained source payload')
            for relative in projection:
                if (not isinstance(relative, str) or Path(relative).is_absolute()
                        or '..' in Path(relative).parts or relative not in inventory):
                    raise ValueError('Unsafe retained native source projection')
                expected = inventory[relative]
                identity = (dict(expected,mode=source.get('modes',{}).get(relative,expected.get('mode',0o644)))
                            if self.initial_sealed_generation is not None else self.compilation_identity(row, relative))
                if (identity['bytes'] != expected['bytes'] or identity['sha256'] != expected['sha256']
                        or ('mode' in expected and identity['mode'] != expected['mode'])
                        or ('modes' in source and identity['mode'] != source['modes'][relative])):
                    raise ValueError('Retained native role source/ABI changed: '+relative)
            alias = retained_inventory_paths(projection, ('tools/reviewed_language_aliases.json',), optional=True)
            if role == 'dict-blob-build' and alias:
                # Keep the authenticated compiled authority, never a later read
                # of a compilation-only source copy that may have retired.
                native_inventory = compiled.get('files', compiled)
                native_alias = retained_inventory_paths(native_inventory, alias, optional=True)
                authority = native_inventory.get(native_alias.get('tools/reviewed_language_aliases.json'))
                if authority is not None:
                    self.writer_reviewed_alias_sha256 = authority['sha256']
            for interface, members, names in RETAINED_NATIVE_ROLE_ABI_INTERFACES:
                if role not in members:
                    continue
                identity = {name: (inventory[source_inventory_key(inventory, name)]['bytes'],
                                   inventory[source_inventory_key(inventory, name)]['sha256']) for name in names}
                if interface in shared_interfaces and identity != shared_interfaces[interface]:
                    raise ValueError('Retained roles have incompatible '+interface+' ABI sources')
                shared_interfaces[interface] = identity
            dependencies = row['dependencies']
            if not isinstance(dependencies, dict) or not {'zig', 'worker_object', 'value_leaf_bc', 'worker_main_c'} <= set(dependencies):
                raise ValueError('Retained native role compiler dependency missing')
            if role == 'dict-bundle-build' and not (RETAINED_BUNDLE_DEPENDENCIES |
                    {'runtime_source:'+name for name in RETAINED_BUNDLE_RUNTIME_SOURCES}) <= set(dependencies):
                raise ValueError('Retained bundle role lacks observed pipeline dependencies')
            for name, descriptor in dependencies.items():
                if name.startswith('runtime_source:'):
                    relative=name.removeprefix('runtime_source:')
                    if role!='dict-bundle-build' or relative not in RETAINED_BUNDLE_RUNTIME_SOURCES or descriptor['path']!=str(producer_source_path(root, relative)):
                        raise ValueError('Retained runtime source path differs')
                    if relative in RETAINED_EXPANDER_ABI_PATHS and descriptor['sha256']!=inventory[source_inventory_key(inventory, relative)]['sha256']:
                        raise ValueError('Retained live runtime ABI differs from compiled authority')
                if not self.execution_dependency(name):continue
                if self.initial_sealed_generation is not None and name == 'extraction_helper':
                    import extraction_cache as cache
                    if Path(cache.__file__).absolute() != Path(descriptor['path']):
                        raise ValueError('Initial sealed imported extraction helper differs')
                actual = self.bind_input(Path(descriptor['path']))
                if actual != descriptor:
                    raise ValueError('Retained native dependency differs: '+name)
                if name == 'zig' and descriptor['sha256'] != zig_sha256:
                    raise ValueError('Retained native compiler bytes differ')
            runtime = {name: (dependencies[name]['bytes'], dependencies[name]['sha256'])
                       for name in ('worker_object', 'value_leaf_bc', 'worker_main_c')}
            if shared_runtime is not None and runtime != shared_runtime:
                raise ValueError('Retained roles have incompatible runtime leaf dependencies')
            shared_runtime = runtime
            # Bind the old inventory descriptor as well as the source projection.
            source_identity = self.bind_input(Path(row['source']['path']))
            if any(source_identity[key] != value for key, value in row['source'].items()):
                raise ValueError('Retained native source metadata changed')
            actual = self.bind_input(path)
            if actual != artifact or not actual['mode'] & 0o111:
                raise ValueError('Retained native artifact bytes or mode differ')
            self.tools[role] = (None if self.closed_whole_execution is not None and role=='dict-bundle-build' else
                                self.bind_tool(role,path) if not actual['mode'] & 0o222 else None)
        del self._compilation_digests
        if self.initial_sealed_generation is not None:
            initial_sealed_generation(self.initial_sealed_generation, self)
            self.bind_input(Path(self.initial_sealed_generation['path']))
        if self.sealed_expander_recovery is not None:
            prepared_metadata(self.sealed_expander_recovery)
            self.bind_input(Path(self.sealed_expander_recovery['path']))
        if self.writer_figure_transition is not None:
            prepared_metadata(self.writer_figure_transition)
            self.bind_input(Path(self.writer_figure_transition['path']))
        self.require_unchanged()

    @staticmethod
    def closed_input_identity(path):
        """Current physical custody for a named ordinary input, including aliases."""
        path=Path(path)
        if not os.path.lexists(path):return None
        st=path.stat()
        route=[]
        for part in reversed((path,*path.parents)):
            observed=part.lstat()
            route.append([str(part),observed.st_dev,observed.st_ino,observed.st_mode,
                          observed.st_ctime_ns if part.is_symlink() else None,os.readlink(part) if part.is_symlink() else None])
        return dict(stamp=[st.st_dev,st.st_ino,st.st_mode,st.st_size,st.st_mtime_ns,st.st_ctime_ns,st.st_nlink],route=route)

    def closed_whole_origin(self):
        """Execute a closed worker; its failed whole attempt remains a failure."""
        import copy
        import extraction_cache as cache
        def auth(descriptor):
            if not isinstance(descriptor,dict) or set(descriptor)not in ({'path','bytes','sha256'},{'path','bytes','sha256','mode'}):
                raise ValueError('Invalid closed whole authority descriptor')
            path=Path(descriptor['path']);actual=self.bind_input(path)
            if 'mode'in descriptor and actual['mode']!=descriptor['mode']:
                raise ValueError('Closed whole authority mode changed')
            if any(actual[key]!=descriptor[key]for key in ('path','bytes','sha256')):
                raise ValueError('Closed whole authority changed')
            return path
        def metadata(descriptor):return json.loads(auth(descriptor).read_text())
        selected=metadata(self.closed_whole_execution)
        required={'ordinary_input','roles','execution_python','live_helper_application','input_stamps'}
        if not required<=set(selected)<=required|{'workspace_state'}:
            raise ValueError('Invalid closed whole execution selection')
        plan=metadata(selected['ordinary_input']);h=metadata(plan['normal_handoff'])
        if self.records!=metadata(selected['roles']):
            raise ValueError('Closed whole role selection changed')
        whole=plan.get('closed_whole_authority')
        if not isinstance(whole,dict) or plan.get('file_metadata_provider_update') is not None:
            raise ValueError('Closed whole execution requires its original failed whole authority')
        # Reuse the ordinary failed-whole lineage joins; no zero-page receipt is created.
        if not set(whole) == {'configuration', 'closure', 'attempt_result', 'producer_source', 'seal', 'wire_correspondence'}:
            raise ValueError('Closed whole lineage differs')
        closed = json.loads(auth(whole['closure']).read_text())
        attempt = json.loads(auth(whole['attempt_result']).read_text())
        if not closed['status'] == 'ALL-SELECTED-PHYSICALLY-CLOSED':
            raise ValueError('Closed whole lineage differs')
        if not all((closed[x] is True for x in ('physical_closure', 'cleanup_complete', 'source_guard_after', 'source_lease_released', 'locks_reacquired_same_inode', 'ps_owned_absent'))):
            raise ValueError('Closed whole lineage differs')
        evidence = closed['attempt_evidence'][whole['attempt_result']['path']]
        if not (evidence['result'] == whole['attempt_result'] and evidence['physical_closure'] is True and (evidence['source_guard_after'] is True)):
            raise ValueError('Closed whole lineage differs')
        if not all((attempt[x] is True for x in ('cleanup_proven', 'control_proven', 'source_guard', 'production_started'))):
            raise ValueError('Closed whole lineage differs')
        if not attempt['source_observation']['producer_inventory'] == whole['producer_source']:
            raise ValueError('Closed whole lineage differs')
        cfg = json.loads(auth(whole['configuration']).read_text())
        auth(whole['producer_source'])
        if not (cfg['production_preparations'] == [] and cfg['prepared_source_custody'] is False):
            raise ValueError('Closed whole lineage differs')
        if not closed['configuration'] == whole['configuration']:
            raise ValueError('Closed whole lineage differs')
        if not cfg['source']['inventory'] == whole['producer_source'] == closed['source_observation_after']['producer_inventory']:
            raise ValueError('Closed whole lineage differs')
        edition = attempt['edition']
        date = attempt['edition_build']['date']
        if not (attempt['edition_build']['edition'] == edition and cfg['date'] == date and (closed['selected_editions'] == [edition])):
            raise ValueError('Closed whole lineage differs')
        if not Path(h['expander_root']) == Path(cfg['output']) / edition / (date + '.shards') / 'expander/.bundle-expander':
            raise ValueError('Closed whole lineage differs')
        wire = json.loads(auth(whole['wire_correspondence']).read_text())
        if not (wire['old_configuration'] == whole['configuration'] and wire['old_source'] == whole['producer_source']):
            raise ValueError('Closed whole lineage differs')
        if not (wire['old_worker'] == h['worker'] and wire['old_seal'] == whole['seal'] and (wire['current_roles'] == h['normal_role_binding'])):
            raise ValueError('Closed whole lineage differs')
        if not (wire['standalone_wire_equal'] is True and wire['native_abi_equivalence_claimed'] is False):
            raise ValueError('Closed whole lineage differs')
        old_source = json.loads(auth(wire['old_source']).read_text())
        current_source = json.loads(auth(wire['current_writer_source']).read_text())
        current_map = json.loads(auth(h['normal_role_binding']).read_text())
        if not current_map['dict-blob-build']['source'] == wire['current_writer_source']:
            raise ValueError('Closed whole lineage differs')
        if not current_map['dict-blob-build']['artifact'] == h['writer']:
            raise ValueError('Closed whole lineage differs')
        if not ({pair['relative'] for pair in wire['source_pairs']} == {'src/lua/bundle_protocol.zig', 'tools/bundle_expander.zig'} and len(wire['source_pairs']) == 2):
            raise ValueError('Closed whole lineage differs')
        for pair in wire['source_pairs']:
            relative = pair['relative']
            old_name = source_inventory_key(old_source['files'], relative)
            current_name = source_inventory_key(current_source['files'], relative)
            if not (pair['old'] == old_source['files'][old_name] and pair['current'] == current_source['files'][current_name]):
                raise ValueError('Closed whole lineage differs')
            if not old_source['modes'][old_name] == current_source['modes'][current_name]:
                raise ValueError('Closed whole lineage differs')
            if not (pair['old']['bytes'] == pair['current']['bytes'] and pair['old']['sha256'] == pair['current']['sha256']):
                raise ValueError('Closed whole lineage differs')
            auth(pair['old'])
            auth(pair['current'])
        prepared = {name: h[name] for name in ('worker', 'metadata', 'source_receipt')}
        prepared['expander'] = h['expander_root']
        if not Path(whole['seal']['path']) == Path(prepared['expander']) / '.completed-expander.json':
            raise ValueError('Closed whole lineage differs')
        seal = json.loads(auth(whole['seal']).read_text())
        assets = {n: (size, digest) for n, size, digest in seal['identity']['assets']}
        for name, leaf in (('worker', 'dict-bundle-expander'), ('metadata', 'lua-program.meta')):
            if not Path(prepared[name]['path']) == Path(prepared['expander']) / leaf:
                raise ValueError('Closed whole lineage differs')
            if not (prepared[name]['bytes'], prepared[name]['sha256']) == assets[leaf]:
                raise ValueError('Closed whole lineage differs')
        if not Path(prepared['source_receipt']['path']) == Path(prepared['expander']) / 'extraction-source.json':
            raise ValueError('Closed whole lineage differs')
        if not plan['dump'] == h['dump']:
            raise ValueError('Closed whole lineage differs')
        if not Path(plan['dump']['path']) == Path(seal['identity']['source']['path']):
            raise ValueError('Closed whole lineage differs')
        if not set(plan['dump']) == {'path', 'bytes', 'physical'}:
            raise ValueError('Closed whole lineage differs')
        if not plan['dump']['physical'] == seal['identity']['source']['receipt']['source']:
            raise ValueError('Closed whole lineage differs')
        if not plan['dump']['bytes'] == plan['dump']['physical']['size']:
            raise ValueError('Closed whole lineage differs')
        restoration = wire.get('provider_restoration')
        if restoration is not None:
            if not set(restoration) == {'result', 'closure', 'input_authority', 'original_seal_archive'}:
                raise ValueError('Closed whole lineage differs')
            restored = json.loads(auth(restoration['result']).read_text())
            restored_close = json.loads(auth(restoration['closure']).read_text())
            restored_data = json.loads(auth(restoration['input_authority']).read_text())
            if not (restored_close['outcome'] == 'PASSED-PHYSICALLY-SOURCE-CLOSED' and restored_close['source_after'] is True and (restored_close['allocation_released'] is True) and (restored_close['derived_provider_restoration'] is True) and (restored_close['pages_executed'] == 0)):
                raise ValueError('Closed whole lineage differs')
            if not (restored_close['restoration_result'] == restoration['result'] and restored_close['input_authority'] == restoration['input_authority'] == restored['input_authority']):
                raise ValueError('Closed whole lineage differs')
            if not (restored['passed'] is True and restored['ready'] is True and (restored['source_after'] is True) and (restored['lua_pages_executed'] == 0) and (restored['compiler_executed'] is False) and (restored['worker_rebuilt'] is False)):
                raise ValueError('Closed whole lineage differs')
            if not all((restored[name] is True for name in ('original_native_producer_unchanged', 'logical_provider_identity_unchanged', 'original_source_receipt_unchanged', 'all_other_native_asset_stamps_unchanged', 'source_metadata_and_nlinks_unchanged'))):
                raise ValueError('Closed whole lineage differs')
            if not (restored['current_seal'] == restored_close['current_seal'] == whole['seal'] and restored['worker'] == restored_close['original_worker'] == h['worker']):
                raise ValueError('Closed whole lineage differs')
            if not restored['original_seal_archive'] == restored_close['original_seal_archive'] == restoration['original_seal_archive']:
                raise ValueError('Closed whole lineage differs')
            if not (restored_data['configuration'] == whole['configuration'] and restored_data['original_whole_closure'] == whole['closure'] and (restored_data['root'] == h['expander_root']) and (restored_data['dump'] == plan['dump']['path'])):
                raise ValueError('Closed whole lineage differs')
            if not (restored_data['original_seal']['path'] == whole['seal']['path'] and restored_data['original_seal']['sha256'] == restored['original_seal_sha256'] == restoration['original_seal_archive']['sha256']):
                raise ValueError('Closed whole lineage differs')
            archive = restoration['original_seal_archive']
            if not archive['bytes'] == restored_data['original_seal']['bytes']:
                raise ValueError('Closed whole lineage differs')
            original_seal = json.loads(auth(archive).read_text())
            for name in ('identity', 'origin_graph', 'link'):
                if not original_seal[name] == seal[name]:
                    raise ValueError('Closed whole lineage differs')
            if not (seal['provenance'] == 'ordinary-derived-provider-restoration' and seal['provider_update']['original_seal_sha256'] == archive['sha256']):
                raise ValueError('Closed whole lineage differs')
            expected_sources = {name + '.tsv': cfg['edition_options'][edition]['auxiliary_snapshots'][name] for name in ('category-stats', 'category-tree', 'wikibase-entities', 'wikibase-entity-terms')}
            if not (restored_data['sources'] == expected_sources and restored['aliases'] == restored_close['aliases'] == {name: value['path'] for name, value in expected_sources.items()}):
                raise ValueError('Closed whole lineage differs')
            for name, value in original_seal['runtime_stamps']['assets'].items():
                if name not in expected_sources:
                    if not (seal['runtime_stamps']['assets'][name] == value and seal['runtime_stamps']['snapshot_links'][name] == original_seal['runtime_stamps']['snapshot_links'][name]):
                        raise ValueError('Closed whole lineage differs')
            if not seal['runtime_stamps']['plans'] == original_seal['runtime_stamps']['plans']:
                raise ValueError('Closed whole lineage differs')
        elif not seal['provenance'] == 'ordinary-linked-expander':
            raise ValueError('Closed whole lineage differs')
        original_roles=metadata(h['normal_role_binding'])
        comparisons=[copy.deepcopy(value)for value in (original_roles,self.records)]
        for value in comparisons:value['dict-bundle-build']['dependencies'].pop('extraction_helper',None)
        if comparisons[0]!=comparisons[1]:
            initial_sealed_blob_successor(original_roles,self)
        executed=selected['execution_python']
        if set(executed)!={'builder','extraction_helper'}:raise ValueError('Invalid closed whole Python inputs')
        if Path(executed['builder']['path'])!=Path(__file__).absolute() or Path(executed['extraction_helper']['path'])!=Path(cache.__file__).absolute():
            raise ValueError('Closed whole loaded Python differs')
        for descriptor in executed.values():auth(descriptor)
        live=self.records['dict-bundle-build']['dependencies']['extraction_helper']
        if live!=executed['extraction_helper']:raise ValueError('Closed whole live helper selection differs')
        old_live=original_roles['dict-bundle-build']['dependencies']['extraction_helper']
        applications=selected['live_helper_application']
        if applications is None: applications=[]
        elif isinstance(applications,dict): applications=[applications]
        if not isinstance(applications,list):raise ValueError('Invalid closed whole helper application chain')
        if live!=old_live:
            if not applications:raise ValueError('Closed whole helper application is missing')
            cursor=old_live
            for descriptor in applications:
                application=metadata(descriptor)
                rows=[row for row in application['rows']if row['path'] in
                      ('tools/extraction_cache.py', producer_relative_path('tools/extraction_cache.py'))]
                if application.get('applied')is not True or len(rows)!=1:
                    raise ValueError('Closed whole live helper application differs')
                row=rows[0];before=row['before'];after=row['actual_post']
                recorded_after=row.get('after')
                if 'mode'in row:
                    mode=row['mode']
                else:
                    if (not isinstance(recorded_after,dict) or 'mode'not in before
                            or 'mode'not in recorded_after):
                        raise ValueError('Closed whole helper application lacks exact modes')
                    mode=before['mode']
                if (type(mode)is not int or mode!=live['mode'] or mode!=cursor['mode']
                        or any('mode'in value and (type(value['mode'])is not int or value['mode']!=mode)
                               for value in (before,after,recorded_after) if isinstance(value,dict))
                        or (recorded_after is not None and (not isinstance(recorded_after,dict)
                            or any(recorded_after.get(key)!=after.get(key)for key in ('bytes','sha256'))))):
                    raise ValueError('Closed whole helper application modes differ')
                if (after.get('path')!=cursor['path']
                        or any(before.get(key)!=cursor[key]for key in ('bytes','sha256'))
                        or before.get('mode',mode)!=mode
                        or after.get('mode',mode)!=mode):
                    raise ValueError('Closed whole live helper application chain differs')
                if before.get('path')!=cursor['path']:
                    # Applied receipts may retain their exact preimage separately
                    # from the canonical target; authenticate that owned snapshot.
                    preimage=Path(before['path'])
                    if (not preimage.is_absolute() or str(preimage)!=os.path.normpath(before['path'])
                            or preimage.stat().st_uid!=os.geteuid()):
                        raise ValueError('Unsafe closed whole helper preimage')
                    observed=self.bind_input(auth(before))
                    if observed['mode']!=mode:
                        raise ValueError('Closed whole helper preimage mode differs')
                cursor=dict(after,mode=mode)
            if cursor!=live:raise ValueError('Closed whole helper chain does not reach loaded helper')
        else:
            for descriptor in applications:metadata(descriptor)
        if (attempt.get('outcome')!='failed' or attempt.get('exit_code')!=1
                or attempt.get('accepted')is not None or attempt['edition_build'].get('status')!='failure'):
            raise ValueError('Closed whole attempt is not the original failed whole build')
        producer=seal['identity']['producer'];inventory=old_source['files']
        if (producer['abi']!=[[name,inventory[source_inventory_key(inventory, name)]['sha256']]for name in RETAINED_EXPANDER_ABI_PATHS]
                or producer['policy']!=[[name,[inventory[source_inventory_key(inventory, name)]['bytes'],inventory[source_inventory_key(inventory, name)]['sha256']]]for name in ('build.zig','tools/bundle_build.zig','tools/extraction_cache.py')]):
            raise ValueError('Closed whole executed ABI or producer policy differs')
        root=Path(prepared['expander']);dump=Path(plan['dump']['path'])
        for descriptor in prepared.values():
            if isinstance(descriptor,dict):auth(descriptor)
        self._closed_native_context_options={}
        custody=plan.get('metadata_custody_refresh')
        if custody is not None:
            if set(custody)!={'helper','authority','qualification'}:raise ValueError('Invalid closed whole custody selection')
            auth(custody['helper']);authority=metadata(custody['authority']);qualified=metadata(custody['qualification'])
            if (qualified.get('outcome')!='PASSED-PHYSICALLY-SOURCE-CLOSED'
                    or qualified.get('source_after')is not True or qualified.get('allocation_released')is not True
                    or authority['original_seal']!=whole['seal']
                    or authority['original_native_seal_archive']!=wire['provider_restoration']['original_seal_archive']
                    or authority['original_restoration_closure']!=wire['provider_restoration']['closure']
                    or authority['receipt']['original_seal_sha256']!=whole['seal']['sha256']
                    or any(custody['helper'][key]!=live[key]for key in ('bytes','sha256'))):
                raise ValueError('Closed whole metadata custody differs')
            repaired=metadata(authority['repaired_input_handoff'])
            if h['command']['argv'][h['command']['argv'].index('--figure-input-root')+1]!=str(Path(repaired['output_manifest']['path']).parent):
                raise ValueError('Closed whole repaired input selection differs')
            self._closed_native_context_options={'metadata_custody_refresh':authority['receipt']}
        context=cache.frozen_runtime_context(root,dump,whole['seal']['sha256'],**self._closed_native_context_options)
        if context is None or any(context[name]!=seal[name]for name in ('identity','origin_graph','link')):
            raise ValueError('Closed whole native context is not finalized')
        expected_rows={row['path']:row for row in h['normal_input_rows']}
        if len(expected_rows)!=len(h['normal_input_rows']) or set(selected['input_stamps'])!=set(expected_rows):
            raise ValueError('Closed whole input custody membership differs')
        self._closed_whole_input_stamps=selected['input_stamps']
        for name,row in expected_rows.items():
            current=self.closed_input_identity(name)
            if current!=self._closed_whole_input_stamps[name]:raise ValueError('Closed whole input custody changed')
            value=row['identity']
            if value is None:
                if current is not None:raise ValueError('Closed whole optional input appeared')
            else:
                st=Path(name).stat()
                if dict(device_major=os.major(st.st_dev),device_minor=os.minor(st.st_dev),inode=st.st_ino,size=st.st_size,mtime_ns=st.st_mtime_ns)!=value:
                    raise ValueError('Closed whole input identity changed')
        if cache.tool_identity(root/'dict-bundle-expander')!=seal['identity']['runtime_libraries'] or cache.unicode_case_identity()!=producer['unicode']:
            raise ValueError('Closed whole executed runtime libraries changed')
        self._closed_native_worker_stamp=cache._full_stamp((root/'dict-bundle-expander').stat())
        self._closed_library_routes={}
        libraries=[*seal['identity']['runtime_libraries']['libraries'],*[[row['path'],row['sha256']]for row in producer['unicode']['libraries']]]
        for name,digest in libraries:
            if self.bind_input(Path(name).resolve(strict=True))['sha256']!=digest:
                raise ValueError('Closed whole loaded library changed')
            self._closed_library_routes[name]=str(Path(name).resolve(strict=True))
        self._closed_whole_workspace_state=None
        if 'workspace_state'in selected:
            state_reference=selected['workspace_state'];state=metadata(state_reference)
            binding=state.get('native_generation',{})
            expected_sha=(restoration['original_seal_archive']['sha256'] if restoration is not None else whole['seal']['sha256'])
            if (state_reference['path']!=str(root.parent.parent/'state.json')
                    or state.get('edition')!=edition or state.get('date')!=date
                    or state.get('source')!=cfg['source'].get('fingerprint')
                    or state.get('now_unix')!=cfg.get('now_unix')
                    or not isinstance(binding,dict) or set(binding)!={'seal_sha256','dump','build_inputs'}
                    or binding['dump']!=str(dump) or binding['seal_sha256']!=expected_sha
                    or not isinstance(binding['build_inputs'],dict)
                    or binding['build_inputs'].get('source')!=state['source']
                    or not isinstance(binding['build_inputs'].get('auxiliary_snapshot_sha256'),dict)
                    or any(seal['identity']['providers'].get(auxiliary_snapshot_filename(name)) is None
                        or seal['identity']['providers'][auxiliary_snapshot_filename(name)][1]!=digest
                        for name,digest in binding['build_inputs']['auxiliary_snapshot_sha256'].items())):
                raise ValueError('Closed whole original workspace history differs')
            self._closed_whole_workspace_state=state
        self._closed_native_context=(root,dump,whole['seal']['sha256'])
        return context

    def _verified_provider_history(self, selected, result, plan, root, update, *, sitelinks_update):
        """Verify each provider-only change from the original seal to the live one."""
        import extraction_cache as cache
        original_reference = result['completed_expander_seal']
        update_kind = 'sitelinks' if sitelinks_update else 'file_metadata'
        update_references = []
        updates = [update]
        if isinstance(update,dict) and 'previous_update' in update:
            if not sitelinks_update or not isinstance(update['previous_update'],dict):
                raise ValueError('Only a declared sitelinks append may have a prior transition')
            updates = [update['previous_update'],
                       {key:value for key,value in update.items() if key!='previous_update'}]
        step_origin=original_reference
        for step_index,update in enumerate(updates):
            required={'result','closure','input_authority','original_seal_archive','current_seal','helper','snapshot_metadata_refresh_authority','wire_correspondence'}
            if not isinstance(update,dict) or set(update)!=required:
                raise ValueError('Invalid closed prepared Provider update selection')
            changed=prepared_metadata(update['result']);closed=prepared_metadata(update['closure']);data=prepared_metadata(update['input_authority'])
            if (closed.get('outcome')!='PASSED-PHYSICALLY-SOURCE-CLOSED'
                    or any(closed.get(k)is not True for k in ('source_after','source_lease_released','allocation_released','ready',update_kind+'_provider_update','old_native_producer_unchanged','logical_provider_identity_changed_only_'+update_kind,'source_metadata_nlinks_unchanged'))
                    or closed.get('pages_executed')!=0 or closed.get('worker_rebuilt')is not False
                    or any(changed.get(k)is not True for k in ('passed','ready','source_after','original_native_producer_unchanged','original_source_receipt_unchanged','logical_provider_identity_changed_only_'+update_kind,'all_other_native_asset_stamps_unchanged_except_bound_book_ctime','source_metadata_and_nlinks_unchanged'))
                    or changed.get('compiler_executed')is not False or changed.get('worker_rebuilt')is not False or changed.get('lua_pages_executed')!=0):
                raise ValueError('Prepared Provider update is not independently closed')
            seal=prepared_metadata(update['original_seal_archive'])
            if step_index == 0:
                origin_seal = seal
            else:
                previous = updates[0]
                if (changed.get('prior_provider_update_result') != previous['result']
                        or changed.get('prior_provider_update_closure') != previous['closure']
                        or changed.get('cumulative_original_seal_sha256') != original_reference['sha256']
                        or seal != previous_ready_seal):
                    raise ValueError('Prepared sitelinks append lost its exact prior transition')
            name='wikibase-sitelinks.tsv' if sitelinks_update else 'file-metadata.tsv'
            first_sitelinks=(sitelinks_update and name in seal['identity']['providers']
                and seal['identity']['providers'][name] is None)
            if first_sitelinks and (any(row[0]==name for row in seal['identity']['assets'])
                    or name in seal['runtime_stamps']['assets']
                    or name in seal['runtime_stamps']['snapshot_links']):
                raise ValueError('Initial sitelinks Provider origin is not absent')
            original_preparation=data.get('original_preparation')
            if first_sitelinks and 'original_preparation' not in data:
                # The closed first-provider transaction binds its original closure directly.
                if data.get('original_closure')!=selected['preparation_closure']:
                    raise ValueError('Initial sitelinks Provider original closure differs')
                original_preparation=prepared_metadata(data['original_closure']).get('preparation_result')
            if (closed.get('restoration_result')!=update['result'] or closed.get('input_authority')!=update['input_authority'] or changed.get('input_authority')!=update['input_authority']
                    or original_preparation!=selected['preparation_result'] or data.get('original_closure')!=selected['preparation_closure']
                    or data.get('root')!=str(root) or data.get('dump')!=plan['dump']['path'] or data.get('original_seal')!=step_origin
                    or data.get('helper')!=update['helper'] or changed.get('worker')!=result['worker'] or closed.get('original_worker')!=result['worker']
                    or changed.get('current_seal')!=update['current_seal'] or closed.get('current_seal')!=update['current_seal']
                    or changed.get('original_seal_archive')!=update['original_seal_archive'] or closed.get('original_seal_archive')!=update['original_seal_archive']
                    or any(update['original_seal_archive'][k]!=step_origin[k]for k in ('bytes','sha256'))
                    or changed.get('original_seal_sha256')!=step_origin['sha256']
                    or update['current_seal']['path']!=original_reference['path']):
                raise ValueError('Prepared Provider update changed original preparation or output origin')
            reference=update['current_seal']
            ready_reference = (updates[1]['original_seal_archive']
                if step_index == 0 and len(updates) == 2 else reference)
            if any(ready_reference[k] != reference[k] for k in ('bytes','sha256')):
                raise ValueError('Prepared sitelinks intermediate seal archive differs')
            ready_seal=prepared_metadata(ready_reference)
            baseline=seal
            refresh=update['snapshot_metadata_refresh_authority']
            if (data.get('snapshot_metadata_refresh_authority')!=refresh or changed.get('snapshot_metadata_refresh_authority')!=refresh or closed.get('snapshot_metadata_refresh_authority')!=refresh):
                raise ValueError('Prepared Provider metadata custody authority differs')
            if refresh is not None:
                authority=prepared_metadata(refresh)
                if authority.get('old_seal')!=step_origin:raise ValueError('Prepared Provider custody has another original seal')
                baseline=cache._snapshot_metadata_refresh(root,seal,step_origin['sha256'],authority['receipt'])
                update_references.append(refresh)
            wire=prepared_metadata(update['wire_correspondence'])
            if (wire.get('original_preparation')!=selected['preparation_result']
                    or wire.get('old_worker')!=result['worker'] or wire.get('dependency')!=data.get('dependency')
                    or wire.get('standalone_wire_equal')is not True or wire.get('native_abi_equivalence_claimed')is not False):
                raise ValueError('Prepared Provider update wire origin differs')
            if changed.get('current_seal_sha256')!=reference['sha256']:
                raise ValueError('Prepared Provider update current seal digest differs')
            source=data['selected_source'];name='wikibase-sitelinks.tsv' if sitelinks_update else 'file-metadata.tsv';value=[source['bytes'],source['sha256']]
            actual=self.bind_input(Path(source['path']))
            if any(actual[key]!=source[key]for key in ('path','bytes','sha256')):
                raise ValueError('Prepared Provider update source differs')
            if sitelinks_update:
                before=None
                if not first_sitelinks:
                    old_source=baseline['runtime_stamps']['snapshot_links'][name]
                    old=self.bind_input(Path(old_source))
                    if [old['bytes'],old['sha256']]!=baseline['identity']['providers'][name]:
                        raise ValueError('Prepared sitelinks original source differs')
                    before=Path(old_source).read_bytes()
                cache._sitelinks_append(before,Path(source['path']).read_bytes(),data.get('selected_rows'))
            expected=dict(baseline);expected['identity']=dict(baseline['identity']);expected['identity']['providers']=dict(baseline['identity']['providers'])
            expected['identity']['providers'][name]=value
            expected['identity']['assets']=[[name,*value]if row[0]==name else row for row in baseline['identity']['assets']]
            if first_sitelinks:
                expected['identity']['assets']=sorted([*baseline['identity']['assets'],[name,*value]])
            expected['runtime_stamps']=dict(baseline['runtime_stamps']);expected['runtime_stamps']['assets']=dict(baseline['runtime_stamps']['assets']);expected['runtime_stamps']['snapshot_links']=dict(baseline['runtime_stamps']['snapshot_links'])
            expected['runtime_stamps']['assets'][name]=ready_seal['runtime_stamps']['assets'][name]
            expected['runtime_stamps']['snapshot_links'][name]=source['path']
            expected['provenance']='ordinary-sitelinks-provider-update' if sitelinks_update else 'ordinary-file-metadata-provider-update'
            expected['provider_update']=dict(original_seal_sha256=original_reference['sha256'],previous_seal_sha256=step_origin['sha256'],original_providers={name:origin_seal['identity']['providers'][name]})
            if (expected!=ready_seal or changed.get('aliases')!={name:source['path']} or closed.get('aliases')!={name:source['path']}
                    or data['selected_source']['path']!=ready_seal['runtime_stamps']['snapshot_links'][name]):
                raise ValueError('Prepared Provider update exceeds its authorized data delta')
            update_references.extend([update[k]for k in ('result','closure','input_authority','original_seal_archive','helper','wire_correspondence')])
            update_references.append(ready_reference)
            previous_ready_seal=ready_seal
            step_origin=reference
        return origin_seal, ready_seal, reference, update_references

    def closed_execution_origin(self):
        """Authenticate the selected closed producer, never current compiler source."""
        import extraction_cache as cache
        selected,result,plan,workspace=initial_sealed_generation(self.initial_sealed_generation,self)
        original_reference=result['completed_expander_seal'];reference=original_reference
        root=workspace/'expander'/'.bundle-expander';deps=self.records['dict-bundle-build']['dependencies']
        sitelinks_update=selected.get('sitelinks_provider_update') is not None
        update=selected.get('sitelinks_provider_update',selected.get('file_metadata_provider_update'));update_references=[]
        if update is None:
            seal=prepared_metadata(reference);ready_seal=seal
        else:
            seal, ready_seal, reference, update_references = self._verified_provider_history(
                selected, result, plan, root, update, sitelinks_update=sitelinks_update)
        ready_seal_reference=reference
        producer=seal['identity']['producer']
        options = initial_sealed_context_options(selected, self,
            root=root, seal_reference=reference, original_dump=plan['dump'])
        dump = Path(selected.get('restored_dump', plan['dump'])['path'])
        context = cache.frozen_runtime_context(root,dump,reference['sha256'],**options)
        comparable = context
        if context is not None and options:
            comparable = dict(context)
            comparable['runtime_stamps'] = dict(context['runtime_stamps'])
            comparable['runtime_stamps']['assets'] = dict(context['runtime_stamps']['assets'])
            names = []
            if 'snapshot_metadata_refresh' in options:
                refresh = options['snapshot_metadata_refresh']
                names.extend(member['name'] for member in refresh.get('snapshots', [refresh]))
            if 'metadata_custody_refresh' in options:
                names.extend(options['metadata_custody_refresh']['names'])
            if 'extraction_metadata_refresh' in options:
                names.extend(options['extraction_metadata_refresh']['names'])
            if 'restored_indexes' in options:
                names.extend(cache.RESTORED_INDEX_NAMES)
            for name in names:
                comparable['runtime_stamps']['assets'][name] = ready_seal['runtime_stamps']['assets'][name]
        if seal.get('provenance')!='ordinary-linked-expander' or comparable != ready_seal:
            raise ValueError('Selected closed execution origin is not finalized')
        self._closed_native_context_options = options
        for field,dependency in (('runtime','worker_object'),('leaf','value_leaf_bc'),('main_c','worker_main_c')):
            if producer.get(field)!=[deps[dependency]['bytes'],deps[dependency]['sha256']]:
                raise ValueError('Closed execution native ABI artifact differs')
        for field,dependency in (('extractor','modules'),('llvm','llvm')):
            if producer.get(field,{}).get('extractor_sha256')!=deps[dependency]['sha256']:
                raise ValueError('Closed execution compiler artifact origin differs')
        if (producer.get('zig',{}).get('tool_sha256')!=deps['zig']['sha256']
                or producer.get('abi')!=[[name,deps['runtime_source:'+name]['sha256']] for name in RETAINED_EXPANDER_ABI_PATHS]
                or producer.get('policy')!=[[name,[deps['runtime_source:'+name]['bytes'],deps['runtime_source:'+name]['sha256']]] for name in ('build.zig','tools/bundle_build.zig','tools/extraction_cache.py')]
                or producer.get('clang',{}).get('tool',{}).get('extractor_sha256')!=deps['clang']['sha256']
                or producer.get('link_flags')!=['cc','-O2','-pthread','-lm','-lbz2','-lzstd','-lc']):
            raise ValueError('Closed execution producer source or ABI facts differ')
        assets={name:(size,digest) for name,size,digest in seal['identity']['assets']}
        for key,name in (('worker','dict-bundle-expander'),('metadata','lua-program.meta'),('source_receipt','extraction-source.json')):
            if assets.get(name)!=(result[key]['bytes'],result[key]['sha256']):
                raise ValueError('Closed execution output differs from authenticated preparation')
        for reference in (self.initial_sealed_generation,selected['preparation_result'],selected['preparation_closure'],
                          result['input_authority'],plan['roles'],reference,*update_references):
            actual=self.bind_input(Path(reference['path']))
            if any(actual[key]!=reference[key] for key in ('path','bytes','sha256')):
                raise ValueError('Closed execution authority changed')
        if 'snapshot_metadata_refresh' in selected:
            descriptor = selected['snapshot_metadata_refresh']
            actual = self.bind_input(Path(descriptor['path']))
            if any(actual[key] != descriptor[key] for key in ('path','bytes','sha256')):
                raise ValueError('Initial snapshot metadata refresh authority changed')
        worker_stamp=cache._full_stamp((root/'dict-bundle-expander').stat())
        if (cache.tool_identity(root/'dict-bundle-expander')!=seal['identity']['runtime_libraries']
                or cache.unicode_case_identity()!=producer['unicode']):
            raise ValueError('Closed execution worker runtime libraries changed')
        if cache._full_stamp((root/'dict-bundle-expander').stat())!=worker_stamp:
            raise ValueError('Closed execution worker changed during full authentication')
        self._closed_native_worker_stamp=worker_stamp
        self._closed_library_routes={}
        libraries=[*seal['identity']['runtime_libraries']['libraries'],
                   *[[row['path'],row['sha256']] for row in producer['unicode']['libraries']]]
        for name,digest in libraries:
            resolved=Path(name).resolve(strict=True)
            if self.bind_input(resolved)['sha256']!=digest:
                raise ValueError('Closed execution library bytes differ')
            self._closed_library_routes[name]=str(resolved)
        self._closed_native_context=(root,dump,ready_seal_reference['sha256'])
        return context

    def closed_execution_resolution(self, root):
        """Fresh loader paths and original stamps, not another whole ELF hash.

        Full tool/Unicode identities were authenticated at selection; prepared
        generation full-context/final checks retain their original full probes.
        """
        import extraction_cache as cache
        worker=root/'dict-bundle-expander'
        if cache._full_stamp(worker.stat())!=self._closed_native_worker_stamp:
            raise ValueError('Closed execution worker identity changed')
        observed=subprocess.run(['ldd',str(worker)],capture_output=True,text=True,check=True,
                                timeout=cache.identity_probe_timeout(30))
        libraries=set()
        for line in observed.stdout.splitlines():
            match=re.search(r'(?:=>\s*)?(/[^\s]+)\s*\(',line)
            if match:libraries.add(match[1])
            elif 'not found' in line:raise ValueError('Unresolved closed worker library')
        expected=self.closed_native_origin['identity']
        if libraries!={name for name,_ in expected['runtime_libraries']['libraries']}:
            raise ValueError('Closed execution library resolution changed')
        unicode_paths={str(Path(line.split(maxsplit=5)[5].strip()).resolve())
            for line in Path('/proc/self/maps').read_text().splitlines()
            if len(line.split(maxsplit=5))==6 and ('/libunistring.so' in line or '/libutf8proc.so' in line)}
        if (unicode_paths!={row['path'] for row in expected['producer']['unicode']['libraries']}
                or any(str(Path(name).resolve(strict=True))!=resolved for name,resolved in self._closed_library_routes.items())
                or cache._full_stamp(worker.stat())!=self._closed_native_worker_stamp):
            raise ValueError('Closed execution runtime resolution or worker changed')

    def execution_dependency(self, name):
        # runtime_source retains the closed worker's original producer policy.
        # The separate extraction_helper names the actually imported live Python.
        # Ordinary compilation still authenticates every dependency.
        return ((self.initial_sealed_generation is None and getattr(self,'closed_whole_execution',None) is None) or name in
                ('zig','extraction_helper'))

    def compilation_identity(self, row, relative):
        """Authenticate old payload custody, not a live source dependency.

        Git may hold byte-identical payloads after integration; that commit is
        not substituted for the original producer fingerprint/inventory.
        """
        payloads=row.get('source_payload_files',{})
        if relative in payloads:
            descriptor=payloads[relative]
            if (not isinstance(descriptor,dict) or set(descriptor)!={'path','bytes','sha256','mode'}
                    or type(descriptor['bytes'])is not int or descriptor['bytes']<0
                    or type(descriptor['mode'])is not int or not 0<=descriptor['mode']<=0o777
                    or not isinstance(descriptor['sha256'],str)
                    or re.fullmatch('[0-9a-f]{64}',descriptor['sha256'])is None):
                raise ValueError('Invalid retained source payload file authority')
            identity=self.bind_input(Path(descriptor['path']),retain=False)
            if identity!=descriptor:
                raise ValueError('Retained source payload file changed')
            return identity
        git=row.get('source_payload_git')
        if git is None:
            return self.bind_input(Path(row['source_root'])/relative,retain=False)
        if (not isinstance(git,dict) or set(git)!={'repository','commit'}
                or re.fullmatch('[0-9a-f]{40}',git['commit']) is None):
            raise ValueError('Invalid retained source payload Git authority')
        repository=Path(git['repository'])
        if not repository.is_absolute() or repository.resolve()!=repository or not repository.is_dir():
            raise ValueError('Unsafe retained source payload repository')
        key=(str(repository),git['commit'],relative)
        if key not in self.compilation_payloads:
            command=['git','--no-replace-objects','--literal-pathspecs']
            environment=dict(os.environ,GIT_NO_LAZY_FETCH='1')
            entry=subprocess.check_output([*command,'ls-tree','-z',git['commit'],'--',relative],
                cwd=repository,env=environment)
            rows=[value for value in entry.split(b'\0') if value]
            if len(rows)!=1:raise ValueError('Original source Git payload unavailable')
            metadata,name=rows[0].split(b'\t',1)
            mode,kind,oid=metadata.decode('ascii').split()
            if name.decode('utf8')!=relative or mode not in ('100644','100755') or kind!='blob':
                raise ValueError('Original source Git payload role differs')
            raw=subprocess.check_output([*command,'cat-file','blob',oid],cwd=repository,env=environment)
            self.compilation_payloads[key]=dict(bytes=len(raw),mode=int(mode[-3:],8),
                sha256=hashlib.sha256(raw).hexdigest())
        return dict(self.compilation_payloads[key])

    def bind_tool(self, role, path):
        tool=PreparedBlobTool(path)
        tool.retained_roles=self
        if role=='dict-bundle-build':tool.native_working_directory=Path(self.records[role]['source_root'])
        return tool

    def install_role(self, role, workspace, *, for_initial_adoption=False):
        if role=='dict-bundle-build' and (self.initial_sealed_generation is not None or getattr(self,'closed_whole_execution',None) is not None):
            raise ValueError('Selected initial sealed generation cannot prepare bundle driver')
        # Use the existing private native-tools install location. Never chmod
        # or overwrite an origin in the shared Zig artifact cache.
        self.require_unchanged()
        artifact=self.records[role]['artifact']
        origin_mode = artifact['mode']
        mode = origin_mode & ~0o222
        if for_initial_adoption:
            if origin_mode & ~0o777 or (origin_mode & 0o500) != 0o500:
                raise ValueError('Unsafe origin mode for initial sealed tool installation')
            mode = 0o555
        prefix=(workspace/'native-blob-tools').absolute()
        require_native_tool_directory(prefix)
        (prefix/'bin').mkdir(parents=True,exist_ok=True)
        target=prefix/'bin'/role
        if target.exists() or target.is_symlink():
            info = require_private_native_tool(target)
            if (sha256_file(target) != artifact['sha256'] or target.stat().st_size != artifact['bytes']
                    or (for_initial_adoption and stat.S_IMODE(info.st_mode) != mode)):
                raise ValueError('Existing private native role differs')
        else:
            with tempfile.NamedTemporaryFile(dir=target.parent, prefix=target.name+'.', suffix='.part') as output:
                temporary = Path(output.name)
                with Path(artifact['path']).open('rb') as source:
                    # A private CoW inode preserves origin stamps and survives cache
                    # eviction without duplicating immutable executable extents.
                    try:
                        fcntl.ioctl(output.fileno(),0x40049409,source.fileno())  # Linux FICLONE
                    except OSError as error:
                        import errno
                        if error.errno not in (errno.EXDEV,errno.EOPNOTSUPP,errno.ENOTTY,errno.EINVAL,errno.ENOSYS):
                            raise
                        output.seek(0);output.truncate();source.seek(0)
                        shutil.copyfileobj(source,output,1024*1024)
                output.flush()
                self.require_unchanged()
                if sha256_file(temporary)!=artifact['sha256'] or temporary.stat().st_size!=artifact['bytes']:
                    raise ValueError('Private native role copy differs')
                temporary.chmod(mode)
                # Link the verified copy without overwriting an existing installation.
                os.link(temporary,target)
        require_private_native_tool(target)
        tool = self.bind_tool(role, target)
        if for_initial_adoption and (tool.sha256 != artifact['sha256'] or tool.stamp[2] != artifact['bytes']
                                     or stat.S_IMODE(tool.stamp[-1]) != mode):
            raise ValueError('Initial sealed private native role bytes or mode differ')
        tool.retained_install_mode = mode
        self.tools[role] = tool
        self.require_unchanged()

    # Set only when the caller supplies an authenticated on-disk role selection.
    phase_provenance_reference = None

    def _checked_records(self):
        self.require_unchanged()
        return self.records

    def provenance(self):
        import copy
        return copy.deepcopy(self._checked_records())

    def phase_provenance_fields(self, records):
        import copy
        reference = self.phase_provenance_reference
        if reference is not None and reference['bytes'] >= NATIVE_ROLE_DETAILS_MIN_BYTES:
            try:
                if prepared_metadata(reference) == records:
                    return {'native_role_provenance_ref': dict(reference)}
            except (ValueError, OSError, RecursionError):
                # A missing or changed telemetry source still permits a full inline record.
                pass
        return {'native_role_provenance': copy.deepcopy(records)}

    def prepared_dispatch(self):
        """Snapshot existing dispatch guards for explicit parent authorization."""
        import copy
        self.require_unchanged()
        if ((self.initial_sealed_generation is None and self.closed_whole_execution is None) or self.sealed_expander_recovery is not None
                or self.writer_figure_transition is not None or self.initial_sealed_context is None):
            raise ValueError('Prepared retained custody requires an adopted initial sealed generation')
        selection = copy.deepcopy(self.records)
        kind='closed_whole_execution' if self.closed_whole_execution is not None else 'initial_sealed_generation'
        selection['dict-bundle-build'][kind]=copy.deepcopy(getattr(self,kind))
        return dict(selection=selection,
            inputs=[dict(identity=self.input_identities[path],stamp=list(stamp)) for path,stamp in self.inputs.items()],
            directories={str(path):list(value) for path,value in self.directories.items()},
            capture_directories={str(path):[*value[:-1],[str(member) for member in value[-1]]]
                for path,value in getattr(self,'borrowed_capture_directories',{}).items()},
            initial_context=[str(self.initial_sealed_context[0]),str(self.initial_sealed_context[1]),self.initial_sealed_context[2]])

    @classmethod
    def from_prepared_dispatch(cls, binding, *, _authenticated_origin=None):
        """Reopen only guards in an authenticated parent-bound generation record.

        Parent admission independently reconstructs the closed selection and
        derives its mandatory readset before authorizing this snapshot. Compilation payloads stay original
        provenance; this does not authorize recompilation or a new role choice.
        """
        import copy
        if not isinstance(binding,dict) or set(binding)!={'selection','inputs','directories','capture_directories','initial_context'}:
            raise ValueError('Invalid prepared retained dispatch binding')
        self=object.__new__(cls)
        self.records=copy.deepcopy(binding['selection'])
        self.initial_sealed_generation=self.records['dict-bundle-build'].pop('initial_sealed_generation',None)
        self.closed_whole_execution=self.records['dict-bundle-build'].pop('closed_whole_execution',None)
        if ((self.initial_sealed_generation is None)==(self.closed_whole_execution is None) or set(self.records)!=set(RETAINED_NATIVE_ROLE_NAMES)):
            raise ValueError('Prepared retained selection differs')
        self.sealed_expander_recovery=None;self.writer_figure_transition=None
        self.inputs={};self.input_identities={};self.directories={};self.borrowed_capture_directories={}
        self.tools={name:None for name in RETAINED_NATIVE_ROLE_NAMES}
        self.zig_sha256=self.records['dict-bundle-build']['zig_sha256'];self.compilation_payloads={}
        for row in binding['inputs']:
            identity=row['identity'];stamp=row['stamp'];path=Path(identity['path'])
            if (set(row)!={'identity','stamp'} or set(identity)!={'path','bytes','sha256','mode'}
                    or not path.is_absolute() or path in self.inputs
                    or not isinstance(stamp,list) or len(stamp)!=6 or any(type(value)is not int for value in stamp)
                    or identity['bytes']!=stamp[3] or identity['mode']!=stat.S_IMODE(stamp[2])
                    or not isinstance(identity['sha256'],str) or re.fullmatch('[0-9a-f]{64}',identity['sha256'])is None):
                raise ValueError('Invalid prepared retained input stamp')
            self.inputs[path]=tuple(stamp);self.input_identities[path]=copy.deepcopy(identity)
        for name,value in binding['directories'].items():
            if not isinstance(value,list) or len(value)!=4 or any(type(v)is not int for v in value):
                raise ValueError('Invalid prepared retained directory')
            self.directories[Path(name)]=tuple(value)
        for name,value in binding['capture_directories'].items():
            if not isinstance(value,list) or len(value)!=7 or any(type(v)is not int for v in value[:-1]):
                raise ValueError('Invalid prepared retained capture directory')
            self.borrowed_capture_directories[Path(name)]=(*value[:-1],tuple(Path(member) for member in value[-1]))
        context=binding['initial_context']
        if not isinstance(context,list) or len(context)!=3:
            raise ValueError('Invalid prepared initial context')
        self.initial_sealed_context=(Path(context[0]),Path(context[1]),context[2])
        if _authenticated_origin is None:
            derived=cls(binding['selection'],zig_sha256=self.zig_sha256)
        else:
            derived=_authenticated_origin
            if (not isinstance(derived,cls) or derived.records!=self.records
                    or derived.initial_sealed_generation!=self.initial_sealed_generation
                    or derived.closed_whole_execution!=self.closed_whole_execution
                    or derived.zig_sha256!=self.zig_sha256 or derived.closed_native_origin is None
                    or derived.sealed_expander_recovery is not None or derived.writer_figure_transition is not None):
                raise ValueError('Authenticated retained origin differs from prepared dispatch')
            # The normal constructor already checked closed source/ABI/producer
            # semantics. Recheck its live readset before using those same facts.
            derived.require_unchanged()
        self.closed_native_origin=derived.closed_native_origin
        self._closed_native_context_options=copy.deepcopy(getattr(derived,'_closed_native_context_options',{}))
        if 'restored_dump' in self._closed_native_context_options:
            self._restored_dump_binding = self._closed_native_context_options['restored_dump']
        if 'restored_indexes' in self._closed_native_context_options:
            self._restored_index_binding = self._closed_native_context_options['restored_indexes']
        self._closed_native_context=derived._closed_native_context
        self._closed_library_routes=derived._closed_library_routes
        self._closed_native_worker_stamp=derived._closed_native_worker_stamp
        if self.closed_whole_execution is not None:
            self._closed_whole_input_stamps=copy.deepcopy(derived._closed_whole_input_stamps)
            self._closed_whole_workspace_state=copy.deepcopy(derived._closed_whole_workspace_state)
        for path,identity in derived.input_identities.items():
            if self.input_identities.get(path)!=identity or self.inputs.get(path)!=derived.inputs[path]:
                raise ValueError('Prepared retained binding omitted a selected execution dependency')
        if any(self.directories.get(path)!=value for path,value in derived.directories.items()):
            raise ValueError('Prepared retained binding omitted an execution directory')
        self.require_unchanged()
        if self.closed_whole_execution is not None:
            if self._closed_whole_workspace_state is None or self.initial_sealed_context!=self._closed_native_context:
                raise ValueError('Prepared closed whole readonly origin differs')
        else:
            selected, result, plan, workspace = initial_sealed_generation(self.initial_sealed_generation,self)
            current_reference=(selected.get('sitelinks_provider_update',selected.get('file_metadata_provider_update'))['current_seal'] if (selected.get('file_metadata_provider_update') is not None or selected.get('sitelinks_provider_update') is not None) else result['completed_expander_seal'])
            if self.initial_sealed_context!=(workspace/'expander'/'.bundle-expander',
                    Path(selected.get('restored_dump', plan['dump'])['path']),current_reference['sha256']):
                raise ValueError('Prepared retained readonly origin differs')
        return self

    def authenticate_prepared_captures(self, observed, cfg):
        """Derive borrowed readsets from the same selected capture validators."""
        import copy
        options=cfg.get('edition_options',{})
        if len(options)!=1:raise ValueError('Prepared retained captures require one edition')
        edition,option=next(iter(options.items()))
        snapshots={name:Path(value['path'] if isinstance(value,dict) else value)
                   for name,value in option.get('auxiliary_snapshots',{}).items()}
        figures=validated_figure_tuple(snapshots,edition,cfg['date'])
        figure_key=tuple(sorted((role,str(snapshots[role].absolute())) for role in figures))
        checked_figure_guard=None
        owned=tuple(Path(value['path'] if isinstance(value,dict) else value).resolve() for value in
            (cfg['output'],cfg['raw_shard_root'],option['extraction_cache_root']))
        def overlaps(path):
            path=path.resolve()
            return any(path==root or path in root.parents or root in path.parents for root in owned)
        for name,path in snapshots.items():
            root=path.parent
            if (path.name!=auxiliary_snapshot_filename(name) or not root.is_absolute()
                    or root.resolve()!=root or overlaps(root)
                    or any(node.is_symlink() for node in (root,*root.parents))):continue
            capture=figures.get(name) if name in figures else validated_auxiliary_capture(name,path,edition,cfg['date'])
            if capture is None:
                if name in ('category-tree','category-stats'):
                    declared=option['auxiliary_snapshots'][name]
                    digest=declared['sha256'] if isinstance(declared,dict) else sha256_file(path)
                    if self.bind_plain_category(name,path,digest,owned_roots=owned):
                        if (observed.input_identities.get(path)!=self.input_identities[path]
                                or observed.inputs.get(path)!=self.inputs[path]
                                or observed.directories.get(root)!=self.directories[root]):
                            raise ValueError('Prepared retained binding omitted a borrowed category input or route')
                continue
            _,inventory=capture
            if name in figures:
                with _FIGURE_TUPLE_REPLAY_LOCK:
                    prior=_FIGURE_TUPLE_REPLAYS.get(figure_key)
                    if prior is None or prior[0] is checked_figure_guard:continue
                    source_guard=prior[0]
                    guard=copy.deepcopy(source_guard)
                if any(Path(member).resolve()!=Path(member) or overlaps(Path(member))
                       for member in (*guard[1],*guard[2])):continue
                required={Path(member):identity['sha256'] for member,(_,identity) in guard[1].items()}
                directories={Path(directory) for directory in guard[2]}
            else:
                if name not in ('wikibase-entities','wikibase-entity-terms'):continue
                members=_capture_directory_members(root)
                if ({member.name for member in members}!=set(inventory)
                        or any(member.is_symlink() or not member.is_file() for member in members)):continue
                required={root/member:digest for member,digest in inventory.items()};directories={root}
            for member,digest in required.items():
                if observed.input_identities.get(member,{}).get('sha256')!=digest:
                    raise ValueError('Prepared retained binding omitted a borrowed capture input')
            if not directories<=set(observed.borrowed_capture_directories):
                raise ValueError('Prepared retained binding omitted a borrowed directory guard')
            if name in figures:
                # All roles share the complete readset. A replacement needs its own check.
                checked_figure_guard=source_guard

    def authenticate_prepared_dispatch(self, binding, cfg=None):
        """Parent-only pre-adoption check, while original full source is leased."""
        observed=self.from_prepared_dispatch(binding,_authenticated_origin=self)
        if (self.records!=observed.records or self.initial_sealed_generation!=observed.initial_sealed_generation
                or self.closed_whole_execution!=observed.closed_whole_execution):
            raise ValueError('Prepared retained origin selection differs')
        for path,identity in self.input_identities.items():
            if observed.input_identities.get(path)!=identity or observed.inputs.get(path)!=self.inputs[path]:
                raise ValueError('Prepared retained binding lost an original guard')
        if any(observed.directories.get(path)!=value for path,value in self.directories.items()):
            raise ValueError('Prepared retained origin directory differs')
        if cfg is not None:self.authenticate_prepared_captures(observed,cfg)
        elif observed.borrowed_capture_directories:
            raise ValueError('Prepared borrowed captures lack their selected input configuration')
        for path,identity in observed.input_identities.items():
            if self.bind_input(path)!=identity or self.inputs[path]!=observed.inputs[path]:
                raise ValueError('Prepared retained input differs before authorization')
        self.require_unchanged();observed.require_unchanged()
        return observed

    def bind_input(self, path, *, retain=True):
        if not path.is_absolute() or any(parent.is_symlink() for parent in (path, *path.parents)):
            raise ValueError('Unsafe retained native dependency path')
        before = path.lstat()
        if not stat.S_ISREG(before.st_mode):
            raise ValueError('Retained native dependency is not a regular file')
        stamp = (before.st_dev, before.st_ino, before.st_mode, before.st_size, before.st_mtime_ns, before.st_ctime_ns)
        previous = self.inputs.get(path)
        if previous is not None:
            if previous != stamp:raise ValueError('Retained native dependency identity changed')
            return dict(self.input_identities[path])
        digests = None if retain else getattr(self, '_compilation_digests', None)
        digest = digests.get(stamp) if digests is not None else None
        if digest is None:
            digest = sha256_file(path)
        after = path.lstat()
        if stamp != (after.st_dev, after.st_ino, after.st_mode, after.st_size, after.st_mtime_ns, after.st_ctime_ns):
            raise ValueError('Retained native dependency changed while hashing')
        previous = self.inputs.get(path)
        if previous is not None and previous != stamp:
            raise ValueError('Retained native dependency identity changed')
        identity=dict(path=str(path), bytes=before.st_size, mode=stat.S_IMODE(before.st_mode), sha256=digest)
        if retain:
            self.inputs[path] = stamp
            self.input_identities[path]=identity
        elif digests is not None:
            digests[stamp] = digest
        return dict(identity)

    def bind_plain_category(self, name, path, digest, *, owned_roots):
        """Borrow an authenticated category payload, not an inferred capture."""
        if name not in ('category-tree','category-stats'):return False
        root=path.parent
        if (path.name!=auxiliary_snapshot_filename(name) or not path.is_absolute()
                or path.resolve()!=path or any(node.is_symlink() for node in (path,*path.parents))
                or any(root==owned or root in owned.parents or owned in root.parents for owned in owned_roots)):
            return False
        st=root.stat();identity=(st.st_dev,st.st_ino,st.st_mode,st.st_uid)
        if root in self.directories and self.directories[root]!=identity:
            raise ValueError('Borrowed category source directory changed')
        if self.bind_input(path)['sha256']!=digest:
            raise ValueError('Borrowed category input differs from selected bytes')
        after=root.stat()
        if identity!=(after.st_dev,after.st_ino,after.st_mode,after.st_uid):
            raise ValueError('Borrowed category source directory changed while binding')
        self.directories[root]=identity
        return True

    def bind_capture(self, root, inventory, *, figure_guard=None):
        """Borrow only a complete freshly replayed capture under dispatch guards."""
        directories={root:_capture_directory_members(root)}
        expected={root/name:digest for name,digest in inventory.items()}
        if figure_guard is not None:
            runtime,identities,parents=figure_guard
            import prepare_figure_metadata as figure
            if (figure.producer(),figure.metadata.producer(),figure.site_info.producer())!=runtime:
                raise ValueError('Borrowed Figure helper changed after replay')
            for path,(stamp,identity) in identities.items():
                path=Path(path)
                if _figure_replay_identity(path)!=stamp:
                    raise ValueError('Borrowed Figure input changed after replay')
                expected[path]=identity['sha256']
            for directory,identity in parents.items():
                directory=Path(directory)
                if (directory.stat().st_dev,directory.stat().st_ino,_capture_directory_members(directory),
                        _figure_replay_identity(directory,directory=True))!=identity:
                    raise ValueError('Borrowed Figure directory changed after replay')
                directories[directory]=identity[2]
            import prepare_figure_metadata as figure
            for module in (figure,figure.evidence,figure.metadata,figure.site_info):
                self.bind_input(Path(module.__file__).absolute())
            for name in figure.evidence.dependencies():
                self.bind_input(figure.evidence.REPO/name)
        guards=getattr(self,'borrowed_capture_directories',{})
        for directory,members in directories.items():
            if any(path.is_symlink() for path in (directory,*directory.parents)):
                raise ValueError('Unsafe borrowed capture directory')
            st=directory.stat()
            guard=(st.st_dev,st.st_ino,st.st_mode,st.st_uid,st.st_mtime_ns,st.st_ctime_ns,members)
            if directory in guards and guards[directory]!=guard:
                raise ValueError('Borrowed capture directory changed')
            guards[directory]=guard
        self.borrowed_capture_directories=guards
        reused={}
        for path,digest in expected.items():
            proof=identities.get(str(path)) if figure_guard is not None else None
            identity=None if proof is None else proof[1]
            if (path not in self.inputs and isinstance(identity,dict)
                    and set(identity) in ({'size','sha256'},{'size','sha1','sha256'})
                    and type(identity['size']) is int and identity['size']==proof[0][1][6]
                    and ('sha1' not in identity or isinstance(identity['sha1'],str)
                         and re.fullmatch('[0-9a-f]{40}',identity['sha1']))
                    and isinstance(identity['sha256'],str) and re.fullmatch('[0-9a-f]{64}',identity['sha256'])):
                # The completed Figure replay already hashed these exact bytes.
                # Keep the normal borrower guard; publish only after final checks.
                if (not path.is_absolute() or any(parent.is_symlink() for parent in (path,*path.parents))
                        or _figure_replay_identity(path)!=proof[0]):
                    raise ValueError('Borrowed Figure input changed before binding')
                actual=dict(path=str(path),bytes=identity['size'],
                    mode=stat.S_IMODE(proof[0][1][2]),sha256=identity['sha256'])
                reused[path]=(proof[0],actual)
            else:
                actual=self.bind_input(path)
            if actual['sha256']!=digest:
                raise ValueError('Borrowed capture input differs from validated bytes')
        if figure_guard is not None and (figure.producer(),figure.metadata.producer(),figure.site_info.producer())!=runtime:
            raise ValueError('Borrowed Figure helper changed while binding')
        self.require_unchanged()
        for path,(stamp,_) in reused.items():
            if (any(parent.is_symlink() for parent in (path,*path.parents))
                    or _figure_replay_identity(path)!=stamp):
                raise ValueError('Borrowed Figure input changed during binding')
        for path,(stamp,identity) in reused.items():
            value=stamp[1]
            self.inputs[path]=(value[0],value[1],value[2],value[6],value[7],value[8])
            self.input_identities[path]=identity

    def require_inputs_unchanged(self):
        for path,expected in getattr(self,'_closed_whole_input_stamps',{}).items():
            if self.closed_input_identity(path)!=expected:
                raise ValueError('Closed whole input custody changed')
        context=(getattr(self, 'initial_sealed_context', None) or getattr(self,'_closed_native_context',None))
        if context is not None:
            import extraction_cache as native_cache
            frozen=native_cache.frozen_runtime_context(*context,**getattr(self,'_closed_native_context_options',{}))
            if frozen is None or (getattr(self,'closed_native_origin',None) is not None and frozen!=self.closed_native_origin):
                raise ValueError('Retained initial sealed input changed')
            closed=getattr(self,'closed_native_origin',None)
            if closed is not None:
                self.closed_execution_resolution(context[0])
        for path,expected in getattr(self,'borrowed_capture_directories',{}).items():
            st=path.stat()
            if (any(parent.is_symlink() for parent in (path,*path.parents)) or
                    (st.st_dev,st.st_ino,st.st_mode,st.st_uid,st.st_mtime_ns,st.st_ctime_ns,_capture_directory_members(path))!=expected):
                raise ValueError('Borrowed capture membership changed')
        for path, expected in self.directories.items():
            st=path.stat()
            if path.is_symlink() or (st.st_dev,st.st_ino,st.st_mode,st.st_uid)!=expected:
                raise ValueError('Retained native working directory changed')
        # Many retained files are siblings. Reuse only the path spellings;
        # check each symlink and file identity anew for every dependency.
        ancestor_names = {}
        for path, stamp in self.inputs.items():
            parent = path.parent
            names = ancestor_names.get(parent)
            if names is None:
                names = tuple(map(os.fspath, (parent, *parent.parents)))
                ancestor_names[parent] = names
            if os.path.islink(path) or any(map(os.path.islink, names)):
                raise ValueError('Retained native dependency parent changed')
            current = path.lstat()
            if (current.st_dev, current.st_ino, current.st_mode, current.st_size,
                    current.st_mtime_ns, current.st_ctime_ns) != stamp:
                raise ValueError('Retained native dependency changed: '+str(path))
    def require_unchanged(self):
        self.require_inputs_unchanged()
        for tool in self.tools.values():
            if tool is not None:tool.require_unchanged()

    def release_staged_provider_inputs(self):
        # Called only after ordinary merged verification and its staging seal,
        # immediately before disposing this owned workspace. Originals stay bound.
        self.require_unchanged()
        for path in getattr(self,'staged_provider_inputs',{}).values():
            del self.inputs[path]
            del self.input_identities[path]
        self.staged_provider_inputs={}

    def release_workspace_inputs(self, workspace):
        """Retire validated transient handles before their owned tree is removed."""
        workspace=Path(workspace).absolute()
        if (workspace.resolve()!=workspace or not workspace.is_dir()
                or any(path.is_symlink() for path in (workspace,*workspace.parents))
                or workspace.stat().st_uid!=os.geteuid()):
            raise ValueError('Unsafe retained workspace release')
        self.require_unchanged()
        released=[]
        for role,tool in self.tools.items():
            if tool is None or not tool.path.is_relative_to(workspace):
                continue
            artifact=self.records[role]['artifact']
            expected=workspace/'native-blob-tools'/'bin'/role
            if tool.path!=expected or tool.path==Path(artifact['path']):
                raise ValueError('Workspace cleanup overlaps an unowned native tool')
            info = require_private_native_tool(tool.path)
            mode = getattr(tool, 'retained_install_mode', artifact['mode'] & ~0o222)
            if (info.st_size != artifact['bytes'] or stat.S_IMODE(info.st_mode) != mode
                    or sha256_file(tool.path) != artifact['sha256']):
                raise ValueError('Owned native tool changed before workspace release')
            tool.require_unchanged()
            released.append(role)
        # Validate every tool before releasing any input. Borrowed originals and
        # their source/ABI guards remain live through publication and closure.
        self.release_staged_provider_inputs()
        for role in released:
            path=self.tools[role].path
            self.inputs.pop(path,None)
            self.input_identities.pop(path,None)
            self.tools[role]=None

    def require_command(self, role, args):
        if role not in self.records:
            raise ValueError('Unknown retained native command role')
        if role == 'dict-bundle-build':
            if self.initial_sealed_generation is not None or getattr(self,'closed_whole_execution',None) is not None or getattr(_PREPARED_SOURCE,'value',None) is not None:
                raise ValueError('Prepared retained generation cannot recompile or relink')
            # parseOptions starts at index 2; another occurrence may be a value.
            if len(args) < 3 or args[2] != '--expander-only' or args.count('--expander-only') != 1:
                raise ValueError('Retained bundle role is restricted to expander-only execution')

    def prepare(self, expander_args, edition, date, *, workspace=None, figure_inputs=None,
                for_initial_adoption=False):
        if expander_args is not None and (self.initial_sealed_generation is not None or getattr(self,'closed_whole_execution',None) is not None):
            raise ValueError('Selected initial sealed generation cannot recompile or relink')
        if for_initial_adoption:
            if (workspace is None or expander_args is None
                    or expander_args[3:].count('--seal-prepared-source') != 1):
                raise ValueError('Initial sealed tool installation requires fresh sealed preparation')
            self.require_command('dict-bundle-build', expander_args)
        self.require_unchanged()
        needed=(*BLOB_TOOL_NAMES, *(['dict-bundle-build'] if expander_args is not None else []))
        for role in needed:
            if for_initial_adoption:
                artifact = self.records[role]['artifact']
                if artifact['mode'] != 0o555:
                    self.install_role(role, workspace, for_initial_adoption=True)
                else:
                    tool = self.tools[role]
                    if tool is None or tool.path != Path(artifact['path']):
                        raise ValueError('Initial sealed read-only origin differs')
            elif self.tools[role] is None:
                if workspace is None:raise ValueError('Writable retained origin requires private installation')
                self.install_role(role,workspace)
        check_figure_compatibility(self.tools['dict-blob-build'],figure_inputs,edition,date)
        if expander_args is not None:
            self.require_command('dict-bundle-build', expander_args)
            try:
                self.tools['dict-bundle-build'].run(expander_args, edition, date, 'retained_expander_prepare')
            finally:
                self.require_unchanged()
        return {name: self.tools[name] for name in BLOB_TOOL_NAMES}


def compiled_input_observation(cfg, start, workspace, tools=None):
    """Observe only the inputs still consumed by the installed fresh expansion driver."""
    import extraction_cache as cache
    workspace = Path(workspace)
    if (cfg.get('prepared_source_custody') is not True or cfg.get('retained_native_roles') is not None
            or workspace != Path(cfg['output']) / start['edition'] / (cfg['date'] + '.shards')):
        raise ValueError('Compiled inputs belong to another preparation')
    directory = workspace / 'native-blob-tools' / 'bin'
    driver = directory / 'dict-bundle-build'
    stamp = native_tool_stamp(driver)
    graph = json.loads(subprocess.check_output([str(driver), '--prepared-build-inputs'], timeout=30, cwd=PROJECT))
    writer = PROJECT / graph.pop('writer')
    # Zig options are relative to the project's ordinary build-dictionary cwd.
    # Retain the wire spelling for comparison with the original worker seal.
    resolved = {name:(value if name == 'clang' else str(PROJECT / value)) for name,value in graph.items()}
    if (resolved.get('project_root') != str(PROJECT) or resolved.get('zig') != cfg['compiler']['path']
            or graph.get('clang') != 'clang' or native_tool_stamp(driver) != stamp):
        raise ValueError('Installed driver has a different source root or toolchain')
    producer, graph_stamps = cache.completed_producer_identity(resolved)
    inventory = prepared_metadata(cfg['source']['inventory'])
    if inventory['head'] != cfg['source']['head']:
        raise ValueError('Compiled source inventory belongs to another commit')
    python = {name: dict(sha256=row['sha256'], mode=inventory['modes'][name])
              for name, row in inventory['files'].items() if _python_tool_source(name)}
    guard = object.__new__(PreparedSourceGeneration)
    guard.record = dict(python=python, python_tooling=cfg.get('python_tooling'))
    guard.require_python(force=True)
    late = {}
    for name in ('build.zig', *('compiler/' + name for name in (*cache.PIPELINE_POLICY_FILES,
            *cache.ABI_FILES, *cache.LIVE_LEAF_SOURCE_PATHS))):
        path = PROJECT / name
        saved = inventory['files'][name]
        before = cache._full_stamp(path.stat())
        if (path.resolve() != path or saved['sha256'] != sha256_file(path)
                or before != cache._full_stamp(path.stat()) or stat.S_IMODE(before[2]) != inventory['modes'][name]):
            raise ValueError('Late expansion source changed: ' + name)
        late[name] = list(before)
    installed = {}
    for name in ('dict-bundle-build', *BLOB_TOOL_NAMES):
        path = directory / name
        before = native_tool_stamp(path)
        try:
            identity = cache.tool_identity(path)
        except subprocess.CalledProcessError as exc:
            if name != 'dict-bundle-build' or exc.cmd[0] != 'ldd' or exc.returncode != 1:
                raise
            # The normal Zig driver is a static executable on Linux. Verify its
            # actual program headers before accepting an empty loader set.
            headers = subprocess.check_output(['readelf', '-lW', path], text=True,
                                              env=dict(os.environ, LC_ALL='C'), timeout=cache.identity_probe_timeout(30))
            if ('Elf file type is EXEC' not in headers or not re.search(r'(?m)^  LOAD +', headers)
                    or re.search(r'(?m)^  (?:DYNAMIC|INTERP) +', headers)):
                raise ValueError('Cannot establish the expansion driver loader identity') from exc
            identity = dict(extractor_sha256=cache.stable_file_digest(path)[1], libraries=[])
        if native_tool_stamp(path) != before:
            raise ValueError('Installed expansion tool changed')
        if tools is not None and name in BLOB_TOOL_NAMES:
            tools[name].require_unchanged()
            if identity['extractor_sha256'] != tools[name].sha256:
                raise ValueError('Installed Writer tools differ from preparation')
        installed[name] = dict(stamp=list(before), identity=identity)
    writer_digest = cache.stable_file_digest(writer)
    if (writer_digest[1] != installed['dict-blob-build']['identity']['extractor_sha256']
            or producer['zig']['tool_sha256'] != cfg['compiler']['sha256']):
        raise ValueError('Embedded Writer or compiler differs from original preparation')
    return dict(workspace=str(workspace), graph=graph, producer=producer,
                graph_stamps={name:list(value) for name,value in graph_stamps.items()},
                writer=dict(path=str(writer), digest=writer_digest, stamp=list(cache._full_stamp(writer.stat()))),
                installed=installed, late=late, python_stamps={name:list(stamp) for name,stamp in guard._python_stamps.items()})


def prepare_blob_tools(workspace, zig, edition, date, build_identity=None, *, expander_args=None, figure_inputs=None, retained_roles=None):
    """Use the existing Zig graph once, then bind its private installed outputs."""
    if getattr(_PREPARED_SOURCE,'value',None) is not None:
        raise ValueError('An authorized generation cannot silently prepare current native source')
    phase='blob_tools_prepare' if expander_args is None else 'expander_and_blob_tools_prepare'
    with build_phase(edition,date,phase) as outcome:
        started=time.monotonic()
        command_started=post_started=None
        try:
            runtime_scope = retained_runtime_scope(retained_roles)
            if runtime_scope is not None:
                if (expander_args is not None or build_identity is None
                        or build_identity.get('retained_runtime_source') != runtime_scope):
                    raise ValueError('Retained runtime selection cannot compile or relink')
                selected_provenance = retained_roles._checked_records()
                source = retained_runtime_fingerprints(runtime_scope, selected_provenance)[0]
            else:
                if build_identity is not None and 'retained_runtime_source' in build_identity:
                    raise ValueError('Retained runtime selection lost its sealed worker')
                source=source_fingerprint()
            compiler=shutil.which(zig)
            if compiler is None:raise ValueError('Zig compiler executable is unavailable')
            compiler=Path(compiler).resolve(strict=True)
            compiler_sha=(retained_roles.bind_input(compiler)['sha256']
                          if isinstance(retained_roles, RetainedNativeToolRoles) else sha256_file(compiler))
            if build_identity is not None and (source!=build_identity['source'] or compiler_sha!=build_identity['zig_sha256']):
                raise ValueError('Native blob tool preparation source or compiler differs from build identity')
            if retained_roles is not None:
                if (not isinstance(retained_roles, RetainedNativeToolRoles)
                        or retained_roles.zig_sha256 != compiler_sha
                        or build_identity is None
                        or build_identity.get('native_tool_roles') != (selected_provenance
                            if runtime_scope is not None else retained_roles._checked_records())):
                    raise ValueError('Retained roles do not match this ordinary preparation')
                request=getattr(_PREPARED_SOURCE,'request',None)
                if request is not None:
                    if not isinstance(request,PreparedSourceRequest):
                        raise ValueError('Retained preparation requires its bound pending request')
                    request.require_retained_preparation(retained_roles,workspace,build_identity,edition,date,expander_args)
                command_started=time.monotonic()
                tools=retained_roles.prepare(expander_args, edition, date, workspace=workspace,figure_inputs=figure_inputs)
                post_started=time.monotonic()
                if runtime_scope is not None:
                    selected_provenance = retained_roles._checked_records()
                    current = retained_runtime_fingerprints(
                        retained_runtime_scope(retained_roles), selected_provenance)[0]
                else:
                    current = source_fingerprint()
                if current!=source or retained_roles.bind_input(compiler)['sha256']!=compiler_sha:
                    raise ValueError('Source or compiler changed during retained role selection')
                if runtime_scope is None:
                    selected_provenance = retained_roles._checked_records()
                outcome.update(preparation='retained-role-selection', orchestration_source=source,
                    zig_sha256=compiler_sha, **retained_roles.phase_provenance_fields(selected_provenance),
                    selected_native_artifacts={name:dict(path=str(tool.path),bytes=tool.stamp[2],
                        mode=stat.S_IMODE(tool.stamp[-1]),sha256=tool.sha256)
                        for name,tool in retained_roles.tools.items() if tool is not None})
                return tools
            prefix=(workspace/'native-blob-tools').absolute()
            require_native_tool_directory(prefix)
            for name in BLOB_TOOL_NAMES:
                path=prefix/'bin'/name
                if path.exists() or path.is_symlink():require_private_native_tool(path)
            build_env = os.environ.copy()
            build_env.setdefault('ZIG_GLOBAL_CACHE_DIR', str(PROJECT / '.zig-cache' / 'global'))
            command=[str(compiler),'build','-j1','-Doptimize=fast','--prefix',str(prefix),'prepare-blob-tools']
            request = getattr(_PREPARED_SOURCE, 'request', None)
            early = (isinstance(request, PreparedSourceRequest) and expander_args is not None
                     and '--seal-prepared-source' in expander_args and '--expander-only' in expander_args)
            if early:
                command.extend(['prepare-bundle-driver', '--summary', 'all'])
            elif expander_args is not None and figure_inputs is None:
                command.extend(['--summary','all','build-dictionary','--',*expander_args])
            else:
                command[-1:] = ['--summary','all','prepare-blob-tools']
            command_started=time.monotonic()
            if expander_args is not None and figure_inputs is not None:
                timed_run(command,edition,date,'zig_prepare_blob_tools',env=build_env,measure_reaped_children=True)
            else:
                run_checked(command, env=build_env)
            post_started=time.monotonic()
            if source_fingerprint()!=source or sha256_file(compiler)!=compiler_sha:
                raise ValueError('Source or compiler changed during native blob tool preparation')
            require_native_tool_directory(prefix)
            tools={}
            for name in BLOB_TOOL_NAMES:
                path=prefix/'bin'/name
                info=require_private_native_tool(path)
                # These are private install copies, never the shared Zig cache artifacts.
                path.chmod(stat.S_IMODE(info.st_mode)&~0o222)
                tools[name]=PreparedBlobTool(path)
            check_figure_compatibility(tools['dict-blob-build'],figure_inputs,edition,date)
            if early:
                driver = prefix / 'bin' / 'dict-bundle-build'
                info = require_private_native_tool(driver)
                driver.chmod(stat.S_IMODE(info.st_mode) & ~0o222)
                evidence = request.offer_compiled(workspace, tools)
                timed_run([str(driver), *expander_args], edition, date, 'prepared_bundle_driver',
                          env=build_env, measure_reaped_children=True)
                post_started = time.monotonic()
                current = compiled_input_observation(request.configuration, request.start, workspace, tools)
                if current != {k:v for k,v in evidence.items() if k != 'attempt_start'}:
                    raise ValueError('Bound expansion inputs changed before worker sealing')
            elif expander_args is not None and figure_inputs is not None:
                # The normal build graph may reuse its prepared tools, but it
                # must not execute the expensive expander before this check.
                post_started=None
                timed_run([str(compiler),'build','-j1','-Doptimize=fast','--prefix',str(prefix),
                    '--summary','all','build-dictionary','--',*expander_args],edition,date,'zig_build_dictionary',
                    env=build_env,measure_reaped_children=True)
                post_started=time.monotonic()
                if source_fingerprint()!=source or sha256_file(compiler)!=compiler_sha:
                    raise ValueError('Source or compiler changed during expander preparation')
                for tool in tools.values():tool.require_unchanged()
            record=dict(schema='wikidict.prepared-blob-tools.v1',source=source,zig_sha256=compiler_sha,
                        optimize='fast',tools={name:dict(path=str(tool.path),sha256=tool.sha256,
                            bytes=tool.stamp[2],mode=stat.S_IMODE(tool.stamp[-1])) for name,tool in tools.items()})
            # This source/artifact binding survives workspace retirement in the
            # existing BUILD_PHASE log; no independent receipt or cache is needed.
            outcome.update(record)
            return tools
        finally:
            finished=time.monotonic()
            # Subintervals are inside phase seconds; absent means not entered.
            outcome['pre_verification_seconds']=round((command_started if command_started is not None else finished)-started,3)
            if command_started is not None:
                outcome['command_seconds']=round((post_started if post_started is not None else finished)-command_started,3)
            if post_started is not None:
                outcome['post_verification_seconds']=round(finished-post_started,3)

class DeterministicPresentationFailure(subprocess.CalledProcessError):
    def __init__(self, original, receipt):
        super().__init__(original.returncode, original.cmd, output=original.output, stderr=original.stderr)
        self.failure_receipt = str(receipt)
        self.presentation_audit = None
        self.presentation_continuation_safe = False


class DeterministicBuildInputFailure(subprocess.CalledProcessError):
    def __init__(self, original, receipt):
        super().__init__(original.returncode, original.cmd, output=original.output, stderr=original.stderr)
        self.failure_receipt = str(receipt)
        self.presentation_audit = None
        self.presentation_continuation_safe = False


def write_failure_evidence(path, row):
    try:
        path.write_text(json.dumps(row, sort_keys=True) + '\n')
    except OSError:
        # Reporting must never replace the builder or coverage failure.
        try:
            print(f'Unable to write shard failure evidence: {path}', file=sys.stderr, flush=True)
        except OSError:
            pass


def matching_presentation_capture(receipt, invocation_id, invocation_args, start, limit):
    """Verify the complete typed capture used when no outer failure receipt exists."""
    root=receipt.parent/'.presentation-first-failure'
    capture=root/'capture.json'
    try:
        if receipt.is_symlink() or receipt.parent.name!=invocation_id or root.is_symlink() or capture.is_symlink():return None
        if not stat.S_ISREG(capture.lstat().st_mode):return None
        with capture.open('rb') as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):return None
            raw=stream.read(64*1024+1)
        if len(raw)>64*1024:return None
        row=json.loads(raw)
        if (not isinstance(row,dict) or row.get('schema')!='wikidict.presentation-first-failure.v1'
                or row.get('record_complete') is not True or row.get('diagnostic_only') is not True
                or row.get('publication_created') is not False or row.get('semantic_acceptance') is not False
                or row.get('error_name') not in ('UncompiledTemplate','InvalidHeadingProjection','RenderLimit','InvalidPreContext')
                or row.get('invocation_id')!=invocation_id):return None
        digest=hashlib.sha256()
        for arg in invocation_args:
            encoded=arg.encode('utf-8');digest.update(len(encoded).to_bytes(8,'little'));digest.update(encoded)
        if (row.get('invocation_args_hash_framing')!='each argv item: u64 little-endian byte length then exact bytes'
                or row.get('invocation_args_sha256')!=digest.hexdigest()):return None
        title=row.get('title')
        if (type(row.get('ordinal')) is not int or not start<=row['ordinal']<start+limit
                or type(row.get('namespace')) is not int or row['namespace']<0
                or type(row.get('page_id')) is not int or row['page_id']<0
                or type(row.get('revision_id')) is not int or row['revision_id']<0
                or not isinstance(title,str) or not title or row.get('title_truncated') is not False):return None
        title_bytes=title.encode('utf-8')
        if type(row.get('title_bytes')) is not int or row['title_bytes']!=len(title_bytes) or row.get('title_sha256')!=hashlib.sha256(title_bytes).hexdigest():return None
        context=row.get('input')
        if (not isinstance(context,dict) or len(invocation_args)<2
                or context.get('dump_path')!=invocation_args[0]
                or type(context.get('start_page')) is not int or context['start_page']!=start
                or type(context.get('requested_limit')) is not int or context['requested_limit']!=limit
                or row.get('payload_limit_bytes')!=4*1024*1024):return None
        # Hash framing binds every argument; also check the captured source role.
        flag='--expander-root'
        if invocation_args.count(flag)!=1:return None
        index=invocation_args.index(flag)+1
        if index>=len(invocation_args) or context.get('expander_root')!=invocation_args[index]:return None
        payloads=(('raw_source','raw.wikitext',256*1024,True),('expanded','expanded.wikitext',2*1024*1024,True),
                  ('display_title','display-title.wikitext',256*1024,False),('poem_metadata','poem.json',256*1024,False),
                  ('missing_dependency_metadata','missing-dependency.json',256*1024,False),
                  ('index_row','index-row.tsv',256*1024,True),('alias_record','alias.json',256*1024,False))
        retained=0
        for key,suffix,maximum,required in payloads:
            part=row.get(key)
            if (not isinstance(part,dict) or part.get('truncated') is not False or part.get('unretained') is not False
                    or type(part.get('bytes')) is not int or type(part.get('retained_bytes')) is not int):return None
            if part.get('present') is False:
                if required or part['bytes']!=0 or part['retained_bytes']!=0 or part.get('path') is not None or part.get('sha256') is not None:return None
                continue
            size=part['bytes'];path=root/('failure-00000001-'+suffix)
            if (part.get('present') is not True or not 0<=size<=maximum or part['retained_bytes']!=size
                    or part.get('path')!=str(path) or path.is_symlink()):return None
            if not stat.S_ISREG(path.lstat().st_mode):return None
            with path.open('rb') as stream:
                info=os.fstat(stream.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_size!=size:return None
                data=stream.read(size+1)
            if len(data)!=size or hashlib.sha256(data).hexdigest()!=part.get('sha256'):return None
            retained+=size
        return row['error_name'] if retained<=4*1024*1024 else None
    except (OSError,ValueError,TypeError,KeyError,UnicodeError,AttributeError):
        return None


def matching_build_failure(path, invocation_id, invocation_args, start, limit):
    # Return the exact typed error and evidence path, never a classification from
    # exit 1, page text, or inherited stderr. Input identity is checked by caller.
    try:
        with path.open('rb') as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode): return None
            raw = stream.read(64 * 1024 + 1)
        if len(raw) > 64 * 1024: return None
        row = json.loads(raw)
        if not isinstance(row, dict): return None
        if (row.get('schema') != 'wikidict.blob-build.failure.v1'
                or row.get('invocation_id') != invocation_id
                or row.get('invocation_args') != invocation_args): return None
        if (row.get('failure_class'),row.get('error_name')) == ('deterministic-presentation','UncompiledPresentation'):
            pass
        elif (row.get('failure_class') == 'deterministic-build-input' and row.get('error_name') in
              MISSING_EXPANSION_INPUT_ERRORS):
            worker=row.get('worker');source=row.get('source')
            if (not isinstance(worker,dict) or worker.get('stage')!='expand'
                    or worker.get('error_name')!=row['error_name']
                    or not isinstance(worker.get('detail'),str)
                    or not isinstance(source,dict) or type(source.get('bytes')) is not int or source['bytes']<0
                    or not isinstance(source.get('sha256'),str)
                    or re.fullmatch(r'[0-9a-f]{64}',source['sha256']) is None): return None
        else: return None
        page = row.get('page')
        if (isinstance(page, dict) and type(page.get('ordinal')) is int
                and start <= page['ordinal'] < start + limit
                and type(page.get('namespace')) is int and page['namespace'] >= 0
                and isinstance(page.get('title'), str) and bool(page['title'])
                and type(page.get('page_id')) is int and page['page_id'] >= 0
                and type(page.get('revision_id')) is int and page['revision_id'] >= 0):
            return row['error_name'],path
    except FileNotFoundError:
        captured_error=matching_presentation_capture(path,invocation_id,invocation_args,start,limit)
        if captured_error is not None:
            return captured_error,path.parent/'.presentation-first-failure'/'capture.json'
    except (OSError, ValueError, TypeError):
        pass
    return None


def shard_completion_present(shard):
    if any((shard/name).exists() or (shard/name).is_symlink() for name in
           ('.verified','page-coverage.json','namespace-coverage.json','complete.json')):
        return True
    catalog=shard/'languages.tsv'
    return catalog.is_symlink() or (catalog.is_file() and catalog.stat().st_size>0)


def cleanup_incomplete_shard_payload(shard, diagnostics, *, retire_payload=True):
    """Closed builder only: preserve diagnostics before retiring disposable output."""
    shard=artifact_path(shard)
    result=dict(shard=str(shard),status='absent',removed=[],diagnostics=[],
                allocated_file_bytes_removed=0,exclusive_filesystem_gain_claimed=False)
    if not shard.exists(): return result
    if shard.is_symlink() or not shard.is_dir(): raise ValueError('Unsafe incomplete shard')
    if retire_payload and shard_completion_present(shard):
        return dict(result,status='retained-completed')
    def identity(path):
        s=path.lstat()
        return (s.st_dev,s.st_ino,s.st_mode,s.st_nlink,s.st_size,s.st_mtime_ns,s.st_ctime_ns)
    root_identity=identity(shard)[:2]
    payload=[]
    spool_names={f'lang-{i:02d}.tmp' for i in range(32)}|{
        name+'.tmp' for name in ('thesaurus','citations','reconstruction','rhymes','sign-gloss','supplemental','aliases')}
    for name in ('.spool','languages'):
        if not retire_payload: break
        directory=shard/name
        if not directory.exists() and not directory.is_symlink(): continue
        artifact_path(directory)
        if directory.is_symlink() or not directory.is_dir(): raise ValueError('Unsafe generated shard directory')
        for path in directory.iterdir():
            selected=path.name in spool_names if name=='.spool' else re.fullmatch(r'[0-9a-f]{64}\.wikblb(?:\.xz(?:\.part)?)?',path.name)
            if not selected: continue
            before=identity(path)
            # A shared inode can belong to another publication/cache. Leave it.
            if stat.S_ISREG(before[2]) and before[3]==1: payload.append((path,before,path.lstat().st_blocks*512))
    diagnostic_files=[]
    fallback=shard/'fallback-pages.jsonl'
    if fallback.exists() or fallback.is_symlink(): diagnostic_files.append(fallback)
    capture=shard/'.presentation-first-failure'
    if capture.exists() or capture.is_symlink():
        if capture.is_symlink() or not capture.is_dir(): raise ValueError('Unsafe first-failure capture')
        diagnostic_files.extend(capture.iterdir())
    if diagnostic_files:
        diagnostics=Path(diagnostics)
        diagnostics.mkdir(mode=0o700,parents=True,exist_ok=False)
        for source in diagnostic_files:
            artifact_path(source)
            before=identity(source)
            if not stat.S_ISREG(before[2]): raise ValueError('Unexpected failure diagnostic entry')
            target=diagnostics/source.relative_to(shard)
            target.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
            with source.open('rb') as src,target.open('xb') as dst:
                if identity(source)!=before: raise ValueError('Failure diagnostic changed')
                # Keep a private inode for evidence without allocating the same data twice.
                try:
                    fcntl.ioctl(dst.fileno(), 0x40049409, src.fileno())  # Linux FICLONE
                except OSError as error:
                    if error.errno not in (errno.EXDEV, errno.EOPNOTSUPP, errno.ENOTTY, errno.EINVAL, errno.ENOSYS):
                        raise
                    dst.seek(0)
                    dst.truncate()
                    src.seek(0)
                    shutil.copyfileobj(src, dst, 1024 * 1024)
                dst.flush(); os.fsync(dst.fileno())
            original_sha=sha256_file(source); retained_sha=sha256_file(target)
            if identity(source)!=before or original_sha!=retained_sha:
                raise ValueError('Failure diagnostic copy differs')
            if identity(target)[:2]==before[:2]: raise ValueError('Failure diagnostic archive shares inode')
            result['diagnostics'].append(dict(original=str(source),retained=str(target),bytes=before[4],sha256=retained_sha))
    for path,before,allocated in payload:
        if identity(shard)[:2]!=root_identity or shard_completion_present(shard):
            raise ValueError('Incomplete shard ownership/completion changed')
        if identity(path)!=before: raise ValueError('Generated shard payload changed')
        unlink_artifact(path)
        result['removed'].append(dict(path=str(path),device=before[0],inode=before[1],bytes=before[4],allocated_bytes=allocated))
        result['allocated_file_bytes_removed']+=allocated
    return dict(result,status='generated-payload-retired' if payload else 'diagnostics-retained' if diagnostic_files else 'no-generated-payload')


def cleanup_failed_attempt_shards(cfg, edition, folder, attempt):
    """Controller post-join hook; never infer closure from a failed exit alone."""
    if (attempt.get('accepted') is not None or attempt.get('outcome')!='failed'
            or attempt.get('controller_interrupted') is not False
            or not all(attempt.get(key) is True for key in ('cleanup_proven','source_guard','control_proven'))
            or type(attempt.get('exit_code')) is not int or attempt['exit_code']==0):
        return dict(status='retained-unproven-or-complete-attempt',shards=[])
    if not cfg.get('raw_shard_root'): return dict(status='retained-no-external-raw-owner',shards=[])
    workspace=Path(cfg['output'])/edition/(cfg['date']+'.shards')
    artifact_path(workspace)
    if workspace.is_symlink() or not workspace.is_dir(): return dict(status='retained-no-workspace-owner',shards=[])
    state_path=workspace/'state.json'
    if state_path.is_symlink() or not state_path.is_file():
        return dict(status='retained-no-workspace-owner',shards=[])
    state=read_build_envelope(state_path)
    if not isinstance(state,dict): raise ValueError('Invalid failed-attempt workspace owner')
    expected=Path(cfg['raw_shard_root']).absolute()/edition/(cfg['date']+'.raw-shards')
    if state.get('raw_shards_path')!=str(expected): raise ValueError('Failed-attempt raw shard owner differs')
    raw=external_raw_shards(workspace,expected)
    if not raw.exists(): return dict(status='absent',shards=[])
    results=[]
    for shard in sorted(raw.iterdir()):
        if re.fullmatch(r'[0-9]{8}',shard.name):
            results.append(cleanup_incomplete_shard_payload(shard,Path(folder)/'generated-shard-diagnostics'/shard.name))
    return dict(status='closed-attempt-processed',shards=results)


def retain_failed_shard_diagnostics(shard, evidence, *, retire_payload=True):
    try:
        # Existing coverage retry policy owns marker-bearing rejected output.
        # Archive its diagnostics, without changing the normal retry decision.
        result=cleanup_incomplete_shard_payload(shard,evidence/'shard-diagnostics',
            retire_payload=retire_payload and not shard_completion_present(shard))
    except (OSError,ValueError) as error:
        result=dict(status='cleanup-error',error=f'{type(error).__name__}: {error}',partial_cleanup_possible=True)
    write_failure_evidence(evidence/'payload-cleanup.json',result)
    return result['status'] not in ('cleanup-error','retained-completed')


def supports_acknowledged_shards(tool):
    if not isinstance(tool, PreparedBlobTool): return False
    with tool.invocation(['--acknowledged-shard-protocol']) as (command,directory):
        # The enclosing finite job supervises the Writer, including cold startup.
        result=subprocess.run(command,cwd=directory or PROJECT,stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    if (result.returncode,result.stdout,result.stderr)==(0,b'wikidict-acknowledged-shards-v1\n',b''):
        return True
    if result.returncode==1 and not result.stdout and result.stderr.startswith(b'usage: dict-blob-build '):
        return False
    result.check_returncode()
    raise ValueError('Unexpected acknowledged shard capability response')


class AcknowledgedShards:
    def __init__(self, process, args, command):
        self.process=process
        self.args=args
        self.command=command
        self.active=True

    def stop(self):
        if not self.active: return 0
        self.active=False
        try: self.process.stdin.close()
        except BrokenPipeError: pass
        # A malformed reply may still be filling the pipe. Release the reader
        # before joining rather than waiting behind an unconsumed write.
        self.process.stdout.close()
        return self.process.wait()

    def run(self, start, limit, offset, invocation_id):
        try:
            self.process.stdin.write(f'{start} {limit} {offset} {invocation_id}\n'.encode('ascii'))
            self.process.stdin.flush()
        except BrokenPipeError:
            reply=b''
        else:
            reply=self.process.stdout.readline(64)
        if reply==f'ready {start}\n'.encode('ascii'): return
        returncode=self.stop()
        if returncode: raise subprocess.CalledProcessError(returncode,self.command)
        raise ValueError('Missing or invalid acknowledged shard completion')


@contextmanager
def acknowledged_shards(tool, args):
    with tool.invocation(args) as (command,directory):
        with subprocess.Popen(command,cwd=directory or PROJECT,stdin=subprocess.PIPE,stdout=subprocess.PIPE) as process:
            session=AcknowledgedShards(process,args,command)
            try:
                yield session
            except BaseException:
                session.stop()
                raise
            else:
                returncode=session.stop()
                if returncode: raise subprocess.CalledProcessError(returncode,command)


def build_shard_with_retries(tool, native_args, shard, evidence_root, edition, date, start, limit, check_identity, validate, *, session=None, offset=None):
    evidence_root.mkdir(mode=0o700, exist_ok=True)
    if evidence_root.is_symlink() or not evidence_root.is_dir():
        raise ValueError('Invalid shard failure evidence directory')
    last_error = None
    for attempt in range(1, SHARD_RETRIES + 1):
        if shard.exists(): remove_artifact_tree(shard)
        invocation_id = uuid.uuid4().hex
        # Receipts and diagnostic copies survive workspace retirement. Only
        # recognized generated payload is retired after a joined failed builder.
        evidence = evidence_root / invocation_id
        evidence.mkdir(mode=0o700)
        receipt = evidence / 'failure.json'
        shared=session is not None and session.active
        invocation_args = (session.args if shared else
            list(native_args) + ['--failure-receipt', str(receipt), '--invocation-id', invocation_id])
        argv = session.command if shared else tool.command(invocation_args)
        request=dict(index_byte_offset=offset,transport='acknowledged-shards-v1') if shared else {}
        (evidence / 'invocation.json').write_text(json.dumps(dict(
            invocation_id=invocation_id, argv=argv, start_page=start, pages=limit,
            attempt=attempt,**request), sort_keys=True) + '\n')
        try:
            if shared:
                with build_phase(edition,date,'shard_build',start_page=start,pages=limit,attempt=attempt,shared_writer=True):
                    session.run(start,limit,offset,invocation_id)
            else:
                tool.run(invocation_args, edition, date, 'shard_build', start_page=start, pages=limit, attempt=attempt)
        except subprocess.CalledProcessError as error:
            write_failure_evidence(evidence / 'exit.json', dict(returncode=error.returncode,
                classification='pending-input-identity'))
            # Preserve the command evidence first. Changed input identity is an
            # independent fatal condition, never a typed-data failure or retry.
            check_identity()
            matched_failure = matching_build_failure(receipt, invocation_id, invocation_args, start, limit)
            deterministic = matched_failure is not None
            missing_input = deterministic and matched_failure[0] in MISSING_EXPANSION_INPUT_ERRORS
            write_failure_evidence(evidence / 'classification.json', dict(
                deterministic_presentation=deterministic and not missing_input,
                deterministic_build_input=missing_input))
            # A signaled command can leave descendants alive. Archive evidence,
            # but leave new payload retirement to the controller's proven join.
            may_retry=retain_failed_shard_diagnostics(shard,evidence,
                retire_payload=type(error.returncode) is int and error.returncode>0)
            if deterministic:
                phase_event(edition, date, 'shard_build', 'retry_suppressed', start_page=start,
                            pages=limit, attempt=attempt, failure_receipt=str(matched_failure[1]),
                            error_name=matched_failure[0])
                failure_type = DeterministicBuildInputFailure if missing_input else DeterministicPresentationFailure
                failure = failure_type(error, matched_failure[1])
                failure.error_name = matched_failure[0]
                failure.presentation_continuation_safe = type(error.returncode) is int and error.returncode > 0 and may_retry
                raise failure from error
            # No native protocol currently proves an unmatched exit transient.
            # Keep it unclassified and failed; absence of a matching receipt is
            # never permission to repeat the same command or audit more pages.
            phase_event(edition,date,'shard_build','retry_suppressed',start_page=start,
                        pages=limit,attempt=attempt,reason='no-positive-transient-evidence',
                        failure_receipt=None,requested_failure_receipt=str(receipt),returncode=error.returncode)
            raise error
        check_identity()
        try:
            validate()
        except ValueError as error:
            write_failure_evidence(evidence / 'coverage-error.json', dict(error=str(error)))
            if shared:
                returncode=session.stop()
                if returncode: raise subprocess.CalledProcessError(returncode,argv) from error
            if not retain_failed_shard_diagnostics(shard,evidence): raise
            last_error = error
            print(f'Retrying shard with invalid coverage {edition} start={start} attempt={attempt}/{SHARD_RETRIES}', flush=True)
            continue
        # Successful invocations have no failure evidence to retain.
        (evidence / 'invocation.json').unlink()
        evidence.rmdir()
        return attempt
    raise last_error


def validate_presentation_audit_pages(pages, continue_failed_shards=False):
    if type(continue_failed_shards) is not bool or (continue_failed_shards and pages is None):
        raise ValueError('Shard continuation requires an explicit presentation audit bound')
    if pages is not None and (type(pages) is not int or not 1 <= pages <= (1 << 63)-1):
        raise ValueError('Presentation audit pages must be a positive bounded integer')


def audit_failed_shard(tool, dump, expander, evidence_root, edition, date, start, indexed_pages,
                       pages, workers, now_unix, timeout_args, reviewed_args, check_identity, failure_receipt):
    """Diagnostic range only; the caller always retains the original build failure."""
    validate_presentation_audit_pages(pages)
    if not 0 <= start < indexed_pages: raise ValueError('Invalid failed shard audit boundary')
    count=min(pages,indexed_pages-start)
    root=evidence_root/('presentation-audit-'+uuid.uuid4().hex)
    # The existing audit command creates an absent root and owns its bounded
    # scratch/captures. Never reuse the failed shard or copy its partial records.
    args=[str(dump),str(root),'--expander-root',str(expander),
          '--audit-presentation-errors','--audit-expanded-bytes',str(2*1024*1024),
          '--start-page',str(start),'--limit-pages',str(count),
          '--workers',str(workers),'--now-unix',str(now_unix),*timeout_args,*reviewed_args]
    with build_phase(edition,date,'presentation_diagnostic_continuation',
                     start_page=start,pages=count,indexed_pages=indexed_pages,
                     original_edition_failed=True,publication_created=False,
                     original_failure_receipt=failure_receipt,
                     unrun_prefix_pages=start,unrun_suffix_pages=indexed_pages-start-count,
                     range_complete=False,counters_status='unknown-until-complete-summary',
                     payload_completeness='per-failure-record',output=str(root)) as result:
        check_identity()
        exit_code=0
        try:
            # PreparedBlobTool keeps the original binary guard. The native audit
            # authenticates every source/provider before and after this range.
            tool.run(args,edition,date,'presentation_audit_command',start_page=start,pages=count)
        except subprocess.CalledProcessError as error:
            if error.returncode != 1: raise
            exit_code=1
        finally:
            check_identity()
        row=read_small_json(root/'audit-summary.json',64*1024)
        expected=dict(schema='wikidict.presentation-audit.summary.v1',diagnostic_only=True,
            range_complete=True,failure_index_complete=True,inventory_complete=False,audit_scope='page-range',
            start_page=start,requested_limit=count,selected_end_exclusive=start+count,
            reached_eof=start+count==indexed_pages,
            index_rows_seen=indexed_pages if start+count==indexed_pages else start+count+1,
            semantic_acceptance=False,publication_created=False,error_name=None)
        if not isinstance(row,dict) or any(k not in row or type(row[k]) is not type(v) or row[k]!=v for k,v in expected.items()):
            raise ValueError('Presentation audit did not complete its selected range')
        fields=('selected','dispatched','consumed','skipped','direct_aliases','expansion_fallbacks',
                'compile_attempts','succeeded','failed','failure_records','payload_bytes','report_bytes')
        if any(type(row.get(k)) is not int or row[k]<0 for k in fields):
            raise ValueError('Invalid presentation audit counters')
        # Old v1 summaries had only Writer failures. Accept them without
        # inventing proof that every expansion completed. New fields are atomic.
        input_fields=('expansion_input_failures','presentation_failures','expansion_complete')
        extended=any(k in row for k in input_fields)
        input_failures=0
        presentation_failures=row['failed']
        expansion_complete=None
        if extended:
            if (any(k not in row for k in input_fields) or
                    any(type(row[k]) is not int or row[k]<0 for k in input_fields[:2]) or
                    type(row['expansion_complete']) is not bool):
                raise ValueError('Invalid expansion input audit counters')
            input_failures=row['expansion_input_failures']
            presentation_failures=row['presentation_failures']
            expansion_complete=row['expansion_complete']
            if (row['failed']!=input_failures+presentation_failures or
                    expansion_complete!=(input_failures==0 and row['expansion_fallbacks']==0)):
                raise ValueError('Inconsistent expansion input audit completion')
        if (row['selected']!=count or row['dispatched']!=row['consumed'] or
                count!=row['skipped']+row['direct_aliases']+row['consumed'] or
                row['consumed']!=row['compile_attempts']+row['expansion_fallbacks']+input_failures or
                row['compile_attempts']!=row['succeeded']+presentation_failures or
                row['failed']!=row['failure_records'] or exit_code!=int(row['failed']!=0)):
            raise ValueError('Inconsistent presentation audit completion')
        result.update({k:row[k] for k in fields})
        result.update(expansion_input_failures=input_failures,presentation_failures=presentation_failures,
                      expansion_complete=expansion_complete)
        result.update(range_complete=True,failure_index_complete=True,counters_status='complete-summary',semantic_acceptance=False,
                      summary=str(root/'audit-summary.json'),failure_records_path=str(root/'failures.jsonl'))
        return row


def shard_blob_paths(shard):
    paths = []
    language_root = shard/'languages'
    if language_root.exists():
        if language_root.is_symlink() or not language_root.is_dir():
            raise ValueError('Unsafe shard language directory')
        paths.extend(language_root.iterdir())
    paths.extend(path for path in shard.iterdir() if path.name.endswith(('.wikblb','.wikblb.xz','.wikblb.xz.part')))
    for path in sorted(paths):
        if not stat.S_ISREG(path.lstat().st_mode): raise ValueError(f'Unsafe shard blob: {path}')
        if not path.name.endswith(('.wikblb','.wikblb.xz','.wikblb.xz.part')):
            raise ValueError(f'Unexpected shard blob: {path}')
        yield path


def cleanup_shard_compression_parts(shard):
    for part in list(shard_blob_paths(shard)):
        if not part.name.endswith('.xz.part'): continue
        raw = Path(str(part)[:-8]);target = Path(str(part)[:-5])
        # Never remove a possible sole recovery copy.
        recovery = [p for p in (raw,target) if p.exists()]
        if not recovery or any(not stat.S_ISREG(p.lstat().st_mode) for p in recovery):
            raise ValueError(f'Unresolved shard compression partial: {part}')
        unlink_artifact(part)


def sync_shard_directory(path):
    fd = os.open(path,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try: os.fsync(fd)
    finally: os.close(fd)


def compress_verified_shard(shard):
    """Native verification precedes this; all compressed recovery copies survive merge."""
    cleanup_shard_compression_parts(shard)
    def commit_batch(raws):
        missing = []
        for raw in raws:
            target = Path(str(raw)+'.xz')
            if target.exists():
                if not stat.S_ISREG(target.lstat().st_mode): raise ValueError(f'Unsafe compressed shard: {target}')
                verify_round_trip(raw,target)
                # A previous attempt may have left this target. Fresh encoders
                # already sync each verified inode before its final rename.
                fd = os.open(target, os.O_RDONLY | os.O_NOFOLLOW)
                try: os.fsync(fd)
                finally: os.close(fd)
            else:
                missing.append(raw)
        if len(missing) > 1:
            compress_small_batch_keep(missing,1024*1024)
        elif missing:
            compress(missing[0],1024*1024,workers=1)
        parents = sorted({raw.parent for raw in raws})
        # Every target and renamed entry is durable before the first raw deletion.
        for parent in parents: sync_shard_directory(parent)
        for raw in raws: unlink_artifact(raw)
        for parent in parents: sync_shard_directory(parent)

    pending = []
    pending_bytes = 0
    for raw in list(shard_blob_paths(shard)):
        if not raw.name.endswith('.wikblb'): continue
        size = raw.stat().st_size
        if size > SHARD_BATCH_BYTES:
            commit_batch([raw])
            continue
        if len(pending) == SHARD_BATCH_FILES or pending_bytes + size > SHARD_BATCH_BYTES:
            commit_batch(pending)
            pending = []
            pending_bytes = 0
        pending.append(raw)
        pending_bytes += size
    if pending: commit_batch(pending)


def edition_extraction_cache(workspace, selected):
    if selected is not None:
        return Path(selected)
    legacy = workspace/'input'/'extraction-cache'
    if os.path.lexists(legacy):
        return legacy
    # A retry can borrow the immutable repack and explicitly reuse this writable cache.
    return workspace/'extraction-cache'


def require_existing_extraction_cache(cache_root):
    try:
        mode = Path(cache_root).lstat().st_mode
    except FileNotFoundError:
        raise ValueError('Explicit extraction cache root must exist') from None
    if not stat.S_ISDIR(mode):
        raise ValueError('Extraction cache root must be a regular directory')


def extraction_cache_args(cache_root, staged):
    if cache_root is None:return []
    if is_fresh_archive(staged):
        raise ValueError('Fresh original archive input does not support a historical extraction cache')
    cache_root=Path(cache_root).absolute()
    if cache_root.is_symlink() or (cache_root.exists() and not cache_root.is_dir()):
        raise ValueError('Extraction cache root must be a regular directory')
    args = ['--extraction-cache-root',str(cache_root),
            '--verified-dump-sha256',staged['dump_sha256'],
            '--verified-index-sha256',staged['index_sha256']]
    if staged.get('version') == ORIGINAL_BZIP2_INPUT_VERSION:
        pages=staged.get('source_pages')
        if type(pages) is not int or not 0 <= pages <= 2**64-1:
            raise ValueError('Original archive cache requires verified source pages')
        args += ['--verified-source-pages',str(pages)]
    return args


def build_sharded(dump, staging, workspace, registry, zig, workers, items, now_unix, expansion_workers=None, interwiki_snapshot=None, interwiki_sha=None, auxiliary_snapshots=None, auxiliary_hashes=None, expansion_timeout_ms=None, build_identity=None, page_links_snapshot=None, page_redirects_snapshot=None, raw_shards_path=None, compress_shards=False, extraction_cache_root=None, reviewed_nonlexical=None, llvm_workers=None, staged_input_root=None, _staged_input_guard=None, presentation_audit_pages=None, retained_roles=None, continue_failed_shards=False, provider_update=None, shard_pages=None, page_window=None):
    interval=selected_shard_pages(shard_pages)
    restored=checked_restored_original(retained_roles)
    if page_window is not None and (restored is None or presentation_audit_pages is not None or continue_failed_shards):
        raise ValueError('Ordinary windows require restored original custody without audit continuation')
    if retained_roles is not None and (not compress_shards or not isinstance(retained_roles, RetainedNativeToolRoles)):
        raise ValueError('Retained roles require ordinary compressed sharded execution')
    if (retained_roles is not None and (getattr(_PREPARED_SOURCE,'request',None) is not None
            or getattr(_PREPARED_SOURCE,'value',None) is not None)
            and retained_roles.initial_sealed_generation is None and retained_roles.closed_whole_execution is None):
        raise ValueError('Prepared retained custody requires explicit closed execution selection')
    validate_presentation_audit_pages(presentation_audit_pages, continue_failed_shards)
    validate_llvm_workers(llvm_workers)
    if type(compress_shards) is not bool: raise ValueError('Invalid compressed shard mode')
    original_transport=original_archive_record(staged_input_root)
    archive_args=original_archive_args(original_transport)
    timeout_args=expansion_deadline_args(expansion_timeout_ms)
    if raw_shards_path is not None:
        raw_shards_path=external_raw_shards(workspace,raw_shards_path,create=True)
        state=read_build_envelope(workspace/'state.json')
        if state.get('raw_shards_path')!=str(raw_shards_path):
            raise ValueError('Raw shard location does not match workspace state')
        cleanup_dead_private_shards(raw_shards_path)
    edition,date=items[0]['wiki'],items[0]['date']
    workers=min(workers,MAX_PIPELINE_WORKERS)
    llvm_workers=workers if llvm_workers is None else llvm_workers
    expansion_workers=workers if expansion_workers is None else expansion_workers
    if type(expansion_workers) is not int or not 1 <= expansion_workers <= MAX_PAGE_EXPANSION_WORKERS:
        raise ValueError('Invalid page expansion worker count')
    initial_reference=getattr(retained_roles, 'initial_sealed_generation', None) if retained_roles is not None else None
    retained_workspace=initial_sealed_generation(initial_reference, retained_roles)[3] if initial_reference is not None else None
    closed_whole=getattr(retained_roles,'closed_whole_execution',None) if retained_roles is not None else None
    if closed_whole is not None:
        if retained_roles.initial_sealed_context!=retained_roles._closed_native_context or retained_roles._closed_whole_workspace_state is None:
            raise ValueError('Closed whole worker has not been adopted')
        retained_workspace=retained_roles._closed_native_context[0].parent.parent
    if restored is not None:
        restored=require_restored_original_state(retained_roles,workspace,build_identity,now_unix)
        if restored['dump']!=str(dump) or any(value is not None for value in (provider_update,extraction_cache_root,raw_shards_path)):
            raise ValueError('Restored original command changed its source')
        if retained_roles._restored_adopted_state[1].get('ordinary_window')!=page_window:
            raise ValueError('Ordinary window differs from adopted state')
        retained_workspace=Path(restored['root']).parent.parent
    expander_build=(retained_workspace if retained_workspace is not None else workspace)/'expander'
    page_links_sha=sha256_file(page_links_snapshot) if page_links_snapshot is not None else None
    page_redirects_sha=sha256_file(page_redirects_snapshot) if page_redirects_snapshot is not None else None
    generation=getattr(_PREPARED_SOURCE,'value',None)
    if generation is not None:
        generation.require_identity(build_identity)
        if generation.workspace!=workspace or generation.dump!=dump or generation.root!=expander_build/'.bundle-expander':
            raise ValueError('Retry selected another prepared generation')
    tools=generation.tools if generation is not None else None
    native_snapshots={**(auxiliary_snapshots or {}),**getattr(retained_roles,'staged_provider_inputs',{})}
    shard_catalog=native_snapshots.pop('figure-shard-observations',None)
    if shard_catalog is not None:
        if ('figure-page-observations' in native_snapshots or retained_roles is not None or
                generation is not None or getattr(_PREPARED_SOURCE,'request',None) is not None or provider_update):
            raise ValueError('Partitioned Figure observations require the ordinary per-shard Writer')
    figure_inputs=figure_compatibility_paths(auxiliary_snapshots)
    if tools is not None:
        check_figure_compatibility(tools['dict-blob-build'],figure_inputs,edition,date)
    native_ready=True
    writer_transition=getattr(retained_roles, 'writer_figure_transition', None) if retained_roles is not None else None
    worker_auxiliary_hashes=auxiliary_hashes
    if (stored := (build_identity or {}).get('figure_raw_storage')):
        worker_auxiliary_hashes = {**auxiliary_hashes, 'figure-sizing-raw': stored['sha256']}
    for key in ('category_storage','figure_packed_storage','wikibase_packed_storage'):
        if (stored_roles := (build_identity or {}).get(key)):
            worker_auxiliary_hashes = {**worker_auxiliary_hashes,
                                       **{role: stored['sha256'] for role, stored in stored_roles.items()}}
    if shard_catalog is not None:
        worker_auxiliary_hashes={name:digest for name,digest in worker_auxiliary_hashes.items() if name!='figure-shard-observations'}
    if initial_reference is not None:
        worker_auxiliary_hashes=initial_sealed_worker_hashes(auxiliary_hashes,retained_roles.closed_native_origin['identity']['providers'])
    if closed_whole is not None:
        worker_auxiliary_hashes=retained_roles._closed_whole_workspace_state['native_generation']['build_inputs']['auxiliary_snapshot_sha256']
    seal_for_provider_updates=(generation is None and getattr(_PREPARED_SOURCE,'request',None) is None
                               and not is_fresh_archive(original_transport)
                               and WIKIBASE_PROVIDER_ROLES <= set(auxiliary_hashes or {}))
    if provider_update:
        if (initial_reference is not None or not seal_for_provider_updates or provider_update['root']!=str(expander_build/'.bundle-expander')
                or provider_update['dump']!=str(dump)):
            raise ValueError('Provider update selected another native generation')
        import extraction_cache as native_cache
        with build_phase(edition,date,'wikibase_provider_update') as update_result:
            native_cache.finish_wikibase_provider_update(provider_update,
                {auxiliary_snapshot_filename(name):auxiliary_hashes[name] for name in WIKIBASE_PROVIDER_ROLES})
            update_result['seal_sha256']=bind_native_generation(workspace,dump,build_identity,updating=True)
            update_result['native_recompiled']=False
    elif restored is not None:
        native_ready=require_restored_original_state(retained_roles,workspace,build_identity,now_unix)==restored
    elif generation is None:
        state_path=workspace/'state.json'
        binding=read_build_envelope(state_path).get('native_generation') if state_path.is_file() else None
        if binding is not None:
            import extraction_cache as native_cache
            expected_binding_keys=({'seal_sha256','dump','build_inputs','retained_expander_root','closed_whole_execution'} if closed_whole is not None else {'seal_sha256','dump','build_inputs','retained_expander_root'} if initial_reference is not None else {'seal_sha256','dump','build_inputs','writer_figure_transition'} if writer_transition is not None else {'seal_sha256','dump','build_inputs'})
            if (not isinstance(binding,dict) or set(binding)!=expected_binding_keys
                    or binding['dump']!=str(dump)):
                raise ValueError('Bound ordinary native generation changed')
            if retained_workspace is not None and binding['retained_expander_root']!=str(expander_build/'.bundle-expander'):
                raise ValueError('Retained initial sealed root changed')
            if closed_whole is not None and binding['closed_whole_execution']!=closed_whole:
                raise ValueError('Closed whole native generation history changed')
            if writer_transition is not None:
                if binding['writer_figure_transition']!=writer_transition:
                    raise ValueError('Writer Figure transition binding changed')
                worker_auxiliary_hashes=binding['build_inputs']['auxiliary_snapshot_sha256']
            native_ready=native_cache.frozen_runtime_context(expander_build/'.bundle-expander',dump,binding['seal_sha256'],
                **getattr(retained_roles,'_closed_native_context_options',{})) is not None
    worker_ready=native_ready and expander_ready(expander_build,worker_auxiliary_hashes,interwiki_sha,page_links_sha,page_redirects_sha) if generation is None else True
    if writer_transition is not None and not worker_ready:
        raise ValueError('Selected Writer Figure transition worker changed; existing generation preserved')
    if retained_workspace is not None and not worker_ready:
        raise ValueError('Selected initial sealed worker inputs changed; existing generation preserved')
    if generation is None and not worker_ready:
        if expander_build.exists(): remove_artifact_tree(expander_build)
        staged=read_small_json((staged_input_root if staged_input_root is not None else workspace/'input')/'.complete.json')
        extraction_cache=None if is_fresh_archive(original_transport) else edition_extraction_cache(workspace, extraction_cache_root)
        tools=prepare_blob_tools(workspace,zig,edition,date,build_identity,
                  expander_args=[str(dump),str(expander_build),
                     *(['--expander-only'] if retained_roles is not None else []),*archive_args,
                     *(['--interwiki-map-snapshot',str(interwiki_snapshot)] if interwiki_snapshot else []),
                     *pipeline_snapshot_args(registry,native_snapshots,page_links_snapshot,page_redirects_snapshot),
                     '--llvm-workers',str(llvm_workers),
                     '--parse-workers',str(min(workers,64)),'--page-workers',str(min(workers,16)),
                     *(['--expander-only'] if retained_roles is None else []),
                     *(['--seal-prepared-source'] if seal_for_provider_updates or getattr(_PREPARED_SOURCE,'request',None) is not None else []),
                     *extraction_cache_args(extraction_cache,staged)], **({'figure_inputs':figure_inputs} if figure_inputs is not None else {}), **({'retained_roles':retained_roles} if retained_roles is not None else {}))
        if seal_for_provider_updates:
            bind_native_generation(workspace,dump,build_identity)
    expander=expander_build/'.bundle-expander'
    with build_phase(edition,date,'page_index_count') as result:
        index_path=expander/'page-index.tsv'
        selection = shard_page_options(shard_pages)
        census = reviewed_xml_member(dict(edition=edition,date=date,build_inputs=build_identity))
        selection.update(reviewed_index_selection(census, dump, expander, original_transport))
        index=inspect_page_index(index_path, **selection)
        indexed_pages=index['rows']
        result['pages']=indexed_pages
        result['sha256']=index['sha256']
    books={}
    if shard_catalog is not None:
        import prepare_figure_shard_observations as parts
        books,unobserved=parts.bind_plan(shard_catalog,auxiliary_hashes[parts.ROLE],interval,(index_path,index),edition,date)
    def shard_coverage(path,start,limit,offset):
        record=validate_page_coverage(path,start,limit,index,offset)
        return parts.check_coverage(books,start,record) if books else record
    def check_shard_inputs():
        if books and os.path.lexists(expander/'figure-page-observations.json'):
            raise ValueError('Unexpected shared Figure book during partitioned execution')
        if restored is not None:require_restored_original_state(retained_roles,workspace,build_identity,now_unix)
        require_index_identity(index_path,index)
        if _staged_input_guard is not None:_staged_input_guard()
    cache_record=json.loads(((staged_input_root if staged_input_root is not None else workspace/'input')/'.complete.json').read_text())
    if type(cache_record.get('source_pages')) is not int or cache_record['source_pages']<0:
        raise ValueError('Staged dump lacks a verified source page count')
    if indexed_pages!=cache_record['source_pages']:
        raise ValueError('Page index count differs from staged source pages')
    if restored is not None and indexed_pages!=restored['source_pages']:
        raise ValueError('Restored source page count differs')
    window_start,window_end=selected_ordinary_window(page_window,indexed_pages,interval)
    reviewed_path = None
    if reviewed_nonlexical is not None:
        reviewed_path = nonlexical.materialize(reviewed_nonlexical,dump,index_path,workspace/nonlexical.NAME)
        nonlexical.bind_identity(workspace,build_identity,reviewed_nonlexical)
    reviewed_args = ['--reviewed-nonlexical',str(reviewed_path)] if reviewed_path is not None else []
    writer_input_args = list(archive_args)
    if writer_transition is not None or closed_whole is not None:
        roots={Path(auxiliary_snapshots[name]).parent for name in WRITER_FIGURE_ROLES}
        if len(roots)!=1:raise ValueError('Writer Figure observations require one complete pinned root')
        writer_input_args += ['--figure-input-root',str(roots.pop())]
    writer_input_args += initial_sealed_writer_snapshot_args(initial_reference, closed_whole, auxiliary_snapshots,
        retained_roles.closed_native_origin['identity']['providers'] if initial_reference is not None else None)

    if tools is None:
        tools=prepare_blob_tools(workspace,zig,edition,date,build_identity, **({'figure_inputs':figure_inputs} if figure_inputs is not None else {}), **({'retained_roles':retained_roles} if retained_roles is not None else {}))
    request=getattr(_PREPARED_SOURCE,'request',None)
    if generation is None and request is not None:
        with build_phase(edition,date,'prepared_source_authorization') as authorization:
            generation=request.offer(workspace,dump,tools,build_identity,now_unix)
            authorization['authorized']=generation is not None
        if generation is not None:tools=generation.tools
    blob_builder=tools['dict-blob-build'];verifier=tools['dict-blob-verify'];merger=tools['dict-blob-merge']
    shards_root=raw_shards_path if raw_shards_path is not None else workspace/'shards'
    shards_root.mkdir(exist_ok=True)
    cleanup_dead_private_shards(shards_root)
    # A verified or complete-but-unmarked contiguous prefix is reusable after
    # a crash. The native continuous builder owns only an absent suffix, so it
    # cannot replace an existing shard directory.
    limits=parts.shard_limits(window_start,window_end,interval,books,unobserved) if books else None
    shard_starts=list(limits) if limits is not None else list(range(window_start,window_end,interval))

    def shard_limit(start):
        return limits[start] if limits is not None else min(interval,window_end-start)

    prefix=[]
    for start in ([] if compress_shards else shard_starts):
        shard=shards_root/f'{start:08d}'
        if not shard.exists(): break
        limit=shard_limit(start)
        check_shard_inputs()
        try:
            shard_coverage(shard,start,limit,index['offsets'][start])
        except ValueError:
            print(f'Rebuilding shard with invalid coverage {items[0]["wiki"]} start={start}',flush=True)
            remove_artifact_tree(shard)
            break
        # A verifier failure can be a transient resource/tool failure. Preserve
        # the existing shard and stop; only invalid coverage permits deletion.
        verifier.run([str(shard)],
                  edition,date,'resume_shard_verify',start_page=start,pages=limit)
        check_shard_inputs()
        marker=shard/'.verified'
        if not marker.is_file(): marker.write_text('verified\n')
        prefix.append(shard)
    missing_starts=shard_starts[len(prefix):]
    shard_paths=list(prefix)
    continuous_handled=not missing_starts
    # A noncontiguous set of completed shards can arise from older builds.
    # Preserve those outputs and use the existing single-shard fallback.
    if not books and presentation_audit_pages is None and not compress_shards and missing_starts and all(not (shards_root/f'{start:08d}').exists() for start in missing_starts):
        first=missing_starts[0]
        check_shard_inputs()
        blob_builder.run([str(dump),str(shards_root),
                   '--expander-root',str(expander),'--start-page',str(first),
                   '--limit-pages',str(indexed_pages-first),
                   '--index-byte-offset',str(index['offsets'][first]),
                   '--shard-pages',str(interval),
                   '--workers',str(expansion_workers),'--now-unix',str(now_unix),*timeout_args,*reviewed_args,*writer_input_args],
                  edition,date,'continuous_shard_build',start_page=first,pages=indexed_pages-first)
        check_shard_inputs()
        for start in missing_starts:
            shard=shards_root/f'{start:08d}'
            limit=min(interval,indexed_pages-start)
            shard_coverage(shard,start,limit,index['offsets'][start])
            verifier.run([str(shard)],
                      edition,date,'shard_verify',start_page=start,pages=limit)
            (shard/'.verified').write_text('verified\n')
            check_shard_inputs()
        shard_paths=prefix+[shards_root/f'{start:08d}' for start in missing_starts]
        continuous_handled=True
    failed_shards=[]
    if not continuous_handled:
        session=None
        acknowledged_start=None
        if not books and page_window is None and compress_shards and presentation_audit_pages is None and shards_root.is_absolute() and workspace.is_absolute():
            present=[os.path.lexists(shards_root/f'{start:08d}') for start in shard_starts]
            if False in present:
                first_missing=present.index(False)
                if len(present)-first_missing>=2 and not any(present[first_missing:]):
                    if supports_acknowledged_shards(blob_builder):
                        acknowledged_start=shard_starts[first_missing]
        with ExitStack() as shard_sessions:
            # The contiguous prefix is already verified and in shard_paths.
            for start in missing_starts:
                limit=shard_limit(start)
                offset=index['offsets'][start]
                check_shard_inputs()
                shard=shards_root/f'{start:08d}'
                marker=shard/'.verified'
                if shard.exists():
                    try:
                        shard_coverage(shard,start,limit,offset)
                    except ValueError:
                        print(f'Rebuilding shard with invalid coverage {items[0]["wiki"]} start={start}',flush=True)
                        remove_artifact_tree(shard)
                    else:
                        verifier.run([str(shard)],
                                  edition,date,'resume_shard_verify',start_page=start,pages=limit)
                        check_shard_inputs()
                        if not marker.is_file(): marker.write_text('verified\n')
                        if compress_shards:
                            with build_phase(edition,date,'shard_compress',start_page=start,pages=limit):
                                compress_verified_shard(shard)
                        shard_paths.append(shard);continue
                selected_args=writer_input_args
                if start in books:
                    path,digest=books[start]
                    if path.is_symlink() or sha256_file(path)!=digest:
                        raise ValueError('Selected Figure shard book changed')
                    selected_args=[*writer_input_args,'--figure-page-observations-snapshot',str(path)]
                native_args=[str(dump),str(shard),
                         '--expander-root',str(expander),'--start-page',str(start),'--limit-pages',str(limit),
                         '--index-byte-offset',str(offset),
                         '--workers',str(expansion_workers),'--now-unix',str(now_unix),*timeout_args,*reviewed_args,*selected_args]
                evidence_root=workspace.with_name(workspace.name+'.failures')
                if start==acknowledged_start:
                    # Launch once for the absent suffix; the next request releases
                    # the Writer only after verification and raw retirement.
                    arguments=[str(dump),str(shards_root),'--expander-root',str(expander),
                        '--workers',str(expansion_workers),'--now-unix',str(now_unix),
                        '--acknowledged-shards',str(evidence_root),*timeout_args,*reviewed_args,*selected_args]
                    session=shard_sessions.enter_context(acknowledged_shards(blob_builder,arguments))
                try:
                    attempt=build_shard_with_retries(blob_builder,native_args,shard,evidence_root,edition,date,start,limit,
                        lambda:check_shard_inputs(),
                        lambda:shard_coverage(shard,start,limit,offset),
                        **({'session':session,'offset':offset} if session is not None else {}))
                except (DeterministicPresentationFailure, DeterministicBuildInputFailure) as failure:
                    if presentation_audit_pages is not None and failure.presentation_continuation_safe and failure.error_name in (
                            'UncompiledPresentation','UncompiledTemplate','InvalidPreContext','InvalidHeadingProjection',
                            *MISSING_EXPANSION_INPUT_ERRORS):
                        def check_audit_inputs():
                            if generation is not None:generation.require_unchanged()
                            check_shard_inputs()
                        # Earlier in-flight pages can remain unconsumed when a later
                        # worker fails. Start at the shard lower bound, never ordinal+1.
                        failure.presentation_audit=lambda receipt=failure.failure_receipt:audit_failed_shard(blob_builder,dump,expander,
                            evidence_root,edition,date,start,indexed_pages,min(presentation_audit_pages,limit) if books else presentation_audit_pages,
                            expansion_workers,now_unix,timeout_args,[*reviewed_args,*selected_args],check_audit_inputs,receipt)
                        if continue_failed_shards:
                            # Never extend a failed shard's audit into another shard.
                            # Only this typed, source-bound rejection permits continuation.
                            try:
                                summary=audit_failed_shard(blob_builder,dump,expander,evidence_root,
                                    edition,date,start,indexed_pages,min(presentation_audit_pages,limit),
                                    expansion_workers,now_unix,timeout_args,[*reviewed_args,*selected_args],
                                    check_audit_inputs,failure.failure_receipt)
                            except Exception as audit_error:
                                failure.presentation_audit=None
                                failure.add_note('Presentation continuation incomplete: '+str(audit_error))
                                phase_event(edition,date,'presentation_diagnostic_continuation','incomplete',
                                    error_type=type(audit_error).__name__,error=str(audit_error),
                                    original_failure_receipt=failure.failure_receipt)
                                raise failure from audit_error
                            failure.presentation_audit=None
                            failed_shards.append(failure)
                            failure.presentation_audit_summary=summary
                            phase_event(edition,date,'failed_shard_retained','end',start_page=start,pages=limit,
                                original_failure_receipt=failure.failure_receipt,audit_complete=True,
                                shard_verified=False,publication_created=False)
                            continue
                    raise
                # Preserve a completed shard if verification fails because of
                # a transient tool/resource error. The next run revalidates it.
                verifier.run([str(shard)],
                          edition,date,'shard_verify',start_page=start,pages=limit,attempt=attempt)
                check_shard_inputs()
                marker.write_text('verified\n')
                if compress_shards:
                    with build_phase(edition,date,'shard_compress',start_page=start,pages=limit):
                        compress_verified_shard(shard)
                shard_paths.append(shard)

    if failed_shards:
        # Incomplete shard sets never enter coverage, merge or publication. Every
        # successful shard keeps its ordinary coverage and verifier marker.
        first=failed_shards[0]
        first.failed_shards=tuple(failed_shards)
        first.add_note('Failed shard receipts: '+', '.join(f.failure_receipt for f in failed_shards))
        phase_event(edition,date,'shard_continuation','failed',failed_shards=len(failed_shards),
                    verified_shards=len(shard_paths),expected_shards=len(shard_starts),
                    original_failure_receipts=[f.failure_receipt for f in failed_shards],
                    coverage_complete=False,publication_created=False)
        raise first
    check_shard_inputs()
    actual_pages=sum(shard_coverage(path,start,shard_limit(start),index['offsets'][start])['pages_seen']
                     for path,start in zip(shard_paths,shard_starts))
    if page_window is not None:
        if actual_pages!=window_end-window_start:raise ValueError('Incomplete ordinary window coverage')
        result=dict(schema='wikidict.ordinary-window.v1',start_page=window_start,requested_limit=window_end-window_start,
                    pages_seen=actual_pages,input_pages=indexed_pages,page_index_sha256=index['sha256'],
                    page_index_identity=index['identity'],shards=[str(p)for p in shard_paths],
                    native_generation=read_build_envelope(workspace/'state.json')['native_generation'],
                    whole_dictionary=False,publication_created=False)
        (workspace/'ordinary-window.json').write_text(build_envelope_text(result))
        return result
    if actual_pages!=indexed_pages: raise ValueError('Incomplete total shard page coverage')
    coverage=dict(version=1,start_page=0,requested_limit=None,index_byte_offset=0,pages_seen=actual_pages,
                  expected_input_pages=indexed_pages,page_index_identity=index['identity'],page_index_sha256=index['sha256'],page_index_rows=indexed_pages)
    if 'reviewed_text_ranges' in index:
        coverage['reviewed_text_ranges'] = index['reviewed_text_ranges']
    metadata_texts=[json.dumps(coverage,sort_keys=True)+'\n',json.dumps(now_unix)+'\n',verified_content(build_identity)]
    if interwiki_snapshot is not None:metadata_texts.append(interwiki_sha+'\n')
    if auxiliary_hashes:metadata_texts.append(json.dumps(auxiliary_hashes,sort_keys=True)+'\n')
    if build_identity is not None:metadata_texts.append(json.dumps(build_identity,sort_keys=True)+'\n')
    if staging.exists(): remove_artifact_tree(staging)
    admission=require_merge_disk_space(shard_paths,staging,BUILD_DISK_RESERVE_BYTES,
        metadata_paths=(expander_build/'compile-plan.tsv',),metadata_texts=metadata_texts,
        **({'reviewed_manifest_path':reviewed_path} if reviewed_path is not None else {}),
        **({'allow_compressed':True,'compressed_output':True} if compress_shards else {}))
    phase_event(edition,date,'merge_disk_admission','admitted',**admission)
    merger.run([*(['--compress-output'] if compress_shards else []),*reviewed_args,str(staging),*[str(path) for path in shard_paths]],
              edition,date,'merge',shards=len(shard_paths))
    verifier.run([str(staging)],
              edition,date,'merged_verify',shards=len(shard_paths))
    (staging/'page-coverage.json').write_text(json.dumps(coverage,sort_keys=True)+'\n')
    if reviewed_path is not None:
        nonlexical.require(nonlexical.read_bytes(reviewed_path)==nonlexical.read_bytes(staging/nonlexical.NAME), 'Native merge execution manifest differs')
        nonlexical.check_coverage(staging,build_identity)
    plan=expander_build/'compile-plan.tsv'
    if plan.is_file(): shutil.copyfile(plan,staging/'compile-plan.tsv')
    if interwiki_snapshot is not None:
        if sha256_file(interwiki_snapshot)!=interwiki_sha:
            raise ValueError('Interwiki map snapshot changed during build')
        (staging/INTERWIKI_SHA_NAME).write_text(interwiki_sha+'\n')
    if auxiliary_hashes or build_identity is not None:
        final_hashes,final_captures=_validated_auxiliary_state(auxiliary_snapshots)
        if auxiliary_hashes:
            if final_hashes!=auxiliary_hashes:
                raise ValueError('Auxiliary snapshot changed during build')
            (staging/AUXILIARY_SHA_NAME).write_text(json.dumps(auxiliary_hashes,sort_keys=True)+'\n')
        if build_identity is not None:
            manifests,artifacts=_project_auxiliary_capture_identities(final_captures)
            if (manifests!=build_identity.get('auxiliary_capture_sha256',{}) or
                    artifacts!=build_identity.get('auxiliary_capture_artifact_sha256',{})):
                raise ValueError('Auxiliary capture changed during build')
    if page_links_snapshot is not None and sha256_file(page_links_snapshot)!=page_links_sha:
        raise ValueError('Derived page links changed during sharded build')
    if page_redirects_snapshot is not None and sha256_file(page_redirects_snapshot)!=page_redirects_sha:
        raise ValueError('Derived page redirects changed during sharded build')
    (staging/NOW_UNIX_NAME).write_text(json.dumps(now_unix)+'\n')
    persist_build_identity(staging,build_identity)
    if _staged_input_guard is not None:_staged_input_guard()
    seal_verified_publication_inventory(staging,**({'fresh_compressed':True} if compress_shards else {}))
    (staging/VERIFIED_MARKER).write_text(verified_content(build_identity))
    if generation is not None:
        request=getattr(_PREPARED_SOURCE,'request',None)
        if request is None:raise ValueError('Missing parent-bound prepared request at finalization')
        with build_phase(edition,date,'prepared_source_finalization'):
            request.finalize(generation,staging)
    # The merged staging tree is now the sole verified publication source.
    # Drop raw shards and the transient expander before XZ publication so peak
    # disk usage is not shards + merged raw + compressed output simultaneously.
    if retained_roles is not None:retained_roles.release_workspace_inputs(workspace)
    cleanup_shard_workspace(workspace)


def build(items, downloads, output, zig, compression_workers=None, expansion_workers=None, interwiki_snapshot=None, auxiliary_snapshots=None, expansion_timeout_ms=None, now_unix=None, raw_shard_root=None, compress_shards=False, extraction_cache_root=None, reviewed_nonlexical_review=None, llvm_workers=None, staged_input_root=None, presentation_audit_pages=None, retained_roles=None, continue_failed_shards=False, shard_pages=None, original_archives=False):
    require_reviewed_archive_compatibility(reviewed_nonlexical_review,staged_input_root)
    selected_shard_pages(shard_pages)
    validate_presentation_audit_pages(presentation_audit_pages, continue_failed_shards)
    selected_staged_input_root(items,staged_input_root,output,raw_shard_root,extraction_cache_root)
    validate_llvm_workers(llvm_workers)
    artifact_path(output)
    if raw_shard_root is not None: artifact_path(raw_shard_root)
    validate_now_unix(now_unix)
    timeout_args=expansion_deadline_args(expansion_timeout_ms)
    for item in items:
        validate_item(item)
    edition, date = items[0]['wiki'], items[0]['date']
    with ExitStack() as owned:
        prepared_request=os.environ.get('WIKIDICT_PREPARED_SOURCE_ATTEMPT')
        if prepared_request is not None:
            owned.enter_context(prepared_source_request(json.loads(prepared_request)))
        try:
            with build_phase(edition,date,'edition_build') as result:
                parent = output / edition
                parent.mkdir(parents=True, exist_ok=True)
                # Keep the inode: deleting lock files permits two independent locks.
                lock=owned.enter_context((parent / (date + '.lock')).open('a'))
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    raise ValueError(f'Build already running: {parent / date}') from None
                initial_reference = getattr(retained_roles, 'initial_sealed_generation', None) if retained_roles is not None else None
                if initial_reference is not None or getattr(retained_roles,'closed_whole_execution',None) is not None:
                    root=(initial_sealed_generation(initial_reference,retained_roles)[3]/'expander'/'.bundle-expander'
                          if initial_reference is not None else retained_roles._closed_native_context[0])
                    owned.enter_context(acquire_build_resource_lock(root/'.compiler-inputs.lock'))
                # An existing publication is verification-only even when input or
                # publication checks fail before build_locked can return its mode.
                # Legitimate producers share this edition lock; success still overrides.
                if (parent / date / 'complete.json').exists():
                    result['execution_mode']='existing_output'
                indexed={}
                if original_archives and reviewed_nonlexical_review is None:
                    staged_input_root,indexed=select_original_archive_input(items,downloads,output,compression_workers or 1,
                        staged_input_root=staged_input_root,extraction_cache_root=extraction_cache_root,
                        raw_shard_root=raw_shard_root,retained_roles=retained_roles)
                mode=build_locked(items, downloads, output, zig, compression_workers, expansion_workers, interwiki_snapshot, auxiliary_snapshots, **({'expansion_timeout_ms':expansion_timeout_ms} if expansion_timeout_ms is not None else {}), **({'now_unix':now_unix} if now_unix is not None else {}), **({'raw_shard_root':raw_shard_root} if raw_shard_root is not None else {}), **({'compress_shards':True} if compress_shards else {}), **({'extraction_cache_root':extraction_cache_root} if extraction_cache_root is not None else {}), reviewed_nonlexical_review=reviewed_nonlexical_review, **({'llvm_workers':llvm_workers} if llvm_workers is not None else {}), **({'staged_input_root':staged_input_root} if staged_input_root is not None else {}), **({'presentation_audit_pages':presentation_audit_pages} if presentation_audit_pages is not None else {}), **({'continue_failed_shards':True} if continue_failed_shards else {}), **({'retained_roles':retained_roles} if retained_roles is not None else {}), **shard_page_options(shard_pages), **({'_indexed_originals':indexed} if indexed else {}))
                result['execution_mode']=mode
                return mode
        except (DeterministicPresentationFailure, DeterministicBuildInputFailure) as failure:
            if failure.presentation_audit is not None:
                try:
                    failure.presentation_audit()
                except Exception as audit_error:
                    # The typed failure remains the final edition result. An
                    # incomplete audit is explicit, including resource/I/O/input
                    # errors; both exceptions and original capture are retained.
                    failure.add_note('Presentation continuation incomplete: '+str(audit_error))
                    phase_event(edition,date,'presentation_diagnostic_continuation','incomplete',
                                error_type=type(audit_error).__name__,error=str(audit_error),
                                original_failure_receipt=failure.failure_receipt)
                    raise failure from audit_error
            raise


FALLBACK_GZIP_MIN_BYTES = 1024 * 1024


def open_fallback_report(path, mode):
    options = {'encoding': 'utf-8'} if mode == 'rt' else {}
    if path.name == FALLBACK_GZIP_NAME:
        return gzip.open(path, mode, **options)
    return path.open(mode, **options)


def copy_decoded_snapshot(path, output, size, digest, codec='gzip', *, label='snapshot'):
    if type(size) is not int or size < 0 or not isinstance(digest, str) or not re.fullmatch('[0-9a-f]{64}', digest):
        raise ValueError(f'Invalid decoded {label} identity')
    before = index_identity(path.stat())
    hashed = hashlib.sha256()
    total = 0
    if codec == 'zstd' and zstd is None:
        raise ValueError('Zstandard support is required for this snapshot')
    opener = gzip.open if codec == 'gzip' else zstd.open
    codec_errors = (OSError, EOFError, zlib.error) + ((zstd.ZstdError,) if codec == 'zstd' else ())
    try:
        with opener(path, 'rb') as stream:
            while block := stream.read(min(1024 * 1024, size - total + 1)):
                total += len(block)
                if total > size:
                    raise ValueError(f'Decoded {label} exceeds its sealed size')
                hashed.update(block)
                if output is not None:
                    output.write(block)
    except codec_errors as error:
        raise ValueError(f'Invalid {codec} {label}') from error
    if total != size or hashed.hexdigest() != digest or index_identity(path.stat()) != before:
        raise ValueError(f'Decoded {label} differs from its sealed bytes')


def require_decoded_fallback_report(path, expected):
    copy_decoded_snapshot(path, None, expected['size'], expected['sha256'], label='fallback report')


def compress_publication_fallback(root, expected):
    raw = artifact_path(root / FALLBACK_REPORT_NAME)
    target = artifact_path(root / FALLBACK_GZIP_NAME)
    part = artifact_path(root / (FALLBACK_GZIP_NAME + '.part'))
    before = index_identity(raw.stat())
    with part.open('xb') as output:
        try:
            with raw.open('rb') as source, gzip.GzipFile(filename='', mode='wb', fileobj=output, compresslevel=1, mtime=0) as archive:
                shutil.copyfileobj(source, archive, length=1024 * 1024)
            output.flush()
            os.fsync(output.fileno())
            require_decoded_fallback_report(part, expected)
            if index_identity(raw.stat()) != before:
                raise ValueError('Plain fallback report changed during compression')
            record = {'size': part.stat().st_size, 'sha256': sha256_file(part)}
            if record['size'] >= expected['size']:
                return None
            os.replace(part, target)
            sync_shard_directory(root)
            return record
        finally:
            unlink_artifact(part, missing_ok=True)


def validate_fallback_report(path, namespace_counts=None, reason_counts=None, *, excluded=()):
    if not path.is_file():
        raise ValueError(f'Missing fallback report: {path}')
    with open_fallback_report(path, 'rt') as lines:
        counts, reasons_seen = fallback_record_counts(lines, path, excluded=excluded)
    if namespace_counts is not None:
        # Commit the output only after the complete report is valid.
        namespace_counts.clear()
        namespace_counts.update(counts)
    if reason_counts is not None:
        # Reasons overlap across pages; these counts are not an acceptance verdict.
        reason_counts.clear()
        reason_counts.update(reasons_seen)
    return sum(counts.values())

BUILD_IDENTITY_NAME = '.build-inputs.json'
VERIFIED_MARKER = '.verified-blobs'
VERIFIED_INVENTORY_NAME = '.verified-publication-inventory.json'
INTERWIKI_SHA_NAME = '.interwiki-map.sha256'
AUXILIARY_SHA_NAME = '.auxiliary-snapshots.sha256.json'
# Bump this when page framing, member encoding or index semantics change; the
# input cache identity and published artifacts both include this contract.
DUMP_STAGING_VERSION = 'page-aligned-zstd-parallel-v2'
VERIFIED_CONTENT = f'dump-staging-version={DUMP_STAGING_VERSION}\n'

def publication_dump_transport(identity):
    archive=identity.get('original_archive_input') if isinstance(identity,dict) else None
    if archive is None:
        return {'dump_staging_version':DUMP_STAGING_VERSION,'dump_codec':'zstd','dump_stream_kind':'multistream-zstd'}
    if (not isinstance(archive,dict) or not isinstance(archive.get('selection'),dict)
            or archive['selection'].get('version') not in (ORIGINAL_BZIP2_INPUT_VERSION,FRESH_BZIP2_INPUT_VERSION)):
        raise ValueError('Invalid publication archive transport selection')
    return {'dump_staging_version':(FRESH_BZIP2_COORDINATE_VERSION if is_fresh_archive(archive['selection']) else DUMP_STAGING_VERSION),
            'dump_codec':'bzip2','dump_stream_kind':'original-bzip2-blocks'}


def verified_content(identity):
    return 'dump-staging-version='+publication_dump_transport(identity)['dump_staging_version']+'\n'


def require_current_staging_version(path, version, metadata=None):
    expected=publication_dump_transport(metadata.get('build_inputs') if metadata is not None else None)
    if version != expected['dump_staging_version']:
        raise ValueError(f'Outdated dump staging at {path}; rebuild in a new output directory (existing output preserved)')
    if metadata is not None:
        if any(metadata.get(key)!=value for key,value in expected.items()):
            raise ValueError(f'Inconsistent publication dump transport at {path}')

def publication_inventory(root, *, allow_raw=False, allow_fallback_pair=False, hash_member=None, existing_manifest=None, staging_parts=None):
    """Pin verified data bytes so resume cannot bless missing or changed output."""
    required={'languages.tsv','page-coverage.json','namespace-coverage.json'}
    fallback_names={FALLBACK_REPORT_NAME,FALLBACK_GZIP_NAME}
    metadata=required|fallback_names|{nonlexical.NAME,'compile-plan.tsv','module-compile-plan.tsv',BUILD_IDENTITY_NAME,
                       INTERWIKI_SHA_NAME,AUXILIARY_SHA_NAME,NOW_UNIX_NAME,NATIVE_ROLE_DETAILS_NAME}
    if root.is_symlink() or not root.is_dir():raise ValueError('Unsafe publication directory')
    pending=[root];files=[]
    while pending:
        for path in pending.pop().iterdir():
            name=path.relative_to(root).as_posix()
            if path.is_symlink():raise ValueError('Unsafe publication artifact: '+name)
            if path.is_dir():
                # Reader indexes live beside root feature blobs or language blobs.
                if name in ('.dict-cache','languages/.dict-cache'):
                    if any(member.name.endswith(('.wikblb','.wikblb.xz','.xz.part')) for member in path.rglob('*')):
                        raise ValueError(f'Unexpected publication payload in reader indexes: {path}')
                    continue
                if path.name=='.bundle-expander':raise ValueError('Transient compiler tree in publication')
                pending.append(path)
            else:files.append(path)
    inventory={}
    identity=None
    for path in sorted(files):
        name=path.relative_to(root).as_posix()
        if path.is_symlink():raise ValueError('Unsafe publication artifact: '+name)
        if name in ('complete.json',VERIFIED_MARKER,VERIFIED_INVENTORY_NAME):continue
        if staging_parts is not None and (name.endswith('.wikblb.xz.part') or name==FALLBACK_GZIP_NAME+'.part'):
            stamp=path.lstat()
            if not stat.S_ISREG(stamp.st_mode):raise ValueError('Invalid staging partial: '+name)
            staging_parts[name]=index_identity(stamp)
            continue
        if not path.is_file() or (name not in metadata and not name.endswith('.wikblb.xz') and
                                  not (allow_raw and name.endswith('.wikblb'))):
            raise ValueError('Unexpected publication artifact: '+name)
        before=index_identity(path.stat())
        if name == BUILD_IDENTITY_NAME and existing_manifest is not None:
            # This hidden record sorts before any dictionary payload. Authenticate
            # and compare the exact bytes here, rather than hash them twice or
            # read a whole edition before noticing it has different build options.
            pin = existing_manifest['publication_files'].get(name)
            identity = read_matching_build_inputs(path, pin, existing_manifest['build_inputs'], BUILD_ENVELOPE_MAX_BYTES)
            digest = pin['sha256']
        else:
            digest=hash_member(name, path) if hash_member is not None else sha256_file(path)
        if index_identity(path.stat())!=before:raise ValueError('Publication artifact changed while reading: '+name)
        inventory[name]={'size':before['size'],'sha256':digest}
    if BUILD_IDENTITY_NAME in inventory or NATIVE_ROLE_DETAILS_NAME in inventory:
        path = root/BUILD_IDENTITY_NAME
        if identity is None:
            identity = read_small_json(path, BUILD_ENVELOPE_MAX_BYTES)
            if not isinstance(identity, dict):
                raise ValueError(f'Invalid build envelope: {path}')
        restore_publication_build_identity(root, identity)
        if NATIVE_ROLE_DETAILS_NAME in inventory:
            reference = identity.get(NATIVE_ROLE_DETAILS_KEY)
            if (not isinstance(reference, dict) or inventory[NATIVE_ROLE_DETAILS_NAME] != {
                    'size': reference['size'], 'sha256': reference['sha256']}):
                raise ValueError('Unbound native role detail publication member')
    fallback_members=fallback_names.intersection(inventory)
    if not required.issubset(inventory) or not fallback_members:
        raise ValueError('Missing required publication report or language manifest')
    if len(fallback_members) != 1 and not allow_fallback_pair:
        raise ValueError('Multiple published fallback reports')
    return inventory

_UNCLASSIFIED_MEMBER = 'languages/' + hashlib.sha256(b'Unclassified').hexdigest() + '.wikblb'


def _check_member_owner(blocks, member, digest=None, empty_members=None):
    """Check the native header in the same pass that authenticates the file."""
    language = member.startswith('languages/')
    kind = 1 if language else FEATURE_MEMBER_KINDS.get(member)
    if kind is None:
        raise ValueError('Unexpected member in verified publication: ' + member)
    expected = b'WIKBLB08' + bytes([kind])
    prefix = bytearray()
    language_code_ended = False
    empty_code = False
    heading = hashlib.sha256()
    heading_size = 0
    consumed = 0
    blocks = iter(blocks)

    def finish(at_block_end):
        # A header may end exactly on a decoder boundary. Consume at most one
        # more nonempty block, accounting for it in the caller's running hash.
        if empty_members is not None and at_block_end:
            for tail in blocks:
                if tail:
                    if digest is not None:
                        digest.update(tail)
                    return consumed + len(tail)
            empty_members.add(member)
        return consumed

    for block in blocks:
        if digest is not None:
            digest.update(block)
        start = 0
        offset = consumed
        consumed += len(block)
        if len(prefix) < len(expected):
            start = min(len(block), len(expected) - len(prefix))
            prefix.extend(block[:start])
            if len(prefix) < len(expected):
                continue
            if prefix != expected:
                raise ValueError('Publication member does not match its compiled kind: ' + member)
            if not language:
                return finish(start == len(block))
        # The native storage indexer includes the complete header and both NULs
        # in its 1 MiB metadata limit. The article body need never be retained.
        stop = min(len(block), 1024 * 1024 - offset)
        if not language_code_ended:
            end = block.find(b'\0', start, stop)
            language_code_ended = end >= 0
            empty_code = language_code_ended and offset + end == len(expected)
            start = end + 1 if language_code_ended else stop
        if language_code_ended:
            end = block.find(b'\0', start, stop)
            heading_end = stop if end < 0 else end
            heading.update(memoryview(block)[start:heading_end])
            heading_size += heading_end - start
            if end >= 0:
                if not heading_size or member != 'languages/' + heading.hexdigest() + '.wikblb':
                    raise ValueError('Publication member does not match its compiled language heading: ' + member)
                # The native verifier and Web publication reader reserve the
                # empty code for one literal heading, not an arbitrary label.
                if empty_code and member != _UNCLASSIFIED_MEMBER:
                    raise ValueError('Only the Unclassified publication heading may lack a language code')
                return finish(end + 1 == len(block))
        if consumed >= 1024 * 1024:
            raise ValueError('Publication language header exceeds native Reader limit: ' + member)
    raise ValueError('Incomplete publication member header: ' + member)


def _expected_alias_sources(report):
    rows = report.get('namespaces') if isinstance(report, dict) else None
    if not isinstance(rows, list) or not any(isinstance(r, dict) and 'alias_pages' in r for r in rows):
        return None  # Do not turn a legacy report into a claim of zero aliases.
    kinds = {name.removesuffix('.wikblb').replace('-', '_'):kind for name,kind in FEATURE_MEMBER_KINDS.items()
             if name != 'aliases.wikblb'}
    kinds['language'] = 1
    expected = {}
    for row in rows:
        if not isinstance(row, dict) or type(row.get('alias_pages')) is not int or row['alias_pages'] < 0:
            raise ValueError('Invalid alias coverage counter')
        if row['alias_pages']:
            if type(row.get('id')) is not int or not isinstance(row.get('kind'), str) or row['kind'] not in kinds:
                raise ValueError('Invalid alias coverage owner')
            expected[row['id'],kinds[row['kind']]] = row['alias_pages']
    return expected


def _check_alias_source_blocks(blocks, expected, digest=None):
    """Count the physical DAL1 source routes while streaming the authenticated bytes.

    Only framing and the source owner are examined here. Deep payload verification
    still belongs to the native verifier. Never collect record bodies or keys.
    """
    remaining = expected.copy()
    chunks = iter(blocks)
    buf, pos, size = b'', 0, 0
    def ready():
        nonlocal buf, pos, size
        if buf is None:
            return False
        while pos == len(buf):
            buf = next(chunks, None)
            if buf is None:
                return False
            pos = 0
            size += len(buf)
            if digest is not None:
                digest.update(buf)
        return True

    def consume(n, *, keep=True):
        nonlocal pos
        out = bytearray() if keep else None
        while n:
            if not ready():
                raise ValueError('Truncated alias source coverage record')
            step = min(n, len(buf)-pos)
            if keep:
                out.extend(buf[pos:pos+step])
            pos += step
            n -= step
        return out

    if consume(9) != b'WIKBLB08\x08':
        raise ValueError('Publication member does not match its compiled kind: aliases.wikblb')
    while ready():
        key = consume(2)
        if key[1] != 9 or not 49 <= key[0] <= 55:
            raise ValueError('Invalid alias source coverage key')
        # Skip the nonempty title up to the NUL, including across hash blocks.
        if not ready() or buf[pos] == 0:
            raise ValueError('Empty alias source coverage title')
        while ready():
            end = buf.find(b'\0', pos)
            if end >= 0:
                pos = end+1
                break
            pos = len(buf)
        else:
            raise ValueError('Truncated alias source coverage title')
        length = 0
        for shift in range(0,64,7):
            if not ready():
                raise ValueError('Truncated alias source coverage length')
            byte = buf[pos]
            pos += 1
            if (shift == 63 and byte > 1) or (shift and byte == 0):
                raise ValueError('Invalid alias source coverage length')
            length |= (byte & 127) << shift
            if byte < 128:
                break
        if length < 15:
            raise ValueError('Short alias source coverage envelope')
        header = consume(9)
        owner = (int.from_bytes(header[4:8], 'little'),header[8])
        if header[:4] != b'DAL1' or owner[1] != key[0]-48 or remaining.get(owner,0) <= 0:
            raise ValueError(f'Unexpected alias source coverage for namespace/kind {owner}')
        remaining[owner] -= 1
        consume(length-9, keep=False)
    for owner, count in remaining.items():
        if count:
            raise ValueError(f'Missing alias source coverage for namespace/kind {owner}: {count} records')
    return size


def _hash_blob_blocks(blocks, member=None, alias_sources=None, empty_members=None):
    digest = hashlib.sha256()
    if member == 'aliases.wikblb' and alias_sources is not None:
        size = _check_alias_source_blocks(blocks, alias_sources, digest)
    else:
        blocks = iter(blocks)
        size = _check_member_owner(blocks, member, digest, empty_members) if member else 0
        for block in blocks:
            digest.update(block)
            size += len(block)
    return {'size': size, 'sha256': digest.hexdigest()}


def _hash_raw_publication_member(name, path, alias_sources=None, empty_members=None):
    if name.endswith('.wikblb'):
        with path.open('rb') as source:
            return _hash_blob_blocks(iter(lambda: source.read(1024 * 1024), b''), name, alias_sources, empty_members)['sha256']
    return sha256_file(path)


def _hash_existing_publication_member(name, path, alias_sources=None, empty_members=None):
    if not name.endswith('.wikblb.xz'):
        return sha256_file(path)
    # Authenticate the compressed bytes exactly once. Only alias coverage needs
    # the complete decoded stream; for other members hash the tail unopened.
    digest = hashlib.sha256()
    with path.open('rb') as source:
        if name == 'aliases.wikblb.xz' and alias_sources is not None:
            _check_alias_source_blocks(_verified_xz_blocks(source, None, digest, chunk_size=1024**2), alias_sources)
            return digest.hexdigest()
        blocks = _verified_xz_blocks(source, None, digest)
        try:
            _check_member_owner(blocks, name[:-3], empty_members=empty_members)
        finally:
            blocks.close()
        return hashlib.file_digest(source, lambda: digest).hexdigest()


def seal_verified_publication_inventory(staging, *, fresh_compressed=False):
    """Seal native-verified logical bytes before compression can remove raw twins."""
    files=publication_inventory(staging,allow_raw=True,hash_member=_hash_raw_publication_member)
    if FALLBACK_REPORT_NAME not in files:
        raise ValueError('Initial verified inventory requires a plain fallback report')
    if type(fresh_compressed) is not bool:raise ValueError('Invalid fresh compressed seal mode')
    if not fresh_compressed and any(name.endswith('.wikblb.xz') for name in files):
        raise ValueError('Cannot establish verified inventory from compressed leftovers')
    if not fresh_compressed:
        check_language_members(staging, files)
    if fresh_compressed:
        # Only the fresh merge path calls this, immediately after ordinary deep
        # verification. Resume continues to require the existing sealed inventory.
        if any((staging/name).exists() for name in (VERIFIED_MARKER,VERIFIED_INVENTORY_NAME,'complete.json')):
            raise ValueError('Cannot reseal existing publication as fresh compressed output')
        with (staging/'languages.tsv').open('rb') as source:manifest=source.read(16*1024*1024+1)
        if len(manifest)>16*1024*1024 or hashlib.sha256(manifest).hexdigest()!=files['languages.tsv']['sha256']:
            raise ValueError('Invalid fresh compressed language manifest')
        try:
            headings = language_headings(manifest, published=True)
        except ValueError as error:
            raise ValueError('Invalid fresh compressed language manifest') from error
        expected={'languages/'+hashlib.sha256(heading.encode()).hexdigest()+'.wikblb':1 for heading in headings}
        expected.update({name:kind for name,kind in FEATURE_MEMBER_KINDS.items() if name+'.xz' in files})
        blobs={name for name in files if name.endswith(('.wikblb','.wikblb.xz'))}
        if blobs!={name+'.xz' for name in expected}:
            raise ValueError('Unexpected or missing fresh compressed payload')
        logical={name:record for name,record in files.items() if name not in blobs}
        compressed = {}

        def stamp(path):
            info = path.stat()
            return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)

        for batch in itertools.batched(expected.items(), XZ_LIST_BATCH):
            members = [(artifact_path(staging/(name+'.xz')), kind) for name, kind in batch]
            before = [stamp(path) for path, _ in members]
            sizes = compressed_blob_sizes(members)
            for (name, _), (target, _), identity, size in zip(batch, members, before, sizes, strict=True):
                physical = hashlib.sha256()
                decoded = verified_xz_record(target, size, compressed_digest=physical, member=name)
                if decoded['size'] != size or stamp(target) != identity:
                    raise ValueError('Fresh compressed payload changed while reading: ' + name)
                logical[name] = decoded
                compressed[name + '.xz'] = (identity, physical.hexdigest())

        def final_digest(name, path):
            if name not in compressed:
                return sha256_file(path)
            identity, digest = compressed[name]
            if stamp(path) != identity:
                raise ValueError('Fresh compressed payload changed after decoding: ' + name)
            return digest

        # Re-enumerate after decoding to catch new members and changed reports.
        # The decoder already hashed the physical bytes of each unchanged XZ.
        if publication_inventory(staging,allow_raw=True,hash_member=final_digest)!=files:
            raise ValueError('Fresh compressed publication changed while sealing')
        files=logical
    raw=json.dumps({'version':1,'files':files},sort_keys=True).encode()+b'\n'
    if len(raw)>8*1024*1024:raise ValueError('Verified publication inventory exceeds bound')
    path=artifact_path(staging/VERIFIED_INVENTORY_NAME)
    with path.open('xb') as out:
        out.write(raw);out.flush();os.fsync(out.fileno())
    if fresh_compressed:sync_shard_directory(staging)


def verified_xz_record(path, expected_size, *, compressed_digest=None, member=None, alias_sources=None, empty_members=None):
    if type(expected_size) is not int or expected_size < 0:
        raise ValueError('Invalid verified decoded size')
    with open(path, 'rb') as source:
        return _hash_blob_blocks(_verified_xz_blocks(source, expected_size, compressed_digest), member, alias_sources, empty_members)


def _verified_xz_blocks(source, expected_size, compressed_digest, *, chunk_size=4096):
    """Yield bounded logical bytes from every stream in an open XZ file."""
    invalid = f'Invalid verified compressed payload: {source.name}'
    size = 0
    data = b''
    def read():
        block = source.read(64 * 1024)
        if compressed_digest is not None:
            compressed_digest.update(block)
        return block
    while True:
        decoder = lzma.LZMADecompressor(format=lzma.FORMAT_XZ, memlimit=64 * 1024**2)
        while not decoder.eof:
            if decoder.needs_input and not data:
                data = read()
                if not data:
                    raise ValueError(f'{invalid}; incomplete XZ stream')
            try:
                limit = chunk_size if expected_size is None else min(1024**2, expected_size - size + 1)
                block = decoder.decompress(data, max_length=limit)
            except lzma.LZMAError as exc:
                raise ValueError(f'{invalid}; {exc}') from exc
            data = b''
            size += len(block)
            if expected_size is not None and size > expected_size:
                raise ValueError(f'Verified decoded payload exceeds sealed size: {source.name}')
            yield block
        if not lzma.is_check_supported(decoder.check):
            raise ValueError(f'{invalid}; unsupported XZ integrity check')
        data = decoder.unused_data
        del decoder
        # XZ permits a multiple of four zero bytes between streams or after
        # the final stream. Every other byte must belong to another stream.
        padding = 0
        while True:
            data = data or read()
            if not data or data[0] != 0:
                break
            rest = data.lstrip(b'\0')
            padding += len(data) - len(rest)
            data = rest
        if padding % 4:
            raise ValueError(f'{invalid}; invalid XZ stream padding')
        if not data:
            return


def validate_verified_publication_inventory(staging, verified_compressed=None, *, alias_sources=None, empty_members=None, staging_parts=None):
    expected, checked, _ = _verified_publication_inventories(staging, verified_compressed, allow_raw=True, alias_sources=alias_sources, empty_members=empty_members, staging_parts=staging_parts)
    return expected, checked


def _verified_publication_inventories(staging, verified_compressed, *, allow_raw, alias_sources=None, empty_members=None, staging_parts=None):
    """Return the logical seal, checked XZ members and the physical inventory checked against them."""
    path=artifact_path(staging/VERIFIED_INVENTORY_NAME)
    if not path.is_file() or path.is_symlink():
        raise ValueError('Verified staging lacks its sealed inventory; preserve and rebuild separately')
    before=index_identity(path.stat());saved=read_small_json(path,8*1024*1024)
    if index_identity(path.stat())!=before:raise ValueError('Verified inventory changed while reading')
    if not isinstance(saved,dict) or set(saved)!={'version','files'} or type(saved['version']) is not int or saved['version']!=1 or not isinstance(saved['files'],dict):
        raise ValueError('Invalid verified publication inventory')
    expected=saved['files']
    verified_compressed=verified_compressed or {};checked={}
    def hash_member(name, path):
        # A cached XZ digest can avoid a full decoded rehash, but does not
        # attest to a record after the header. Inspect its prefix in this pass.
        if (empty_members is not None and name in verified_compressed and name.endswith('.wikblb.xz')
                and (name != 'aliases.wikblb.xz' or alias_sources is None) and not (staging/name[:-3]).exists()):
            return _hash_existing_publication_member(name, path, empty_members=empty_members)
        return _hash_raw_publication_member(name, path, alias_sources, empty_members)
    actual=publication_inventory(staging,allow_raw=allow_raw,allow_fallback_pair=True,hash_member=hash_member,staging_parts=staging_parts)
    allowed=set()
    for name,record in expected.items():
        relative=Path(name)
        if (not isinstance(name,str) or relative.is_absolute() or '..' in relative.parts or
                relative.as_posix()!=name or not isinstance(record,dict) or set(record)!={'size','sha256'} or
                type(record['size']) is not int or record['size']<0 or not isinstance(record['sha256'],str) or
                not re.fullmatch('[0-9a-f]{64}',record['sha256']) or name.endswith('.wikblb.xz')):
            raise ValueError('Invalid verified publication member')
        allowed.add(name)
        if name == FALLBACK_REPORT_NAME and FALLBACK_GZIP_NAME in actual:
            allowed.add(FALLBACK_GZIP_NAME)
            if actual[FALLBACK_GZIP_NAME]['size'] >= record['size']:
                raise ValueError('Gzip fallback report is not smaller than the sealed plain report')
            if name in actual and actual[name] != record:
                raise ValueError('Verified plain fallback report changed')
            require_decoded_fallback_report(staging / FALLBACK_GZIP_NAME, record)
            continue
        if not name.endswith('.wikblb'):
            if actual.get(name)!=record:raise ValueError('Verified publication metadata changed: '+name)
            continue
        compressed=name+'.xz';allowed.add(compressed)
        if name not in actual and compressed not in actual:raise ValueError('Missing verified payload: '+name)
        if name in actual and actual[name]!=record:raise ValueError('Verified raw payload changed: '+name)
        if compressed in actual:
            count_compressed = name == 'aliases.wikblb' and name not in actual and alias_sources is not None
            if count_compressed or actual[compressed] != verified_compressed.get(compressed):
                target=artifact_path(staging/compressed);before=index_identity(target.stat())
                decoded=verified_xz_record(target,record['size'],member=name,alias_sources=alias_sources if count_compressed else None,
                    empty_members=empty_members if name not in actual else None)
                if index_identity(target.stat())!=before:raise ValueError('Verified compressed payload changed while reading')
                if decoded!=record:
                    raise ValueError('Verified decoded payload changed: '+name)
            checked[compressed]=actual[compressed]
    if set(actual)-allowed:raise ValueError('Unexpected member in verified staging')
    required={'languages.tsv','page-coverage.json','namespace-coverage.json','fallback-pages.jsonl'}
    if not required.issubset(expected):raise ValueError('Verified inventory misses publication metadata')
    check_language_members(staging, actual)
    for partial in staging_parts or ():
        if partial==FALLBACK_GZIP_NAME+'.part':
            if FALLBACK_REPORT_NAME not in actual:raise ValueError('Unresolved fallback compression partial')
        elif partial.removesuffix('.xz.part') not in expected:
            raise ValueError('Compression partial has no sealed dictionary member: '+partial)
    return expected, checked, actual


def read_namespace_coverage(root):
    try:
        return read_small_json(root / 'namespace-coverage.json', MAX_NAMESPACE_COVERAGE_BYTES)
    except (OSError, ValueError) as error:
        raise ValueError('Missing or invalid namespace coverage') from error


def validate_namespace_coverage(root, expected_rows, namespace_snapshot=None, fallback_counts=None, site_info_snapshot=None):
    if type(expected_rows) is not int or expected_rows<0:raise ValueError('Missing expected namespace row count')
    return validate_namespace_coverage_record(read_namespace_coverage(root), expected_rows, namespace_snapshot, fallback_counts, site_info_snapshot)


def verify_publication_dispositions(root, fallback_path, identity, pages, namespace_snapshot, site_info_snapshot, *, report=None):
    # Both the reviewed page list and per-namespace fallback totals must be
    # compared against one bounded read of the same namespace report.
    if report is None:
        report = read_namespace_coverage(root)
    excluded = nonlexical.check_coverage(root, identity, coverage=report)
    counts, reasons = {}, {}
    fallback_pages = validate_fallback_report(fallback_path, counts, reasons, excluded=excluded)
    totals = validate_namespace_coverage_record(report, pages, namespace_snapshot, counts, site_info_snapshot)
    return fallback_pages, reasons, totals


# The Writer loads a bounded UTF-8 registry. Derive the report digest and
# effective routes from the same bytes, including namespaces with no pages.
NamespaceRoutes = namedtuple('NamespaceRoutes','wiki date language sha256 routes prefix_ids case_by_id')
_NAMESPACE_KINDS = {'main':'language','compile_only':None,'supplemental':'supplemental',
                    'rhymes':'rhymes','thesaurus':'thesaurus','citations':'citations',
                    'sign_gloss':'sign_gloss','reconstruction':'reconstruction'}


def read_namespace_routes(path):
    limit = 1024 * 1024
    with Path(path).open('rb') as stream:
        raw = stream.read(limit + 1)
    if len(raw) > limit:
        raise ValueError('Oversized namespace registry')
    lines = iter(raw.decode('utf-8').removesuffix('\n').split('\n'))
    header = _namespace_header(lines)
    routes = {}
    prefix_ids = {}
    case_by_id = {}
    previous = -(1 << 31) - 1
    for line in lines:
        columns = line.split('\t')
        if len(columns) < 10 or not re.fullmatch(r'[+-]?[0-9]+(?:_[0-9]+)*', columns[0]):
            raise ValueError('Invalid namespace registry row')
        ns = int(columns[0])
        name, canonical = columns[1:3]
        case = columns[3]
        role = columns[8]
        if (case not in ('first-letter', 'case-sensitive') or not previous < ns < 1 << 31 or role not in _NAMESPACE_KINDS or (ns == 0) != (role == 'main')
                or (ns == 0) != (name == '') or (ns == 0) != (canonical == '')):
            raise ValueError('Invalid namespace registry routing')
        for spelling in (name, canonical, *columns[10:]):
            if spelling and prefix_ids.setdefault(spelling.encode(), ns) != ns:
                raise ValueError('Conflicting exact namespace registry spelling')
        case_by_id[ns] = case
        routes[ns] = (name, _NAMESPACE_KINDS[role])
        previous = ns
    if not {0,10,14} <= routes.keys():
        raise ValueError('Missing required namespace registry routes')
    return NamespaceRoutes(*header, hashlib.sha256(raw).hexdigest(), routes, prefix_ids, case_by_id)


def read_pinned_namespace_routes(path, sha256, edition, date):
    registry = read_namespace_routes(path)
    if (registry.sha256, registry.wiki, registry.date) != (sha256, edition, date):
        raise ValueError('Namespace registry differs from selected digest, edition or date')
    return registry


def validate_namespace_coverage_record(report, expected_rows, namespace_snapshot=None, fallback_counts=None, site_info_snapshot=None):
    authority = None if namespace_snapshot is None else read_namespace_routes(namespace_snapshot)
    return validate_namespace_coverage_routes(report, expected_rows, authority, fallback_counts, site_info_snapshot)


def validate_namespace_coverage_routes(report, expected_rows, authority, fallback_counts, site_info_snapshot):
    if not isinstance(report,dict) or report.get('version') not in (1,2) or not isinstance(report.get('namespaces'),list):raise ValueError('Invalid namespace coverage')
    expected_routes = None
    if authority is not None:
        if report.get('registry_sha256') != authority.sha256:
            raise ValueError('Namespace coverage registry mismatch')
        expected_routes = authority.routes
    totals = namespace_totals(report, expected_rows, expected_routes=expected_routes, fallback_counts=fallback_counts)
    if totals.get('site_metadata_rows', 0):
        if site_info_snapshot is None:raise ValueError('Site metadata coverage requires pinned site info')
        site=read_small_json(Path(site_info_snapshot),1024*1024)
        general=site.get('query',{}).get('general',{})
        if (site.get('schema')!='wikidict.site-info.v2' or
                not isinstance(general.get('mainpage'),str) or not general['mainpage'] or
                general.get('wikiid')!=site.get('wiki') or
                site.get('namespace_registry_sha256')!=report.get('registry_sha256') or
                sha256_file(Path(site_info_snapshot))!=report.get('site_info_sha256')):
            raise ValueError('Site metadata coverage authority differs')
    elif report.get('site_info_sha256') is not None:raise ValueError('Unused site metadata authority')
    return totals


def _compress_verified_publication(staging, pending, sealed, checked_compressed, workers):
    """Compress only after the caller has authenticated the raw logical seal."""
    fresh_compressed = {}
    def verify_fresh(blob, part):
        # Compare the strict decoded bytes to the authenticated raw seal,
        # then bind that result to the exact compressed bytes across rename.
        name = blob.relative_to(staging).as_posix()
        part = artifact_path(part)
        before = index_identity(part.stat())
        digest = hashlib.sha256()
        decoded = verified_xz_record(part, sealed[name]['size'], compressed_digest=digest)
        if index_identity(part.stat()) != before:
            raise ValueError('Fresh compressed payload changed while reading: '+name)
        if decoded != sealed[name]:
            raise ValueError('Verified decoded payload changed: '+name)
        fresh_compressed[name+'.xz'] = {'size': before['size'], 'sha256': digest.hexdigest()}
    # Shared raw inodes retain the ordinary round-trip path: retiring one
    # selected hardlink legitimately changes the other link's ctime.
    if all(blob.stat().st_nlink == 1 for blob in pending):
        compress_many(pending, 1024*1024, workers, verify=verify_fresh)
        checked_compressed.update(fresh_compressed)
    else:
        compress_many(pending, 1024*1024, workers)


def _publish_verified_staging(staging, target, edition, date, compression_workers=None, interwiki_sha=None, auxiliary_hashes=None, build_identity=None, namespace_snapshot=None, site_info_snapshot=None, _staged_input_guard=None):
    marker = staging / VERIFIED_MARKER
    if not marker.is_file():
        raise ValueError(f'Unverified staging directory: {staging}')
    if marker.read_text() != verified_content(build_identity):
        require_current_staging_version(staging, None)
    if build_identity is not None:
        require_build_identity(read_build_envelope(staging/BUILD_IDENTITY_NAME) if (staging/BUILD_IDENTITY_NAME).is_file() else None,build_identity)
        require_build_source(build_identity)
    recorded=read_snapshot_sha(staging/INTERWIKI_SHA_NAME) if (staging/INTERWIKI_SHA_NAME).is_file() else None
    if recorded!=interwiki_sha:
        raise ValueError('Verified staging uses a different interwiki map snapshot')
    auxiliary_record=read_small_json(staging/AUXILIARY_SHA_NAME) if (staging/AUXILIARY_SHA_NAME).is_file() else {}
    if auxiliary_record!=(auxiliary_hashes or {}):
        raise ValueError('Verified staging uses different auxiliary snapshots')
    recorded_now=read_small_json(staging/NOW_UNIX_NAME) if (staging/NOW_UNIX_NAME).is_file() else None
    validate_now_unix(recorded_now)
    coverage=validate_page_coverage(staging,require_total=True)
    verify_index_text_ranges(coverage,dict(edition=edition,date=date,build_inputs=build_identity))
    fallback_raw = staging / FALLBACK_REPORT_NAME
    fallback_gzip = staging / FALLBACK_GZIP_NAME
    namespace_report = read_namespace_coverage(staging)
    alias_sources = _expected_alias_sources(namespace_report)
    empty_members = set()
    staging_parts = {}
    def checked_inventory():
        return validate_verified_publication_inventory(staging, alias_sources=alias_sources,
            empty_members=empty_members, staging_parts=staging_parts)
    # On gzip-only resume, authenticate and bound decoded bytes before reading
    # report records. Plain staging keeps the original validation order.
    fallback_path = fallback_gzip if not fallback_raw.exists() and fallback_gzip.is_file() else fallback_raw
    authenticated = checked_inventory() if fallback_path == fallback_gzip else None
    fallback_pages, fallback_reasons, namespace_totals = verify_publication_dispositions(
        staging, fallback_path, build_identity, coverage['pages_seen'], namespace_snapshot, site_info_snapshot, report=namespace_report)
    if namespace_snapshot is not None and namespace_totals['fallback_pages']!=fallback_pages:raise ValueError('Namespace fallback totals differ from fallback report')
    sealed,checked_compressed=authenticated if authenticated is not None else checked_inventory()
    require_completed_page_members(namespace_totals, sealed, namespace_report['namespaces'], empty_members=empty_members)
    if _staged_input_guard is not None:_staged_input_guard()
    # Only a fully verified raw or compressed twin makes a partial expendable.
    # Do not discard the sole recoverable bytes when an interrupted seal fails.
    for name,stamp in staging_parts.items():
        part=staging/name
        if index_identity(part.lstat())!=stamp:raise ValueError('Staging partial changed: '+name)
        unlink_artifact(part)
    if build_identity is not None:
        # Only authenticated merged bytes may replace the owned shard recovery copies.
        # Retire them before XZ, including a resume after earlier cleanup failed.
        cleanup_shard_workspace(target.with_name(date+'.shards'))
    raw = sorted(staging.rglob('*.wikblb'))
    logical = {name + '.xz' for name in sealed if name.endswith('.wikblb')}
    pending = []
    resumed = []
    for blob in raw:
        compressed_path = Path(str(blob) + '.xz')
        if compressed_path.exists():
            verify_round_trip(blob, compressed_path)
            fd = os.open(compressed_path, os.O_RDONLY | os.O_NOFOLLOW)
            try: os.fsync(fd)
            finally: os.close(fd)
            resumed.append(blob)
        else:
            pending.append(blob)
    # An interrupted encoder may have renamed the XZ before its directory synced.
    for directory in {blob.parent for blob in resumed}:
        sync_shard_directory(directory)
    for blob in resumed:
        unlink_artifact(blob)
    if pending:
        workers = compression_workers or default_build_threads()
        _compress_verified_publication(staging, pending, sealed, checked_compressed, workers)
    # Record the same physical bytes whose decoded contents passed the logical seal.
    _, compressed, inventory = _verified_publication_inventories(staging, checked_compressed, allow_raw=False)
    if compressed.keys() != logical:
        raise ValueError(f'Incomplete compressed publication: {staging}')
    fallback_decoded = sealed[FALLBACK_REPORT_NAME]
    if FALLBACK_GZIP_NAME not in inventory and fallback_decoded['size'] >= FALLBACK_GZIP_MIN_BYTES:
        gzip_member = compress_publication_fallback(staging, fallback_decoded)
        if gzip_member is not None: inventory[FALLBACK_GZIP_NAME] = gzip_member
    fallback_name = FALLBACK_REPORT_NAME
    if FALLBACK_GZIP_NAME in inventory:
        fallback_name = FALLBACK_GZIP_NAME
        if FALLBACK_REPORT_NAME in inventory:
            fd = os.open(fallback_gzip, os.O_RDONLY | os.O_NOFOLLOW)
            try: os.fsync(fd)
            finally: os.close(fd)
            # On resume the archive rename may not have reached the directory
            # yet. Make it durable before retiring the plain recovery copy.
            sync_shard_directory(staging)
            unlink_artifact(fallback_raw)
            sync_shard_directory(staging)
            del inventory[FALLBACK_REPORT_NAME]
    metadata = {'edition':edition,'date':date,
        **publication_dump_transport(build_identity),
        'status':'built' if compressed else 'empty', 'fallback_pages':fallback_pages,
        'fallback_reason_counts':fallback_reasons,
        'fallback_report':fallback_name, 'compression':'xz -0; 1 MiB blocks','blobs':len(compressed),
        'input_pages':coverage['pages_seen'],'page_coverage_report':'page-coverage.json',
        'namespace_coverage_report':'namespace-coverage.json','namespace_coverage_totals':namespace_totals,
        'publication_files':inventory}
    if fallback_name == FALLBACK_GZIP_NAME: metadata['fallback_report_decoded'] = fallback_decoded
    if build_identity is not None:metadata['build_inputs']=publication_build_identity(staging, build_identity)
    if recorded_now is not None: metadata['now_unix']=recorded_now
    if interwiki_sha is not None: metadata['interwiki_map_sha256']=interwiki_sha
    if auxiliary_hashes: metadata['auxiliary_snapshot_sha256']=auxiliary_hashes
    if _staged_input_guard is not None:_staged_input_guard()
    (staging / 'complete.json').write_text(json.dumps(metadata)+'\n')
    os.rename(staging, target)
    unlink_artifact(target/VERIFIED_MARKER)
    unlink_artifact(target/VERIFIED_INVENTORY_NAME)
    print(f'Published: {target}', flush=True)
    return len(compressed),fallback_pages


def publish_verified_staging(staging, target, edition, date, compression_workers=None, interwiki_sha=None, auxiliary_hashes=None, build_identity=None, namespace_snapshot=None, site_info_snapshot=None, _staged_input_guard=None):
    with build_phase(edition,date,'publish') as result:
        blobs,fallback_pages=_publish_verified_staging(staging,target,edition,date,compression_workers,interwiki_sha,auxiliary_hashes,build_identity,namespace_snapshot,site_info_snapshot,**({'_staged_input_guard':_staged_input_guard} if _staged_input_guard is not None else {}))
        result.update(blobs=blobs,fallback_pages=fallback_pages)

def build_locked(items, downloads, output, zig, compression_workers=None, expansion_workers=None, interwiki_snapshot=None, auxiliary_snapshots=None, expansion_timeout_ms=None, now_unix=None, raw_shard_root=None, compress_shards=False, extraction_cache_root=None, reviewed_nonlexical_review=None, llvm_workers=None, staged_input_root=None, presentation_audit_pages=None, retained_roles=None, continue_failed_shards=False, shard_pages=None, _indexed_originals=None):
    require_reviewed_archive_compatibility(reviewed_nonlexical_review,staged_input_root)
    selected_shard_pages(shard_pages)
    if retained_roles is not None and not isinstance(retained_roles,RetainedNativeToolRoles):
        raise ValueError('Invalid retained native input guards')
    validate_presentation_audit_pages(presentation_audit_pages, continue_failed_shards)
    with borrowed_staged_input(items,staged_input_root,output,raw_shard_root,extraction_cache_root,downloads=downloads) as (borrowed,check):
        def input_guard():
            if check is not None:check()
            if retained_roles is not None:
                if retained_runtime_scope(retained_roles) is not None:
                    retained_roles.require_unchanged()
                else:
                    retained_roles.require_inputs_unchanged()
        try:
            return _build_locked(items,downloads,output,zig,compression_workers,expansion_workers,
            interwiki_snapshot,auxiliary_snapshots,expansion_timeout_ms,now_unix,raw_shard_root,
            compress_shards,extraction_cache_root,reviewed_nonlexical_review,llvm_workers,borrowed,input_guard,
            _indexed_originals=_indexed_originals,
            **({'presentation_audit_pages':presentation_audit_pages} if presentation_audit_pages is not None else {}), **({'continue_failed_shards':True} if continue_failed_shards else {}), **({'retained_roles':retained_roles} if retained_roles is not None else {}), **shard_page_options(shard_pages))

        finally:
            input_guard()


def _build_locked(items, downloads, output, zig, compression_workers=None, expansion_workers=None, interwiki_snapshot=None, auxiliary_snapshots=None, expansion_timeout_ms=None, now_unix=None, raw_shard_root=None, compress_shards=False, extraction_cache_root=None, reviewed_nonlexical_review=None, llvm_workers=None, staged_input_root=None, _staged_input_guard=None, presentation_audit_pages=None, retained_roles=None, continue_failed_shards=False, shard_pages=None, _indexed_originals=None):
    interval=selected_shard_pages(shard_pages)
    if retained_roles is not None and (not compress_shards or not isinstance(retained_roles, RetainedNativeToolRoles)):
        raise ValueError('Retained roles require ordinary compressed sharded execution')
    if (retained_roles is not None and (getattr(_PREPARED_SOURCE,'request',None) is not None
            or getattr(_PREPARED_SOURCE,'value',None) is not None)
            and retained_roles.initial_sealed_generation is None and retained_roles.closed_whole_execution is None):
        raise ValueError('Prepared retained custody requires explicit closed execution selection')
    validate_presentation_audit_pages(presentation_audit_pages, continue_failed_shards)
    validate_llvm_workers(llvm_workers)
    validate_now_unix(now_unix)
    if extraction_cache_root is not None:
        if is_fresh_archive(original_archive_record(staged_input_root)):
            raise ValueError('Fresh original archive input does not support an explicit extraction cache')
        require_existing_extraction_cache(extraction_cache_root)
    for item in items:validate_item(item)
    timeout_args=expansion_deadline_args(expansion_timeout_ms)
    phase_edition,phase_date=phase_identity(items)
    with build_phase(phase_edition,phase_date,'auxiliary_preflight'):
        auxiliary_snapshots=dict(auxiliary_snapshots or {})
        require_figure_inputs(auxiliary_snapshots)
        registry=Path(auxiliary_snapshots.get('language-registry',downloads/phase_edition/phase_date/'language-registry.tsv'))
        namespace=Path(auxiliary_snapshots.get('namespace-registry',downloads/phase_edition/phase_date/'namespace-registry.tsv'))
        if not registry.is_file():raise ValueError('Missing pinned language registry')
        if not namespace.is_file():raise ValueError('Missing namespace registry')
        auxiliary_snapshots.update({'language-registry':registry,'namespace-registry':namespace})
        # Fail early for missing inputs. build_input_identity validates their
        # contents together after download and compiler verification.
        preflight_selected_auxiliary_inputs(auxiliary_snapshots)
    xml=current_xml_inputs(items)
    archive_names={item['name'] for item in xml}
    archive=original_archive_record(staged_input_root)
    archive_source=Path(archive['source_directory']) if archive is not None else None
    with build_phase(phase_edition,phase_date,'verify_downloads',files=len(items)) as result:
        verified_bytes=0
        for item in items:
            validate_item(item)
            source = (archive_source/item['name'] if archive_source is not None and item['name'] in archive_names
                      else downloads / item['wiki'] / item['date'] / item['name'])
            verify_original_download(source,item,_indexed_originals or {})
            verified_bytes+=item['size']
        result['verified_bytes']=verified_bytes
        if _staged_input_guard is not None:_staged_input_guard()
    if not xml:
        raise ValueError('No full-namespace current XML in snapshot')
    edition,date=items[0]['wiki'],items[0]['date']
    with build_phase(phase_edition,phase_date,'input_identity'):
        if interwiki_snapshot is not None:
            interwiki_snapshot=Path(interwiki_snapshot).resolve(strict=True)
            if not interwiki_snapshot.is_file(): raise ValueError('Interwiki map snapshot is not a file')
            interwiki_sha=sha256_file(interwiki_snapshot)
            validate_interwiki_provenance(interwiki_snapshot,edition,interwiki_sha)
        else:
            interwiki_sha=None
        reviewed = nonlexical.load_review(reviewed_nonlexical_review,items,namespace)
        build_identity=build_input_identity(items,zig,None,interwiki_sha,expansion_timeout_ms,auxiliary_snapshots,downloads,reviewed,validate_auxiliary=True, **({'native_roles':retained_roles} if retained_roles is not None else {}), **shard_page_options(shard_pages))
        if archive is not None:
            build_identity['original_archive_input']=dict(marker=prepared_metadata_ref(staged_input_root/'.complete.json'),selection=archive)
        generation=getattr(_PREPARED_SOURCE,'value',None)
        if generation is not None:generation.require_identity(build_identity)
        auxiliary_hashes=build_identity['auxiliary_snapshot_sha256']
    target = output / edition / date
    repack_order=None;repack_checked=None
    if staged_input_root is None and not (target/'complete.json').is_file():
        workspace=target.with_name(date+'.shards')
        clean_new=(retained_roles is None and reviewed_nonlexical_review is None
                   and getattr(_PREPARED_SOURCE,'request',None) is None and getattr(_PREPARED_SOURCE,'value',None) is None
                   and not any(os.path.lexists(path) for path in (target,target.with_name(date+'.building'),workspace)))
        repack_order,repack_checked=normal_repack_selection(items,workspace,clean_new=clean_new)
    initial_generation = getattr(retained_roles, 'initial_sealed_generation', None) if retained_roles is not None else None
    initial_workspace = initial_sealed_generation(initial_generation, retained_roles)[3] if initial_generation is not None else None
    closed_whole=getattr(retained_roles,'closed_whole_execution',None) if retained_roles is not None else None
    if closed_whole is not None:initial_workspace=retained_roles._closed_native_context[0].parent.parent
    if initial_workspace is not None:
        if not (target.with_name(date+'.shards')/'state.json').exists() and any(os.path.lexists(p) for p in (target, target.with_name(date + '.building'))):
            raise ValueError('Initial sealed adoption refuses existing ordinary output')
        for published in (target, target.with_name(date + '.building')):
            if published.is_relative_to(initial_workspace) or initial_workspace.is_relative_to(published):
                raise ValueError('Initial sealed workspace overlaps ordinary output')
    if retained_roles is not None and retained_roles.sealed_expander_recovery is not None:
        recovery=prepared_metadata(retained_roles.sealed_expander_recovery)
        recovery_workspace=target.with_name(date+'.shards')
        if not sealed_recovery_adopted(recovery_workspace,recovery,build_identity):
            for existing_output in (target,target.with_name(date+'.building')):
                if os.path.lexists(existing_output):
                    raise ValueError('Sealed recovery refuses existing partial or published output')
    writer_transition = getattr(retained_roles, 'writer_figure_transition', None) if retained_roles is not None else None
    if writer_transition is not None and os.path.lexists(target):
        raise ValueError('Writer Figure transition refuses existing publication')
    if (target / 'complete.json').exists():
        try:
            metadata=read_small_json(target/'complete.json',8*1024*1024)
        except (OSError,json.JSONDecodeError):
            metadata={}
        if not isinstance(metadata,dict): metadata={}
        stored_manifest = metadata
        metadata=restore_publication_metadata(target,metadata)
        require_current_staging_version(target,metadata.get('dump_staging_version'),metadata)
        if metadata.get('edition')!=edition or metadata.get('date')!=date:
            raise ValueError('Existing output identifies a different edition or date')
        recorded_files = metadata.get('publication_files')
        if not isinstance(recorded_files, dict):
            raise ValueError('Existing output publication inventory is missing or changed')
        verify_publication_build_time(target, metadata, recorded_files)
        verify_publication_routing_inputs(target, metadata, recorded_files)
        if now_unix is not None and metadata.get('now_unix')!=now_unix:
            raise ValueError('Existing output uses a different or unrecorded build time; choose a new output directory')
        if metadata.get('interwiki_map_sha256')!=interwiki_sha:
            raise ValueError('Existing output uses a different interwiki map snapshot; choose a new output directory')
        if metadata.get('auxiliary_snapshot_sha256',{})!=auxiliary_hashes:
            raise ValueError('Existing output uses different auxiliary snapshots; choose a new output directory')
        nonlexical.bind_identity(target,build_identity,reviewed)
        require_build_identity(metadata.get('build_inputs'),build_identity)
        coverage=validate_page_coverage(target,require_total=True)
        verify_index_text_ranges(coverage,metadata)
        if type(metadata.get('input_pages')) is not int or metadata['input_pages']!=coverage['pages_seen']:
            raise ValueError('Existing output page total differs from coverage')
        fallback_name,fallback_decoded=published_fallback_report(metadata)
        if fallback_decoded is not None:
            require_decoded_fallback_report(target/fallback_name, fallback_decoded)
        namespace_report = read_namespace_coverage(target)
        fallback_pages, fallback_reasons, namespace_totals = verify_publication_dispositions(
            target, target/fallback_name, build_identity, metadata['input_pages'], namespace, auxiliary_snapshots.get('site-info'), report=namespace_report)
        if (type(metadata.get('fallback_pages')) is not int or metadata['fallback_pages']!=fallback_pages or
                namespace_totals['fallback_pages']!=fallback_pages or
                metadata.get('namespace_coverage_totals')!=namespace_totals):
            raise ValueError('Existing output namespace or fallback totals differ from reports')
        if 'fallback_reason_counts' in metadata:
            recorded_reasons = metadata['fallback_reason_counts']
            if (not isinstance(recorded_reasons, dict) or
                    any(not isinstance(reason, str) or not reason or type(count) is not int or count <= 0
                        for reason, count in recorded_reasons.items()) or
                    recorded_reasons != fallback_reasons):
                raise ValueError('Existing output fallback reason counts differ from report')
        for field,name in (('page_coverage_report','page-coverage.json'),
                           ('namespace_coverage_report','namespace-coverage.json')):
            if metadata.get(field)!=name:raise ValueError('Existing output identifies a different coverage report')
        alias_sources = _expected_alias_sources(namespace_report)
        empty_members = set()
        inventory=publication_inventory(target,hash_member=lambda name,path:_hash_existing_publication_member(name,path,alias_sources,empty_members), existing_manifest=stored_manifest)
        if (any(not isinstance(value,dict) or type(value.get('size')) is not int for value in recorded_files.values())
                or recorded_files!=inventory):
            raise ValueError('Existing output publication inventory is missing or changed')
        check_language_members(target, inventory)
        require_completed_page_members(namespace_totals, inventory, namespace_report['namespaces'], empty_members=empty_members)
        blobs=sum(name.endswith('.wikblb.xz') for name in inventory)
        if (type(metadata.get('blobs')) is not int or metadata['blobs']!=blobs or
                metadata.get('status')!=('built' if blobs else 'empty')):
            raise ValueError('Existing output blob inventory differs from completion metadata')
        workspace=target.with_name(date+'.shards')
        if workspace.exists():
            cleanup_shard_workspace(workspace)
        unlink_artifact(target/VERIFIED_MARKER, missing_ok=True)
        unlink_artifact(target/VERIFIED_INVENTORY_NAME, missing_ok=True)
        print(f'Already built: {target}', flush=True)
        return 'existing_output'
    target.parent.mkdir(parents=True, exist_ok=True)
    staging = target.with_name(date + '.building')
    if staging.exists() and writer_transition is None:
        if not staging.is_dir() or staging.is_symlink():
            raise ValueError(f'Unsafe incomplete build path: {staging}')
        if (staging / VERIFIED_MARKER).is_file():
            nonlexical.bind_identity(staging,build_identity,reviewed)
            recorded_now=read_small_json(staging/NOW_UNIX_NAME) if (staging/NOW_UNIX_NAME).is_file() else None
            if now_unix is not None and recorded_now!=now_unix:
                raise ValueError('Verified staging uses a different or unrecorded build time')
            print(f'Resuming verified publication: {staging}', flush=True)
            publish_verified_staging(staging, target, edition, date, compression_workers, interwiki_sha, auxiliary_hashes, build_identity=build_identity, namespace_snapshot=namespace, site_info_snapshot=auxiliary_snapshots.get('site-info'), **({'_staged_input_guard':_staged_input_guard} if _staged_input_guard is not None else {}))
            return 'resumed_publication'
        print(f'Retrying incomplete build: {staging}', flush=True)
        remove_artifact_tree(staging)
    workers = min(compression_workers or default_build_threads(),MAX_PIPELINE_WORKERS)
    llvm_explicit=llvm_workers is not None
    llvm_workers=workers if llvm_workers is None else llvm_workers
    provider_update={}
    with build_phase(phase_edition,phase_date,'workspace_setup'):
        workspace=target.with_name(date+'.shards')
        expected=shard_state(items,registry,interwiki_snapshot=interwiki_snapshot,auxiliary_snapshots=auxiliary_snapshots,reviewed_nonlexical=reviewed,**({'build_identity':build_identity} if 'retained_runtime_source' in build_identity else {}), **shard_page_options(shard_pages))
        if archive is not None:expected['original_archive_input']=build_identity['original_archive_input']
        elif repack_order is not None:expected['stage_part_order']=repack_order
        raw_shards_path=(Path(raw_shard_root).absolute()/edition/(date+'.raw-shards')) if raw_shard_root is not None else None
        update_args={}
        if (getattr(_PREPARED_SOURCE,'value',None) is None and getattr(_PREPARED_SOURCE,'request',None) is None
                and WIKIBASE_PROVIDER_ROLES <= set(auxiliary_hashes)):
            update_dump=(selected_staged_dump(staged_input_root) if staged_input_root is not None else workspace/'input/pages.xml.zst')
            update_args=dict(provider_update=provider_update,build_identity=build_identity,dump=update_dump)
        if retained_roles is not None and retained_roles.sealed_expander_recovery is not None:
            update_args.update(sealed_recovery=retained_roles.sealed_expander_recovery, native_roles=retained_roles,
                               build_identity=build_identity, dump=(selected_staged_dump(staged_input_root) if staged_input_root is not None else workspace/'input/pages.xml.zst'))
        if writer_transition is not None:
            update_args=dict(writer_figure_transition=writer_transition, native_roles=retained_roles,
                             build_identity=build_identity, dump=(selected_staged_dump(staged_input_root) if staged_input_root is not None else workspace/'input/pages.xml.zst'))
        if initial_generation is not None or closed_whole is not None:
            update_args=dict(native_roles=retained_roles,auxiliary_snapshots=auxiliary_snapshots,
                             build_identity=build_identity,dump=(selected_staged_dump(staged_input_root) if staged_input_root is not None else workspace/'input/pages.xml.zst'))
            update_args['closed_whole_execution' if closed_whole is not None else 'initial_generation']=closed_whole if closed_whole is not None else initial_generation
        now_unix=prepare_shard_workspace(workspace,expected,now_unix,**({'raw_shards_path':raw_shards_path} if raw_shards_path is not None else {}),**update_args)
        if reviewed is not None:nonlexical.pin_review(reviewed,workspace/'reviewed-nonlexical-source.json')
    dump=selected_staged_dump(staged_input_root) if staged_input_root is not None else cached_shard_dump(xml,downloads,workspace,workers,
        **({'part_order':repack_order}if repack_order is not None else {}),
        **({'_validated':repack_checked}if repack_checked is not None else {}))
    source_metadata=read_small_json((staged_input_root if staged_input_root is not None else workspace/'input')/'.complete.json')
    if not isinstance(source_metadata,dict) or type(source_metadata.get('source_pages')) is not int or source_metadata['source_pages']<0:
        raise ValueError('Staged dump lacks a verified source page count')
    source_pages=source_metadata['source_pages']
    with build_phase(phase_edition,phase_date,'snapshot_staging') as snapshot_outcome:
        pinned=copy_verified_snapshot(interwiki_snapshot,workspace/'interwiki-map.tsv',interwiki_sha) if interwiki_snapshot else None
        if writer_transition is None and closed_whole is None:
            aux_pinned=pinned_auxiliary_snapshots(auxiliary_snapshots,auxiliary_hashes,workspace,
                build_identity.get('auxiliary_capture_sha256',{}),build_identity.get('auxiliary_capture_artifact_sha256',{}),
                phase_outcome=snapshot_outcome,
                **({'borrower':retained_roles,'owned_roots':(output,raw_shard_root,extraction_cache_root)} if retained_roles is not None else {}))
            if retained_roles is not None:snapshot_outcome.update(retained_roles.last_capture_borrow)
        else:
            aux_pinned={}
            staged_providers={}
            for figure in (False,True):
                selected={name:path for name,path in auxiliary_snapshots.items() if (name in WRITER_FIGURE_ROLES)==figure}
                subset=lambda field:{name:value for name,value in build_identity.get(field,{}).items() if name in selected}
                outcome={}
                destination=workspace/'writer-observations' if figure else workspace
                aux_pinned.update(pinned_auxiliary_snapshots(selected,{name:auxiliary_hashes[name] for name in selected},destination,
                    subset('auxiliary_capture_sha256'),subset('auxiliary_capture_artifact_sha256'),
                    borrower=retained_roles,owned_roots=(output,raw_shard_root,extraction_cache_root),phase_outcome=outcome))
                staged_providers.update(retained_roles.staged_provider_inputs)
                outcome.update(retained_roles.last_capture_borrow)
                snapshot_outcome['writer_observations' if figure else 'worker_snapshots']=outcome
            retained_roles.staged_provider_inputs=staged_providers
    from prepare_wikibase_page_links import prepare_from_dumps
    with build_phase(edition,date,'wikibase_page_links') as result:
        page_links_snapshot=prepare_from_dumps(items,downloads,namespace,workspace,aux_pinned.get('wikibase-page-links'))
        page_links_sha=sha256_file(page_links_snapshot) if page_links_snapshot is not None else None
        result.update(provider_installed=page_links_snapshot is not None,sha256=page_links_sha)
    from prepare_page_redirects import prepare_from_dumps as prepare_redirects
    with build_phase(edition,date,'page_redirects') as result:
        page_redirects_snapshot=prepare_redirects(items,downloads,workspace,build_identity.get('derived_page_redirects'))
        page_redirects_sha=sha256_file(page_redirects_snapshot) if page_redirects_snapshot is not None else None
        result.update(provider_installed=page_redirects_snapshot is not None,sha256=page_redirects_sha)
    # XML compression ratio does not bound the writer's whole-bucket sort.
    # Reuse the verified repack for either path, retaining it after failures.
    if (source_pages>interval or reviewed is not None or presentation_audit_pages is not None
            or 'figure-shard-observations' in (auxiliary_snapshots or {})
            or retained_roles is not None or getattr(_PREPARED_SOURCE,'request',None) is not None):
        print(f'Sharding {edition}: {source_pages:,} verified source pages in {interval:,}-page chunks',flush=True)
        build_sharded(dump,staging,workspace,registry,zig,workers,items,now_unix,expansion_workers,pinned,interwiki_sha,aux_pinned,auxiliary_hashes, build_identity=build_identity, **({'page_links_snapshot':page_links_snapshot} if page_links_snapshot is not None else {}), **({'page_redirects_snapshot':page_redirects_snapshot} if page_redirects_snapshot is not None else {}), **({'expansion_timeout_ms':expansion_timeout_ms} if expansion_timeout_ms is not None else {}), **({'raw_shards_path':raw_shards_path} if raw_shards_path is not None else {}), **({'compress_shards':True} if compress_shards else {}), **({'extraction_cache_root':extraction_cache_root} if extraction_cache_root is not None else {}), reviewed_nonlexical=reviewed, **({'llvm_workers':llvm_workers} if llvm_explicit else {}), **({'staged_input_root':staged_input_root} if staged_input_root is not None else {}), **({'_staged_input_guard':_staged_input_guard} if _staged_input_guard is not None else {}), **({'presentation_audit_pages':presentation_audit_pages} if presentation_audit_pages is not None else {}), **({'continue_failed_shards':True} if continue_failed_shards else {}), **({'retained_roles':retained_roles} if retained_roles is not None else {}),**({'provider_update':provider_update} if provider_update else {}), **shard_page_options(shard_pages))
    else:
        if getattr(_PREPARED_SOURCE,'value',None) is not None:
            raise ValueError('Nonsharded builds cannot consume a released native source lease')
        extraction_cache=None if is_fresh_archive(original_archive_record(staged_input_root)) else edition_extraction_cache(workspace, extraction_cache_root)
        census = reviewed_xml_member(dict(edition=edition,date=date,build_inputs=build_identity))
        timed_run([zig,'build','-j1','-Doptimize=fast','--summary','all','build-dictionary','--',str(dump),str(staging),*original_archive_args(archive),
                     *(['--keep-coverage-index'] if census is not None else []),
                     *(['--interwiki-map-snapshot',str(pinned)] if pinned else []),
                     *pipeline_snapshot_args(registry,aux_pinned,page_links_snapshot,page_redirects_snapshot),
                     '--llvm-workers',str(llvm_workers),'--parse-workers',str(min(workers,64)),
                     '--page-workers',str(expansion_workers if expansion_workers is not None else min(workers,16)),'--now-unix',str(now_unix),*timeout_args,
                     *extraction_cache_args(extraction_cache,source_metadata)],edition,date,'dictionary_build')
        with build_phase(edition,date,'page_coverage'):
            coverage=direct_page_coverage(staging,source_pages,census,dump,archive)
            coverage['expected_input_pages']=source_pages
            (staging/'page-coverage.json').write_text(json.dumps(coverage,sort_keys=True)+'\n')
        timed_run([zig,'build','-j1','-Doptimize=fast','verify-blobs','--',str(staging)],
                  edition,date,'dictionary_verify')
        with build_phase(edition,date,'publication_seal'):
            if interwiki_sha is not None:
                if sha256_file(pinned)!=interwiki_sha: raise ValueError('Interwiki map snapshot changed during build')
                (staging/INTERWIKI_SHA_NAME).write_text(interwiki_sha+'\n')
            if auxiliary_hashes or build_identity is not None:
                final_hashes,final_captures=_validated_auxiliary_state(aux_pinned)
                if auxiliary_hashes:
                    if final_hashes!=auxiliary_hashes:
                        raise ValueError('Auxiliary snapshot changed during build')
                    (staging/AUXILIARY_SHA_NAME).write_text(json.dumps(auxiliary_hashes,sort_keys=True)+'\n')
                if build_identity is not None:
                    manifests,artifacts=_project_auxiliary_capture_identities(final_captures)
                    if (manifests!=build_identity.get('auxiliary_capture_sha256',{}) or
                            artifacts!=build_identity.get('auxiliary_capture_artifact_sha256',{})):
                        raise ValueError('Auxiliary capture changed during build')
            if page_links_snapshot is not None and sha256_file(page_links_snapshot)!=page_links_sha:
                raise ValueError('Derived page links changed during build')
            if page_redirects_snapshot is not None and sha256_file(page_redirects_snapshot)!=page_redirects_sha:
                raise ValueError('Derived page redirects changed during build')
            (staging/NOW_UNIX_NAME).write_text(json.dumps(now_unix)+'\n')
            persist_build_identity(staging,build_identity)
            if _staged_input_guard is not None:_staged_input_guard()
            seal_verified_publication_inventory(staging)
            (staging / VERIFIED_MARKER).write_text(verified_content(build_identity))
            # Verified staging can now resume publication without the input cache.
            cleanup_shard_workspace(workspace)
    (staging/NOW_UNIX_NAME).write_text(json.dumps(now_unix)+'\n')
    publish_verified_staging(staging, target, edition, date, compression_workers, interwiki_sha, auxiliary_hashes, build_identity=build_identity, namespace_snapshot=namespace, site_info_snapshot=auxiliary_snapshots.get('site-info'), **({'_staged_input_guard':_staged_input_guard} if _staged_input_guard is not None else {}))
    cleanup_shard_workspace(workspace)
    return 'pipeline_run_may_reuse_verified_inputs_or_shards'

def smallest_first_group_key(entry):
    """Order validated compressed XML bytes, then edition/date; never probe files."""
    key, group = entry
    try:
        for item in group:
            validate_item(item)
        xml = current_xml_inputs(group)
        if not xml:
            raise ValueError('No XML input')
        size = sum(item['size'] for item in xml)
    except (KeyError, TypeError, ValueError):
        # main rejects malformed manifests before scheduling. Direct callers
        # retain build's original per-edition rejection/continuation behavior;
        # unknown sizes must not be treated as zero or displace valid work.
        size = float('inf')
    return size, key


def build_groups(groups, downloads, output, zig, threads, jobs, expansion_workers=None, interwiki_snapshot=None, auxiliary_snapshots=None, expansion_timeout_ms=None, now_unix=None, edition_options=None, admission_wait_seconds=RESOURCE_ADMISSION_WAIT_SECONDS, cpu_admission='load', raw_shard_root=None, adaptive_workers=False, compress_shards=False, extraction_cache_root=None, reviewed_nonlexical_review=None, llvm_workers=None, staged_input_root=None, presentation_audit_pages=None, continue_failed_shards=False, shard_pages=None):
    selected_shard_pages(shard_pages)
    validate_presentation_audit_pages(presentation_audit_pages, continue_failed_shards)
    if staged_input_root is not None and len(groups)!=1:raise ValueError('Borrowed staged inputs require exactly one edition')
    from build_resource_limits import MAX_WATCHDOG_WALL_SECONDS
    validate_now_unix(now_unix)
    timeout_args=expansion_deadline_args(expansion_timeout_ms)
    if type(admission_wait_seconds) is not int or not 1 <= admission_wait_seconds <= MAX_WATCHDOG_WALL_SECONDS:
        raise ValueError('Resource admission wait must be a positive finite number of seconds, up to seven days')
    if cpu_admission not in ('load','affinity'):raise ValueError('Unknown CPU admission policy')
    validate_llvm_workers(llvm_workers)
    if type(adaptive_workers) is not bool or (adaptive_workers and (cpu_admission!='load' or expansion_workers is not None or llvm_workers is not None)):
        raise ValueError('Automatic worker reduction requires load admission and implicit expansion workers')
    if cpu_admission=='affinity':validate_affinity_workers(threads,jobs,expansion_workers,llvm_workers)
    pending=deque(sorted(groups.items(), key=smallest_first_group_key))
    failures=[]
    admission_workers=threads if expansion_workers is None or expansion_workers>MAX_PIPELINE_WORKERS else max(threads,expansion_workers)
    admission_workers=max(admission_workers,llvm_workers or threads)
    admission_deadline=None
    admission_report_at=0
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        active={}
        while pending or active:
            while pending and len(active)<jobs:
                active_workers=len(active)*admission_workers
                live_budget=safe_worker_budget(active_workers) if cpu_admission=='load' else safe_worker_budget(cpu_admission='affinity')
                if adaptive_workers and not active and live_budget < admission_workers:
                    reduced=reduced_automatic_workers(threads,live_budget)
                    if reduced < threads:
                        print(f'Reducing automatic workers from {threads} to {reduced} within resource budget {live_budget}',flush=True)
                        threads=admission_workers=reduced
                if live_budget < active_workers+admission_workers:
                    break
                if admission_deadline is not None and time.monotonic() >= admission_deadline:
                    break
                key,group=pending.popleft()
                options={}
                options.update(shard_page_options(shard_pages))
                if reviewed_nonlexical_review is not None:options['reviewed_nonlexical_review']=reviewed_nonlexical_review
                if expansion_workers is not None: options['expansion_workers']=expansion_workers
                if llvm_workers is not None: options['llvm_workers']=llvm_workers
                if expansion_timeout_ms is not None: options['expansion_timeout_ms']=expansion_timeout_ms
                if now_unix is not None: options['now_unix']=now_unix
                if raw_shard_root is not None: options['raw_shard_root']=raw_shard_root
                if compress_shards: options['compress_shards']=True
                if extraction_cache_root is not None: options['extraction_cache_root']=extraction_cache_root
                if staged_input_root is not None: options['staged_input_root']=staged_input_root
                if presentation_audit_pages is not None: options['presentation_audit_pages']=presentation_audit_pages
                if continue_failed_shards: options['continue_failed_shards']=True
                if interwiki_snapshot is not None: options['interwiki_snapshot']=interwiki_snapshot
                if auxiliary_snapshots: options['auxiliary_snapshots']=auxiliary_snapshots
                if edition_options is not None:
                    if key not in edition_options:raise ValueError(f'Missing edition inputs: {key}')
                    options.update(edition_options[key])
                if options.get('llvm_workers',llvm_workers)!=llvm_workers:
                    raise ValueError('Edition inputs cannot override LLVM worker admission')
                if cpu_admission=='affinity':validate_affinity_workers(threads,jobs,options.get('expansion_workers'),options.get('llvm_workers'))
                # Archive binding is scoped to this invocation and must also
                # reach the worker's independent snapshot pin and final replay.
                if figure_sql_downloads(sys.modules.get('prepare_figure_metadata')) is not None:
                    future=pool.submit(copy_context().run,build,group,downloads,output,zig,threads,**options)
                else:
                    future=pool.submit(build,group,downloads,output,zig,threads,**options)
                active[future]=key
                admission_deadline=None
                admission_report_at=0
            if not active:
                if pending:
                    now=time.monotonic()
                    if admission_deadline is None:
                        admission_deadline=now+admission_wait_seconds
                    remaining=admission_deadline-now
                    if remaining <= 0:
                        print(f'STOPPED before {pending[0][0][0]}: resource admission deadline expired after {admission_wait_seconds} seconds; budget {live_budget}, need {admission_workers}',flush=True)
                        failures.extend(key for key,_ in pending)
                        break
                    if now >= admission_report_at:
                        print(f'WAITING before {pending[0][0][0]}: resource pressure allows {live_budget} workers, need {admission_workers}; admission deadline in {remaining:.0f} seconds',flush=True)
                        admission_report_at=now+30
                    time.sleep(min(RESOURCE_ADMISSION_POLL_SECONDS,remaining))
                    continue
                break
            # Recheck admission only while another edition could start. With all
            # slots occupied or the queue empty, completion is the next event.
            timeout = 1 if pending and len(active) < jobs else None
            done,_=concurrent.futures.wait(active,timeout=timeout,return_when=concurrent.futures.FIRST_COMPLETED)
            if not done:continue
            for future in done:
                key=active.pop(future)
                try:future.result()
                except Exception as e:
                    failures.append(key);print(f'FAILED {key}: {e}',flush=True)
    return failures



def watchdog_memory_limit_bytes(limit_mib, resource_mode):
    if limit_mib is None:
        return None
    if resource_mode != 'watchdog' or type(limit_mib) is not int or not 1 <= limit_mib <= 8192:
        raise ValueError('Explicit watchdog memory limit requires watchdog mode and 1 through 8192 MiB')
    return limit_mib * 1024**2


def parse_retained_native_roles(value, zig, *, sharded, edition_count, jobs, reference=None):
    if value is not None and reference is not None:
        raise ValueError('Select one retained native role argument')
    if value is None and reference is None:return None
    if not sharded or edition_count != 1 or jobs != 1:
        raise ValueError('Retained native roles require one ordinary compressed edition')
    roles = prepared_metadata(json.loads(reference)) if reference is not None else json.loads(value)
    if not isinstance(roles,dict):raise ValueError('Invalid retained native roles')
    prepared=os.environ.get('WIKIDICT_PREPARED_SOURCE_ATTEMPT')
    selected=_prepared_bootstrap_sys._xoptions.get('wikidict_prepared_source')=='1'
    if prepared is not None or selected:
        if prepared is None or not selected:
            raise ValueError('Retained native roles require one ordinary compressed edition with the bound prepared bootstrap')
        start=prepared_metadata(json.loads(prepared)); control=start['prepared_source_control']
        cfg=control['configuration']
        if cfg.get('prepared_source_custody') is not True or cfg.get('retained_native_roles')!=roles:
            raise ValueError('Prepared retained roles differ from attempt')
        resume=control.get('resume')
        if resume is not None:
            old_start=prepared_metadata(resume['start'])
            generation=prepared_authorized_generation(cfg,old_start,resume['authorization'])
            if generation.retained_roles is None:
                raise ValueError('Prepared retry has no retained dispatch binding')
            return generation.retained_roles
        if not {'initial_sealed_generation','closed_whole_execution'} & set(roles.get('dict-bundle-build',{})):
            raise ValueError('Prepared retained custody requires explicit closed execution selection')
    compiler=shutil.which(zig)
    if compiler is None:raise ValueError('Zig compiler executable is unavailable')
    return RetainedNativeToolRoles(roles, compiler_path=Path(compiler).resolve(strict=True))


def validate_writer_reviewed_alias_markers(registry, retained_roles, *, ordinary_source_root=None):
    """Check retained compiled authority, or an explicitly selected normal source."""
    if retained_roles is not None:
        # A retained executable never borrows authority from a later source tree.
        expected=getattr(retained_roles,'writer_reviewed_alias_sha256',None)
    elif ordinary_source_root is not None:
        # Explicit caller contract: this maintained normal recipe embeds this
        # file. Relocated/historical recipes must not infer that from presence.
        evidence=producer_source_path(Path(ordinary_source_root),'tools/reviewed_language_aliases.json')
        expected=sha256_file(evidence) if evidence.is_file() else None
    else:
        return
    if expected is None:
        # Older/unavailable projections retain the native Writer's validation.
        return
    expected=expected.encode('ascii')
    with Path(registry).open('rb') as stream:
        while raw := stream.readline(64*1024):
            if len(raw)==64*1024 and not raw.endswith(b'\n'):
                # Oversized records stay native checks; skip with bounded memory.
                while raw and not raw.endswith(b'\n'):
                    raw=stream.readline(64*1024)
                continue
            line=raw.rstrip(b'\r\n')
            if not line.startswith(b'# reviewed-alias\t'):
                continue
            fields=line.split(b'\t')
            # Malformed markers and alias membership remain native checks.
            if len(fields)!=5:
                continue
            if fields[4]!=expected:
                raise ValueError('Language registry reviewed alias differs from selected Writer authority')
    if retained_roles is not None:retained_roles.require_unchanged()


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--workspace-root-spec',help='Bound workspace directory identity for a retained producer source')
    p.add_argument('--execution-root-spec',help='Bound private single-edition state, output, raw and cache directories')
    p.add_argument('--downloads','--in',type=Path,metavar='DIR')
    p.add_argument('--output','--out',type=Path,metavar='DIR')
    p.add_argument('--continue-failed-shards',action='store_true',help='With an audit bound, continue only authenticated presentation rejections; retain verified shards and refuse merge/publication if any shard fails')
    p.add_argument('--presentation-audit-pages',type=int,metavar='N',help='After a bound presentation failure, audit at most N rows from the failed shard start using the same worker; edition remains failed and unpublished, original deadline applies')
    p.add_argument('--shard-pages',type=int,metavar='N',help='Positive verified shard checkpoint interval; default 100000 pages. Smaller shards increase verification/compression/merge overhead.')
    p.add_argument('--compress-shards',action=argparse.BooleanOptionalAction,default=None,
                   help='Compress verified temporary shards before merge (default for ordinary builds)')
    transport=p.add_mutually_exclusive_group()
    transport.add_argument('--original-archives',dest='original_archives',action='store_true',help='Read original bzip2 archives for compatible new builds (default); preserve existing staged work and sealed workers')
    transport.add_argument('--repack',dest='original_archives',action='store_false',help='Repack newly selected input as Zstd; preserve explicitly selected inputs and existing legacy work')
    p.set_defaults(original_archives=None)
    p.add_argument('--staged-input-root',type=Path,metavar='DIR',help='Read-only completed repack or explicit original-bzip2 input marker for one edition; validates declared inputs, never copies or retires them')
    p.add_argument('--extraction-cache-root',type=Path,metavar='DIR',help='Existing verified native extraction/object cache for one edition; cache identities are checked against fresh build inputs')
    p.add_argument('--raw-shard-root',type=Path,metavar='DIR',help='Optional raw shard volume; input/native caches and merged publication remain under --output')
    p.add_argument('--zig',default=shutil.which('zig') or 'zig')
    p.add_argument('--python-tooling-json',help='Explicit source-bound Python script/helper selection; native source root remains separately bound')
    role_args = p.add_mutually_exclusive_group()
    p.add_argument('--compact-phase-provenance', action='store_true',
                   help='Log large matching role records by their verified --retained-native-roles-ref')
    role_args.add_argument('--retained-native-roles-ref', help='Path, byte count and SHA-256 descriptor of a retained native roles JSON file')
    role_args.add_argument('--retained-native-roles-json',help='Explicit source-bound retained native role selection for one compressed edition; original producer provenance is retained')
    p.add_argument('--resource-mode',choices=('cgroup','watchdog'),default='cgroup',
                   help='Resource supervisor: strict cgroup (default), or explicit best-effort 8 GiB process-tree watchdog with a two-hour deadline')
    p.add_argument('--watchdog-address-space',choices=('default','unlimited'),default='default',
                   help='Watchdog virtual address-space policy; unlimited retains the 8 GiB aggregate resident-memory cap')
    p.add_argument('--watchdog-memory-limit-mib',type=int,help='Explicit aggregate watchdog resident limit, 1 through 8192 MiB; omitted retains the existing 8 GiB default')
    p.add_argument('--build-timeout-seconds',type=int,help='Explicit watchdog build deadline, up to seven days; default two hours')
    p.add_argument('--artifact-root-spec', help='Explicit private artifact-root identity JSON for output and raw shards')
    p.add_argument('--cpu-admission',choices=('load','affinity'),default='load',
                   help='CPU admission: load headroom (default), or fixed affinity within a verified private cgroup or watchdog and one edition job')
    p.add_argument('--threads',type=int,help='Workers per edition (up to 4 within CPU load and fixed 8 GiB aggregate cap)')
    p.add_argument('--llvm-workers',type=int,help='Native LLVM batch workers, 1 through 4; default follows --threads; parse/page workers stay unchanged')
    p.add_argument('--jobs',type=int,help='Concurrent editions (up to two within CPU load and capped aggregate worker budget)')
    p.add_argument('--expansion-workers',type=int,help='Workers per sharded page expansion; default follows --threads, opt-in 5-8 requires watchdog and one edition job')
    p.add_argument('--expansion-timeout-ms',type=int,help='Explicit per-page wall deadline, 1 through 3600000 ms; default 60000. Timeouts fail the build rather than publish empty pages.')
    p.add_argument('--wikis',nargs='+',help='Build only these edition IDs')
    p.add_argument('--input-manifest',type=Path,help='Explicit immutable input manifest; downloads remain in --downloads')
    p.add_argument('--input-manifest-sha256',help='Required SHA256 for --input-manifest')
    p.add_argument('--metadata-network',choices=('offline','allow'),default='offline',
                   help='Reuse verified metadata by default; allow prepares shared Figure inputs and complete current EN/edition messages with strict fallbacks')
    p.add_argument('--language-message-api-sources',type=Path,
                   help='Reviewed immutable ApiQueryAllMessages.php, MessageCache.php and source-receipts01.json for online complete-message capture; unused offline')
    p.add_argument('--snapshot-selection', type=Path, help='Stage one edition from its stored snapshot path, codec, decoded size and SHA-256 records')
    p.add_argument('--snapshot-storage-journal', type=Path, help='Optional JSONL of additional compressed sibling paths and decoded identities')
    p.add_argument('--exact-snapshot-selection',action='store_true',
                   help='Require the fully validated snapshot roles and paths to equal the explicit selection')
    p.add_argument('--figure-reuse-batch',type=Path,action='append',default=[],
                   help='Reuse an authenticated Figure batch record; repeat for multiple records (network policy remains explicit)')
    p.add_argument('--now-unix',type=int,help='Pin build-time MediaWiki time for repeatable complete builds')
    p.add_argument('--interwiki-map-snapshot',type=Path,
                   help='Current siteinfo interwiki-map.tsv; its SHA-256 is part of the shard identity')
    p.add_argument('--reviewed-nonlexical-review',type=Path,help='Exact source-bound reviewed nonlexical page dispositions for one edition')
    for name in AUXILIARY_SNAPSHOT_NAMES:
        p.add_argument('--'+name+'-snapshot',type=Path,
                       help='Optional '+name+' snapshot; its SHA-256 is part of the shard identity')
    a=p.parse_args()
    if a.compress_shards is None:
        a.compress_shards = (a.retained_native_roles_json is None and a.retained_native_roles_ref is None
                             and _PYTHON_TOOLING is None)
    with ExitStack() as resources:
        return run_main(p, a, resources)


def run_main(p, a, resources):
    try:selected_shard_pages(a.shard_pages)
    except ValueError as error:p.error(str(error))
    try: workspace=workspace_root(json.loads(a.workspace_root_spec) if a.workspace_root_spec is not None else None)
    except (ValueError,OSError) as error: p.error(str(error))
    explicit_downloads = a.downloads
    if a.downloads is None:a.downloads=workspace/'data/dumps'
    if a.output is None:a.output=workspace/'data/dictionaries'
    try: selected_execution_paths(a,workspace)
    except (ValueError,OSError) as error: p.error(str(error))
    try: watchdog_memory_limit_bytes(a.watchdog_memory_limit_mib,a.resource_mode)
    except ValueError as error: p.error(str(error))
    configure_artifact_root(json.loads(a.artifact_root_spec) if a.artifact_root_spec is not None else None, a.output, a.raw_shard_root)
    if a.watchdog_address_space!='default' and a.resource_mode!='watchdog':
        p.error('Unlimited address space requires explicit watchdog mode')
    try:
        validate_presentation_audit_pages(a.presentation_audit_pages, a.continue_failed_shards)
        expansion_deadline_args(a.expansion_timeout_ms)
        validate_now_unix(a.now_unix)
    except ValueError as error: p.error(str(error))
    if a.build_timeout_seconds is not None:
        from build_resource_limits import MAX_WATCHDOG_WALL_SECONDS
        if a.resource_mode!='watchdog' or not 0<a.build_timeout_seconds<=MAX_WATCHDOG_WALL_SECONDS:
            p.error('Explicit build deadline requires watchdog mode and must be 1 through '+str(MAX_WATCHDOG_WALL_SECONDS)+' seconds')
    adaptive_workers=a.cpu_admission=='load' and a.threads is None and a.expansion_workers is None and a.llvm_workers is None
    if a.threads is None and a.cpu_admission=='load':a.threads=default_build_threads()
    try:budget=safe_worker_budget() if a.cpu_admission=='load' else safe_worker_budget(cpu_admission='affinity')
    except ValueError as error:p.error(str(error))
    if a.threads is None:
        a.threads=max(1,min(MAX_PIPELINE_WORKERS,budget))
    if budget < 1:p.error('No worker budget within the selected CPU admission policy and build memory limit (at most 8 GiB)')
    worker_limit=min(budget,MAX_PIPELINE_WORKERS)
    if adaptive_workers and a.threads > worker_limit:
        a.threads=reduced_automatic_workers(a.threads,worker_limit)
    if not 1 <= a.threads <= worker_limit:p.error(f'Threads must be 1 through {worker_limit} on this host')
    llvm_workers=a.threads if a.llvm_workers is None else a.llvm_workers
    try:validate_llvm_workers(llvm_workers)
    except ValueError as error:p.error(str(error))
    expansion_workers=a.threads if a.expansion_workers is None else a.expansion_workers
    if not 1 <= expansion_workers <= MAX_PAGE_EXPANSION_WORKERS:
        p.error(f'Expansion workers must be 1 through {MAX_PAGE_EXPANSION_WORKERS}')
    if a.cpu_admission=='affinity' and expansion_workers>MAX_PIPELINE_WORKERS:
        p.error('Affinity admission allows at most four expansion workers')
    if expansion_workers>MAX_PIPELINE_WORKERS:
        if a.resource_mode!='watchdog':p.error('More than four expansion workers requires explicit watchdog mode')
        if expansion_workers>len(os.sched_getaffinity(0)):
            p.error('Expansion workers exceed the watchdog CPU affinity')
    admission_workers=a.threads if expansion_workers>MAX_PIPELINE_WORKERS else max(a.threads,expansion_workers)
    admission_workers=max(admission_workers,llvm_workers)
    if a.jobs is None:a.jobs=1 if a.cpu_admission=='affinity' or expansion_workers>MAX_PIPELINE_WORKERS else min(2,max(1,budget//admission_workers))
    if a.cpu_admission=='affinity':
        try:validate_affinity_workers(a.threads,a.jobs,expansion_workers,llvm_workers)
        except ValueError as error:p.error(str(error))
    if expansion_workers>MAX_PIPELINE_WORKERS and a.jobs!=1:
        p.error('More than four expansion workers requires exactly one edition job')
    if not 1 <= a.jobs <= 16:p.error('Jobs must be 1 through 16')
    if a.jobs*admission_workers > budget:p.error(f'jobs × workers must not exceed safe host budget {budget}')
    try:
        if bool(a.input_manifest)!=bool(a.input_manifest_sha256):raise ValueError('Explicit input manifest requires exact SHA256')
        manifest=(load_input_manifest(a.input_manifest.absolute(),a.input_manifest_sha256,a.downloads.resolve())
                  if a.input_manifest is not None else json.loads((a.downloads/'manifest.json').read_text()))
        items=select_manifest_files(manifest,a.wikis)
    except ValueError as error: p.error(str(error))
    groups={}
    for item in items:
        validate_item(item)
        groups.setdefault((item['wiki'],item['date']),[]).append(item)
    if a.wikis:
        missing=set(a.wikis)-{key[0] for key in groups}
        if missing:p.error(f'Unknown editions: {", ".join(sorted(missing))}')
        groups={key:group for key,group in groups.items() if key[0] in a.wikis}
    if a.extraction_cache_root is not None:
        if len(groups) != 1:
            p.error('An explicit extraction cache requires exactly one edition')
        try:
            require_existing_extraction_cache(a.extraction_cache_root)
        except (OSError, ValueError) as error:
            p.error(str(error))
    auxiliary={name:getattr(a,name.replace('-','_')+'_snapshot').resolve()
               for name in AUXILIARY_SNAPSHOT_NAMES
               if getattr(a,name.replace('-','_')+'_snapshot') is not None}
    if a.snapshot_storage_journal and not a.snapshot_selection:
        p.error('--snapshot-storage-journal requires --snapshot-selection')
    figure_raw_storage = {}
    staged_capture = None
    if a.snapshot_selection:
        if len(groups) != 1 or auxiliary or a.interwiki_map_snapshot:
            p.error('Stored snapshots require one edition and a single selection')
        edition, date = next(iter(groups))
        try:
            selection = read_small_json(a.snapshot_selection, 64 * 1024 * 1024)[edition]
            if not isinstance(selection, dict):
                raise ValueError('Invalid edition snapshot selection')
            capture = selection.get('capture_root', manifest.get('auxiliary_capture_roots', {}).get(edition))
            scratch = workspace / '.tmp'
            if scratch.is_symlink():
                raise ValueError('Unsafe snapshot staging root')
            scratch.mkdir(exist_ok=True)
            temporary = resources.enter_context(tempfile.TemporaryDirectory(prefix='snapshot-input-', dir=scratch))
            with ExitStack() as readers:
                rows = (map(json.loads, readers.enter_context(a.snapshot_storage_journal.open()))
                        if a.snapshot_storage_journal else ())
                can_stream_figure = (_PYTHON_TOOLING is None and a.retained_native_roles_json is None and
                    a.retained_native_roles_ref is None and a.metadata_network == 'offline' and not a.figure_reuse_batch)
                auxiliary, staged = materialize_snapshot_selection(workspace, Path(temporary),
                    selection['snapshots'], capture, rows, figure_raw_storage=figure_raw_storage if can_stream_figure else None,
                    exact_capture=a.exact_snapshot_selection, packed_categories=can_stream_figure)
            a.interwiki_map_snapshot = auxiliary.pop('interwiki-snapshot', None)
            if staged is not None:
                # The staged path is runtime state. The original manifest is
                # also the authenticated registry derivation document.
                staged_capture = edition, str(staged.relative_to(workspace))
        except (ValueError, OSError, TypeError, KeyError) as error:
            p.error(str(error))
    captures = manifest.get('auxiliary_capture_roots', {})
    discovers_inputs = staged_capture is not None or (
        isinstance(captures, dict) and any(edition in captures for edition, date in groups))
    if explicit_downloads is not None and (discovers_inputs or set(FIGURE_SNAPSHOT_FILES).intersection(auxiliary)):
        try:
            import prepare_figure_metadata as helper
        except ModuleNotFoundError as error:
            if error.name != 'prepare_figure_metadata':
                raise
        else:
            binding = getattr(helper, 'bind_inventory_downloads', None)
            if binding is not None:
                resources.enter_context(binding(explicit_downloads))
    if (a.interwiki_map_snapshot is not None or auxiliary) and len(groups)!=1:
        p.error('Auxiliary snapshots require exactly one edition')
    if a.staged_input_root is not None and len(groups)!=1:
        p.error('Borrowed staged inputs require exactly one edition')
    if a.reviewed_nonlexical_review is not None and len(groups)!=1:
        p.error('A reviewed nonlexical source manifest requires exactly one edition')
    try:
        if a.staged_input_root is not None:
            # Reject an unusable repack before resolving or acquiring its edition snapshots.
            selected_staged_input_root(next(iter(groups.values())), a.staged_input_root, a.output,
                                       a.raw_shard_root, a.extraction_cache_root)
        require_auxiliary_tooling(auxiliary)
        if a.compact_phase_provenance and a.retained_native_roles_ref is None:
            raise ValueError('--compact-phase-provenance requires --retained-native-roles-ref')
        retained_roles=parse_retained_native_roles(a.retained_native_roles_json,a.zig, reference=a.retained_native_roles_ref,
            sharded=a.compress_shards,edition_count=len(groups),jobs=a.jobs)
        if a.exact_snapshot_selection:
            preflight_exact_sealed_selection(auxiliary, retained_roles)
        if a.compact_phase_provenance:
            retained_roles.phase_provenance_reference = json.loads(a.retained_native_roles_ref)
    except (ValueError,OSError,KeyError,TypeError) as error:p.error(str(error))
    print(f'Building {len(groups)} editions with up to {a.jobs} concurrent jobs and {a.threads} workers per edition',flush=True)
    options={}
    if a.reviewed_nonlexical_review is not None:options['reviewed_nonlexical_review']=a.reviewed_nonlexical_review.resolve(strict=True)
    if a.cpu_admission!='load':options['cpu_admission']=a.cpu_admission
    if adaptive_workers:options['adaptive_workers']=True
    if a.resource_mode=='watchdog':
        from build_resource_limits import WATCHDOG_WALL_SECONDS
        # The outer watchdog still enforces its original global wall deadline,
        # including time already spent building or waiting for worker admission.
        options['admission_wait_seconds']=a.build_timeout_seconds or WATCHDOG_WALL_SECONDS
    if a.expansion_timeout_ms is not None: options['expansion_timeout_ms']=a.expansion_timeout_ms
    if a.now_unix is not None: options['now_unix']=a.now_unix
    if a.llvm_workers is not None: options['llvm_workers']=llvm_workers
    if a.raw_shard_root is not None: options['raw_shard_root']=a.raw_shard_root.absolute()
    if a.compress_shards: options['compress_shards']=True
    if a.presentation_audit_pages is not None: options['presentation_audit_pages']=a.presentation_audit_pages
    if a.continue_failed_shards: options['continue_failed_shards']=True
    if a.staged_input_root is not None: options['staged_input_root']=a.staged_input_root.absolute()
    if a.extraction_cache_root is not None: options['extraction_cache_root']=a.extraction_cache_root.absolute()
    if a.interwiki_map_snapshot: options['interwiki_snapshot']=a.interwiki_map_snapshot.resolve()
    input_failures = {}
    snapshot_options = {}
    if len(groups) > 1:
        snapshot_options['input_failures'] = input_failures
    if figure_raw_storage:
        snapshot_options['_figure_raw_storage'] = figure_raw_storage
    if staged_capture is not None:
        snapshot_options['_staged_capture'] = staged_capture
    if a.language_message_api_sources is not None:
        snapshot_options['language_message_api_sources'] = a.language_message_api_sources
    if a.exact_snapshot_selection:
        snapshot_options['exact_snapshot_selection'] = True
    try:
        options['edition_options'] = resolve_edition_snapshot_options(
            manifest, groups, a.downloads.resolve(), auxiliary, workspace=workspace,
            metadata_network=a.metadata_network, figure_reuse_batches=tuple(a.figure_reuse_batch),
            **snapshot_options)
    except (ValueError,OSError) as error:p.error(str(error))
    # Retained tools and relocated Python producers keep their established
    # transport unless it was explicitly selected. The maintained normal
    # recipe is the source contract for automatic archive-capable tools.
    original_archives=(a.original_archives if a.original_archives is not None else
                       ORIGINAL_ARCHIVES_CLI_DEFAULT and retained_roles is None
                       and _PYTHON_TOOLING is None and PROJECT==_script_source_root())
    for (edition,date),value in options['edition_options'].items():
        enabled=original_archives
        providers={name for name,path in value.get('auxiliary_snapshots',{}).items() if path is not None}
        if a.original_archives is None and enabled and WIKIBASE_PROVIDER_ROLES <= providers:
            # A new full-Provider worker requires a generation seal. Fresh
            # XML offsets cannot use its legacy verified hash-pair contract.
            # Preserve every existing or explicit input choice; only the
            # automatic selection of brand-new incompatible input falls back.
            parent=a.output/edition
            container=parent/(date+'.original-input')
            existing=any(os.path.lexists(path) for path in (
                parent/date,parent/(date+'.building'),parent/(date+'.shards'),
                container/'input',container/'blocks.json'))
            enabled=(existing or a.staged_input_root is not None
                     or value.get('staged_input_root') is not None)
        value['original_archives']=enabled
    # The maintained checkout's normal build recipe embeds this authority.
    # An external tooling projection is not evidence for a historical Writer.
    ordinary_source_root=(PROJECT if _PYTHON_TOOLING is None and PROJECT==_script_source_root() else None)
    for key, value in options['edition_options'].items():
        registry = value.get('auxiliary_snapshots', {}).get('language-registry')
        if registry is not None:
            try:
                validate_writer_reviewed_alias_markers(registry, retained_roles, ordinary_source_root=ordinary_source_root)
            except (ValueError, OSError) as error:
                if len(groups) == 1:
                    p.error(str(error))
                input_failures[key] = str(error)
    if input_failures:
        groups = {key: group for key, group in groups.items() if key not in input_failures}
        for key, reason in input_failures.items():
            options['edition_options'].pop(key, None)
            print(f'FAILED {key}: {reason}', flush=True)
    if retained_roles is not None:
        for value in options['edition_options'].values():value['retained_roles']=retained_roles
    if a.interwiki_map_snapshot:
        for value in options['edition_options'].values():value['interwiki_snapshot']=a.interwiki_map_snapshot.resolve()
    if a.exact_snapshot_selection:
        try: require_exact_snapshot_selection(options['edition_options'],groups,auxiliary,
                                             a.interwiki_map_snapshot.resolve() if a.interwiki_map_snapshot else None)
        except (ValueError,OSError) as error:p.error(str(error))
    failures=build_groups(groups,a.downloads.resolve(),a.output.resolve(),a.zig,a.threads,a.jobs,
                          None if a.expansion_workers is None else expansion_workers,**options,**shard_page_options(a.shard_pages))
    if failures or input_failures:
        raise SystemExit(f'{len(failures) + len(input_failures)} editions failed or were not started; no incomplete editions were published')
def cli():
    from build_resource_limits import ContainmentUnavailable, inside_envelope, inside_watchdog, supervise, supervise_watchdog
    try:
        route=argparse.ArgumentParser(add_help=False)
        route.add_argument('--resource-mode',choices=('cgroup','watchdog'),default='cgroup')
        route.add_argument('--watchdog-address-space',choices=('default','unlimited'),default='default')
        route.add_argument('--watchdog-memory-limit-mib',type=int)
        route.add_argument('--cpu-admission',choices=('load','affinity'),default='load')
        route.add_argument('--artifact-root-spec')
        route.add_argument('--workspace-root-spec')
        route.add_argument('--execution-root-spec')
        route.add_argument('--downloads','--in',type=Path)
        route.add_argument('--input-manifest',type=Path)
        route.add_argument('--input-manifest-sha256')
        role_args = route.add_mutually_exclusive_group()
        role_args.add_argument('--retained-native-roles-json')
        role_args.add_argument('--retained-native-roles-ref')
        route.add_argument('--python-tooling-json')
        route.add_argument('--wikis',nargs='+')
        route.add_argument('--threads',type=int)
        route.add_argument('--llvm-workers',type=int)
        route.add_argument('--jobs',type=int)
        route.add_argument('--expansion-workers',type=int)
        route.add_argument('--build-timeout-seconds',type=int)
        route.add_argument('--output','--out',type=Path)
        route.add_argument('--raw-shard-root',type=Path)
        route.add_argument('--extraction-cache-root',type=Path)
        routing=route.parse_known_args()[0]
        try: workspace=workspace_root(json.loads(routing.workspace_root_spec) if routing.workspace_root_spec is not None else None)
        except (ValueError,OSError) as error: raise ContainmentUnavailable(str(error)) from error
        if routing.output is None:routing.output=workspace/'data/dictionaries'
        try: execution=selected_execution_paths(routing,workspace)
        except (ValueError,OSError) as error: raise ContainmentUnavailable(str(error)) from error
        configure_artifact_root(json.loads(routing.artifact_root_spec) if routing.artifact_root_spec is not None else None, routing.output, routing.raw_shard_root)
        mode=routing.resource_mode
        try: requested_memory=watchdog_memory_limit_bytes(routing.watchdog_memory_limit_mib,mode)
        except ValueError as error: raise ContainmentUnavailable(str(error)) from error
        if routing.watchdog_address_space!='default' and mode!='watchdog':
            raise ContainmentUnavailable('Unlimited address space requires explicit watchdog mode')
        if routing.cpu_admission=='affinity':
            if routing.jobs not in (None,1):raise ContainmentUnavailable('Affinity admission requires exactly one edition job')
            if any(n is not None and not 1 <= n <= MAX_PIPELINE_WORKERS for n in (routing.threads,routing.expansion_workers,routing.llvm_workers)):
                raise ContainmentUnavailable('Affinity admission allows one through four compiler and expansion workers')
        if routing.build_timeout_seconds is not None:
            from build_resource_limits import MAX_WATCHDOG_WALL_SECONDS
            if mode!='watchdog' or not 0<routing.build_timeout_seconds<=MAX_WATCHDOG_WALL_SECONDS:
                raise ContainmentUnavailable('Explicit build deadline requires watchdog mode and a finite bound up to seven days')
        if '-h' in sys.argv[1:] or '--help' in sys.argv[1:]:
            main()
        else:
            watchdog_child=inside_watchdog()
            if watchdog_child and mode!='watchdog':
                raise ContainmentUnavailable('Watchdog child requires explicit --resource-mode=watchdog')
            if mode=='watchdog':
                if watchdog_child:
                    if execution is not None:require_execution_parent_lock(execution)
                    if requested_memory is not None and routing.watchdog_address_space=='unlimited':
                        from build_resource_limits import watchdog_physical_memory_limit_bytes
                        if watchdog_physical_memory_limit_bytes()!=requested_memory:
                            raise ContainmentUnavailable('Authenticated watchdog memory budget differs from requested limit')
                    try:
                        main()
                    finally:
                        if execution is not None:selected_execution_paths(routing,workspace)
                else:
                    with selected_build_resource_lock(routing,workspace,execution):
                        options={'wall_seconds':routing.build_timeout_seconds if routing.build_timeout_seconds is not None else 7200,
                                 'disk_paths':(workspace/'.tmp', routing.output),
                                 'child_nice':max(0,os.getpriority(os.PRIO_PROCESS,0))}
                        if requested_memory is not None: options['memory_limit_bytes']=requested_memory
                        if routing.watchdog_address_space=='unlimited': options['address_space_limit_bytes']='unlimited'
                        if routing.raw_shard_root is not None: options['disk_paths']+=(routing.raw_shard_root,)
                        if routing.extraction_cache_root is not None: options['disk_paths']+=(routing.extraction_cache_root,)
                        if routing.expansion_workers is not None and routing.expansion_workers>MAX_PIPELINE_WORKERS:
                            options['max_cpus']=8
                        raise SystemExit(supervise_watchdog(**prepared_watchdog_options(options)))
            elif inside_envelope():
                main()
            else:
                with selected_build_resource_lock(routing,workspace,execution):
                    raise SystemExit(supervise())
    except ContainmentUnavailable as error:
        raise SystemExit(str(error)) from error
    except KeyboardInterrupt:
        raise SystemExit('Build interrupted; private build process tree stopped') from None

if __name__=='__main__':cli()

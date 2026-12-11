#!/usr/bin/env python3
"""Local V import DAG and strict allow-list audit for radoxv/storage."""
import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EXCLUDED = {'vendor', 'drift_tests', 'dist', 'build', 'profiles', 'governance', 'verifier', 'bridges', 'tools', '__pycache__'}
IMPORT = re.compile(r'^\s*import\s+([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)(?:\s|$|\{)', re.M)
MODULE = re.compile(r'^\s*module\s+([A-Za-z_]\w*)', re.M)
VMOD_NAME = re.compile(r"^\s*name:\s*'([^']+)'", re.M)

# Strict per-module allowed runtime imports (Phase 03 Core/Infra DAG — Option C):
# - External runtime dependencies ONLY (strictly acyclic Layer 1..3a upstream):
#   radoxv/base (v0.2.2), radoxv/memory (v0.1.0), radoxv/kernels (v0.2.0, confined
#   strictly to Layer-0 storage.pages for bits.crc32c* and bytes.equal_bytes),
#   radoxv/collections (v0.1.1), radoxv/codec (v0.1.1), radoxv/tasks (v0.1.1)
# - Zero imports of downstream/peer/dev modules: flow, query, check, bench, wire,
#   security, syncdata, search, state, ai, drift_v, cpu, data, geometry
# - Bare submodule imports (journal, pages, wal, index, mvcc) rejected
ALLOWED_RUNTIME_IMPORTS = {
    'storage.pages': {
        'base.errors',
        'base.resources',
        'codec',
        'kernels.bits',
        'kernels.bytes',
        'memory',
        'memory.mapped',
        'collections.bitset',
        'collections.hash',
        'os',
        'sync',
        'sync.stdatomic',
    },
    'storage.journal': {
        'storage.pages',
        'base.errors',
        'base.context',
        'base.resources',
        'base.clock',
        'codec',
        'memory',
        'tasks.byteio',
        'os',
        'sync',
    },
    'storage.wal': {
        'storage.pages',
        'base.errors',
        'base.context',
        'base.resources',
        'codec',
        'memory',
        'tasks.byteio',
        'os',
        'sync',
        'sync.stdatomic',
    },
    'storage.index': {
        'storage.pages',
        'base.errors',
        'base.resources',
        'codec',
        'memory',
        'collections',
        'collections.bitset',
        'collections.tree',
        'os',
    },
    'storage.mvcc': {
        'base.errors',
        'base.context',
        'base.resources',
        'memory',
        'collections',
        'collections.hash',
        'sync',
        'sync.stdatomic',
    },
    'storage': {
        'storage.pages',
        'storage.wal',
        'storage.index',
        'storage.mvcc',
        'base.errors',
        'base.context',
        'base.resources',
        'codec',
        'memory',
        'os',
        'sync',
        'sync.stdatomic',
    },
}

ALLOWED_ENTRYPOINT_IMPORTS = {
    'storage',
    'storage.journal',
    'storage.pages',
    'storage.wal',
    'storage.index',
    'storage.mvcc',
    'base.errors',
    'base.context',
    'base.resources',
    'base.clock',
    'codec',
    'memory',
    'memory.mapped',
    'collections',
    'collections.bitset',
    'collections.hash',
    'collections.tree',
    'tasks.byteio',
    'os',
    'sync',
}

FORBIDDEN_PREFIXES = (
    'drift_v',
    'flow',
    'query',
    'check',
    'bench',
    'wire',
    'security',
    'syncdata',
    'search',
    'state',
    'ai',
    'cpu',
    'data',
    'geometry',
)

BARE_SUBMODULES = {'journal', 'pages', 'wal', 'index', 'mvcc'}


def root_module_name(root: Path) -> str:
    vmod = root / 'v.mod'
    if vmod.is_file():
        m = VMOD_NAME.search(vmod.read_text(encoding='utf-8'))
        if m:
            return m[1]
    return root.name


def module_key_for_path(root: Path, root_mod: str, path: Path) -> str:
    rel_parts = path.parent.relative_to(root).parts
    if not rel_parts:
        return root_mod
    if rel_parts[0] == root_mod:
        return '.'.join(rel_parts)
    return '.'.join((root_mod, *rel_parts))


def scan(root: Path):
    root_mod = root_module_name(root)
    paths = [
        p for p in root.rglob('*.v')
        if not any(x.startswith('.') or x in EXCLUDED for x in p.relative_to(root).parts)
    ]
    modules = {}
    file_mod = {}
    for p in paths:
        m = MODULE.search(p.read_text(encoding='utf-8'))
        if m and m[1] != 'main' and not p.name.endswith('_test.v'):
            key = module_key_for_path(root, root_mod, p)
            modules.setdefault(key, set()).add(m[1])
            file_mod[p] = key

    edges, entrypoints, external, violations = set(), set(), set(), []
    for mod_key in sorted(modules):
        if mod_key not in ALLOWED_RUNTIME_IMPORTS:
            violations.append(f'undeclared production module {mod_key}')
    for p in paths:
        if p.name.endswith('_test.v'):
            continue
        src = file_mod.get(p, '')
        rel = str(p.relative_to(root))
        for dst in IMPORT.findall(p.read_text(encoding='utf-8')):
            if dst in BARE_SUBMODULES:
                violations.append(f'{rel} uses unqualified bare submodule import {dst}; use storage.{dst}')
            if any(dst == pref or dst.startswith(pref + '.') for pref in FORBIDDEN_PREFIXES):
                violations.append(f'{rel} imports forbidden dependency {dst} in production')
            if src in modules:
                allowed = ALLOWED_RUNTIME_IMPORTS.get(src)
                if allowed is None:
                    violations.append(f'{rel}: undeclared production module {src}')
                elif dst not in allowed:
                    violations.append(f'{rel}: disallowed runtime import {dst} from {src}')
                if dst in modules:
                    edges.add((src, dst))
                else:
                    external.add((rel, dst))
            elif dst in modules:
                entrypoints.add((rel, dst))
            else:
                if dst not in ALLOWED_ENTRYPOINT_IMPORTS:
                    violations.append(f'{rel}: disallowed entrypoint import {dst}')
                external.add((rel, dst))

    adj = {n: [] for n in modules}
    for a, b in edges:
        adj[a].append(b)
    visiting, done = set(), set()

    def visit(n):
        if n in visiting:
            violations.append(f'local import cycle through {n}')
            return
        if n in done:
            return
        visiting.add(n)
        for x in adj[n]:
            visit(x)
        visiting.remove(n)
        done.add(n)

    for n in sorted(adj):
        visit(n)

    return {
        'scope': 'direct local source imports with strict Phase-03 DAG (base+memory+kernels[pages-only]+collections+codec+tasks) and vlib allow-list enforcement',
        'modules': sorted(modules),
        'runtime_import_candidates': sorted(edges),
        'entrypoint_import_candidates': sorted(entrypoints),
        'allowed_external_and_vlib_imports': sorted(external),
        'violations': sorted(violations),
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--root', type=Path, default=ROOT)
    a = p.parse_args()
    report = scan(a.root.resolve())
    print(json.dumps(report, indent=2))
    raise SystemExit(1 if report['violations'] else 0)


if __name__ == '__main__':
    main()

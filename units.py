"""Ask Cargo for compile units without executing project code or compiling Rust."""

import json
import os
from pathlib import Path
import subprocess
import sys


for entry in json.loads(os.environ['entries']):
    root = Path(entry)
    if root.is_absolute() or '..' in root.parts or root.name in ('Cargo.toml', 'Cargo.lock'):
        sys.exit(f'glaze: invalid workspace entry {root}')
    root.parent.mkdir(exist_ok=True, parents=True)
    root.touch()

policy = '--frozen' if Path('Cargo.lock').exists() else '--offline'
features = json.loads(os.environ['featureArgs'])
meta = json.loads(subprocess.check_output(['cargo', 'metadata', policy, '--format-version', '1', *features]))
packages = {p['id']: p for p in meta['packages']}
# Cargo exposes the unit graph only behind -Z. Scope bootstrap to the planning
# process: it is neither inherited by rustc nor available to build scripts.
graph = json.loads(subprocess.check_output([
    'cargo', 'build', '--workspace', '--release', '--frozen', '-Z', 'unstable-options', '--unit-graph', *features,
], env=dict(os.environ, RUSTC_BOOTSTRAP='1')))
if graph['version'] != 1:
    sys.exit('glaze: unsupported Cargo unit graph version')

roots = set(graph['roots'])
units = {}
for index, unit in enumerate(graph['units']):
    pkg = packages[unit['pkg_id']]
    target = unit['target']
    kind, = target['kind']
    if unit['mode'] == 'run-custom-build':
        kind = 'run-custom-build'
    elif unit['mode'] != 'build':
        sys.exit(f"glaze: unsupported Cargo mode {unit['mode']}")
    if kind == 'rlib':
        kind = 'lib'
    if kind not in {'lib', 'bin', 'proc-macro', 'custom-build', 'run-custom-build'}:
        sys.exit(f'glaze: unsupported crate type {kind}')
    directory = Path(pkg['manifest_path']).parent.resolve()
    profile = unit['profile']
    units[str(index)] = {
        'package': pkg['name'], 'version': pkg['version'], 'target': target['name'],
        'public': index in roots or unit['pkg_id'] not in meta['workspace_members'],
        'declaredFeatures': sorted(pkg['features']),
        'kind': kind, 'edition': target['edition'], 'features': sorted(unit['features']),
        'root': str(Path(target['src_path']).resolve().relative_to(directory)),
        'source': str(directory) if pkg['source'] else None,
        'opt': profile['opt_level'], 'debug': profile['debug_assertions'],
        'deps': [{'id': str(d['index']), 'alias': d['extern_crate_name']} for d in unit['dependencies']],
    }
json.dump(units, sys.stdout, sort_keys=True)

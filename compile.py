"""Execute one already-resolved Cargo unit in a normal (non-recursive) sandbox."""

import json
import os
from pathlib import Path
import subprocess
import sys


u = json.loads(os.environ.pop('unit'))
out = Path(os.environ['out'])
source = Path(os.environ['src'])
os.chdir(source)
if u['action'] == 'rustfmt':
    subprocess.run(['rustfmt', '--check', '--edition', u['edition'], u['root']], check=True)
    out.touch()
    sys.exit()


def variable(value):
    return value.upper().replace('-', '_')


kind = u['kind']
name = u['target'].replace('-', '_')
inputs = u['inputs']
version = u['version']
major, minor, patch = version.split('+')[0].split('-')[0].split('.')
os.environ.update(
    CARGO_PKG_NAME=u['package'], CARGO_PKG_VERSION=version, CARGO_MANIFEST_DIR=str(source),
    CARGO_PKG_VERSION_MAJOR=major, CARGO_PKG_VERSION_MINOR=minor, CARGO_PKG_VERSION_PATCH=patch,
    CARGO_PKG_VERSION_PRE=version.split('+')[0].partition('-')[2], CARGO_CRATE_NAME=name,
)
if kind == 'bin':
    os.environ['CARGO_BIN_NAME'] = u['target']


def run_script():
    generated = out / 'generated'
    generated.mkdir(parents=True)
    os.environ.update(OUT_DIR=str(generated), HOST=u['host'], TARGET=u['host'],
                      PROFILE='release', OPT_LEVEL=u['opt'], DEBUG='false',
                      RUSTC='rustc', NUM_JOBS='1', CARGO_ENCODED_RUSTFLAGS='')
    for feature in u['features']:
        os.environ['CARGO_FEATURE_' + variable(feature)] = '1'
    for line in subprocess.check_output(['rustc', '--print', 'cfg'], text=True).splitlines():
        key, _, value = line.partition('=')
        key = 'CARGO_CFG_' + variable(key)
        os.environ[key] = ','.join(filter(None, [os.getenv(key), value.strip('"')]))
    script, = [d for d in inputs if d['kind'] == 'custom-build']
    text = subprocess.check_output([Path(script['path']) / 'bin/build-script'], text=True)
    directives = []
    for line in text.splitlines():
        if line.startswith('cargo:'):
            key, _, value = line[6:].lstrip(':').partition('=')
            if key in ('warning', 'error'):
                print(value, file=sys.stderr)
                if key == 'error':
                    sys.exit(1)
            elif key.startswith('rustc-'):
                directives.append((key, value))
    (out / 'directives.json').write_text(json.dumps(directives))


def script_flags(path):
    os.environ['OUT_DIR'] = str(path / 'generated')
    options = {'rustc-cfg': '--cfg', 'rustc-check-cfg': '--check-cfg',
               'rustc-link-search': '-L', 'rustc-link-lib': '-l'}
    for key, value in json.loads((path / 'directives.json').read_text()):
        if key == 'rustc-env':
            k, v = value.split('=', 1)
            os.environ[k] = v
        elif key in options:
            yield from (options[key], value)
        elif key == 'rustc-link-arg':
            yield from ('-C', 'link-arg=' + value)
        else:
            sys.exit(f'glaze: unsupported build script directive {key}')


if kind == 'run-custom-build':
    run_script()
    sys.exit()

crate_type = {'lib': 'rlib', 'custom-build': 'bin'}.get(kind, kind)
artifact = {
    'lib': f'lib/lib{name}.rlib', 'proc-macro': f"lib/lib{name}{u['extension']}",
    'bin': 'bin/' + name, 'custom-build': 'bin/build-script',
}[kind]
args = ['--crate-name', name, '--crate-type', crate_type, '--edition', u['edition'],
        '-C', 'metadata=' + u['metadata'], '-C', 'opt-level=' + u['opt'],
        '-C', 'debug-assertions=' + ('yes' if u['debug'] else 'no'),
        '--remap-path-prefix', f'{source}=.']
if kind == 'proc-macro':
    args.extend(['--extern', 'proc_macro'])
for feature in u['features']:
    args.extend(['--cfg', 'feature=' + json.dumps(feature)])
for dep in inputs:
    path = Path(dep['path'])
    if dep['kind'] == 'run-custom-build':
        args.extend(script_flags(path))
    else:
        suffix = u['extension'] if dep['kind'] == 'proc-macro' else '.rlib'
        lib = dep['target'].replace('-', '_')
        args.extend(['--extern', f"{dep['alias']}={path}/lib/lib{lib}{suffix}"])
if u['external']:
    args.extend(['--cap-lints', 'allow'])
if '--check-cfg' in args:
    values = ','.join(map(json.dumps, u['declaredFeatures']))
    args.extend(['--check-cfg', f'cfg(feature, values({values}))'])
for directory in u['libraries']:
    args.extend(['-L', 'dependency=' + directory])
if u['action'] == 'clippy':
    sysroot = subprocess.check_output(['rustc', '--print', 'sysroot'], text=True).strip()
    subprocess.run(['clippy-driver', '--sysroot', sysroot, *args, '-D', 'warnings',
                    '--emit=metadata', '-o', os.environ['TMPDIR'] + '/check.rmeta', u['root']], check=True)
    out.touch()
else:
    (out / artifact).parent.mkdir(parents=True)
    os.execvp('rustc', ['rustc', *args, '-o', str(out / artifact), u['root']])

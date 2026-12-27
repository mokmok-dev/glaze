"""Exercise the real mkWorkspace in an isolated Nix store, without changing the daemon."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def run(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs).strip()


pinned = '(builtins.getFlake (toString ./examples/cargo-workspace)).inputs.nixpkgs'
pkgs = run('nix', 'eval', '--impure', '--raw', '--expr', pinned + '.outPath')
expr = f'''let
  pkgs = import {pkgs} {{ system = builtins.currentSystem; }};
  glaze = (import ./flake.nix).outputs {{}};
  src = /. + builtins.getEnv "GLAZE_SRC";
  ws = glaze.lib.mkWorkspace {{ inherit pkgs src; features = builtins.fromJSON (builtins.getEnv "GLAZE_FEATURES"); }};
in '''
external = len(sys.argv) == 2
with tempfile.TemporaryDirectory(prefix='glaze-dynamic-') as tmp:
    store = Path(tmp) / 'store'
    src = Path(tmp) / 'workspace'
    shutil.copytree(sys.argv[1] if external else 'examples/cargo-workspace', src,
                    ignore=shutil.ignore_patterns('target', 'result'))
    env = dict(os.environ, GLAZE_SRC=str(src), GLAZE_FEATURES='[]')
    tools = '''(with pkgs; [ nix cargo rustc rustfmt clippy stdenvNoCC stdenv.cc python3 coreutils ])'''
    if external:
        tools += ''' ++ [ (pkgs.rustPlatform.importCargoLock {
          lockFileContents = builtins.readFile (src + "/Cargo.lock"); allowBuiltinFetchGit = true;
        }) ]'''
    paths = run('nix', 'build', '--impure', '--no-link', '--print-out-paths', '--expr', expr + tools, env=env)
    run('nix', 'copy', '--quiet', '--no-check-sigs', '--to', store, *paths.splitlines())
    command = ['nix', '--store', store, '--offline', '--extra-experimental-features',
               'ca-derivations dynamic-derivations recursive-nix', '--extra-system-features',
               'recursive-nix', '--option', 'allow-import-from-derivation', 'false']

    def build(value):
        paths = run(*command, 'build', '--impure', '--no-link', '--print-out-paths',
                    '--expr', expr + value, env=env)
        return [store / path.lstrip('/') for path in paths.splitlines()]

    def evaluate(value):
        return json.loads(run(*command, 'eval', '--impure', '--json', '--expr', expr + value, env=env))

    def plan(label):
        start = time.monotonic()
        link, = build('''pkgs.linkFarm "glaze-plans"
          (builtins.map (name: { inherit name; path = ws.plans.${name}; })
            (builtins.attrNames ws.plans))''')
        data = {}
        for name in os.listdir(link):
            target = store / os.readlink(link / name).lstrip('/')
            data.update(json.loads(target.read_text())['drvs'])
        print(f'{label}: {len(data)} public plans, {time.monotonic() - start:.3f}s including evaluation', flush=True)
        return data

    def wrappers():
        return evaluate('''{
          packages = builtins.mapAttrs (_: p: p.drvPath) ws.packages;
          checks = builtins.mapAttrs (_: p: p.drvPath) ws.checks;
        }''')

    def changed(before, after):
        assert before.keys() == after.keys()
        return {key for key in before if before[key] != after[key]}

    def hello():
        path, = build('ws.packages.hello-bin')
        return run(store / os.readlink(path).lstrip('/') / 'bin/hello', 'Glaze')

    if external:
        build('''assert ws.direct.demo == [ ];
          assert builtins.attrNames ws.checks == [ "demo-clippy" "demo-rustfmt" ];
          pkgs.runCommand "external-test" { check = ws.checks.demo-clippy; }
            "test $(${ws.packages.demo}/bin/demo) = 42; touch $out"''')
        sys.exit()

    cargo = run('nix', 'eval', '--impure', '--raw', '--expr', expr + 'pkgs.cargo.outPath') + '/bin/cargo'
    rustc = run('nix', 'eval', '--impure', '--raw', '--expr', expr + 'pkgs.rustc.outPath') + '/bin/rustc'
    env['RUSTC'] = rustc
    build('''import ./tests { inherit pkgs; glaze = glaze.lib; }''')

    def lock():
        run(cargo, 'generate-lockfile', '--offline', cwd=src, env=env)
        return (src / 'Cargo.lock').read_text()

    # This edge exists in the workspace manifests even when absent from the unit graph.
    side = src / 'crates/side'
    (side / 'src').mkdir(parents=True)
    (side / 'src/lib.rs').write_text('pub const VERSION: &str = env!("CARGO_PKG_VERSION");\n')
    manifest = side / 'Cargo.toml'
    manifest.write_text('[package]\nname="side"\nversion="1.0.0"\nedition="2021"\n')
    hello_manifest = src / 'crates/hello/Cargo.toml'
    with hello_manifest.open('a') as f:
        f.write('\n[dependencies.side]\npath="../side"\noptional=true\n')
    main = src / 'crates/hello/src/main.rs'
    main.write_text(main.read_text().replace('fn main() {', '''fn main() {
    #[cfg(feature = "side")]
    print!("{} ", side::VERSION);'''))
    initial_lock = lock()
    before = plan('cold')
    assert hello() == 'Hello, Glaze!'
    assert plan('warm') == before
    base_wrappers = wrappers()
    main.write_text(main.read_text().replace('println!("{}"', 'println!("CLI: {}"'))
    edited = plan('bin edit')
    assert changed(before, edited) == {'hello-bin', 'hello-bin-clippy', 'hello-bin-rustfmt'}
    edited_wrappers = wrappers()
    assert {k for k in base_wrappers['packages'] if base_wrappers['packages'][k] != edited_wrappers['packages'][k]} == { 'hello-bin' }
    assert {k for k in base_wrappers['checks'] if base_wrappers['checks'][k] != edited_wrappers['checks'][k]} == {
        'hello-bin-clippy', 'hello-bin-rustfmt' }
    assert hello() == 'CLI: Hello, Glaze!'
    manifest.write_text(manifest.read_text().replace('1.0.0', '1.0.1'))
    assert lock() != initial_lock
    bumped = plan('inactive dependency update')
    assert changed(edited, bumped) == {'side', 'side-clippy', 'side-rustfmt'}
    assert hello() == 'CLI: Hello, Glaze!'
    env['GLAZE_FEATURES'] = '["hello/side"]'
    enabled = plan('feature enabled')
    assert changed(bumped, enabled) == {'hello-lib', 'hello-bin', 'hello-lib-clippy', 'hello-bin-clippy'}
    assert hello() == '1.0.1 CLI: Hello, Glaze!'

{ pkgs, rustc ? pkgs.rustc }:
let
  source = builtins.toFile "glaze-driver-source" ''
    use std::env;
    use std::fs;
    use std::io::{self, Write};
    use std::os::unix::process::CommandExt;
    use std::path::{Component, Path, PathBuf};
    use std::process::{self, Command, Stdio};

    fn fail(message: impl AsRef<str>) -> ! {
        eprintln!("glaze: {}", message.as_ref());
        process::exit(1);
    }

    fn variable(value: &str) -> String {
        value.to_uppercase().replace('-', "_")
    }

    fn lines(name: &str) -> Vec<String> {
        env::var(name)
            .unwrap_or_default()
            .lines()
            .filter(|line| !line.is_empty())
            .map(str::to_string)
            .collect()
    }

    fn require(name: &str) -> String {
        env::var(name).unwrap_or_else(|_| fail(format!("missing environment variable {name}")))
    }

    fn quote_field(value: &str) -> String {
        let mut out = String::from("\"");
        for c in value.chars() {
            match c {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                other => out.push(other),
            }
        }
        out.push('"');
        out
    }

    fn status(command: &mut Command, what: &str) {
        match command.status() {
            Ok(status) if status.success() => {}
            Ok(status) => fail(format!("{what} exited with {status}")),
            Err(error) => fail(format!("failed to run {what}: {error}")),
        }
    }

    fn output(command: &mut Command, what: &str) -> String {
        match command.output() {
            Ok(result) if result.status.success() => {
                String::from_utf8_lossy(&result.stdout).into_owned()
            }
            Ok(result) => {
                let _ = io::stderr().write_all(&result.stderr);
                fail(format!("{what} exited with {}", result.status));
            }
            Err(error) => fail(format!("failed to run {what}: {error}")),
        }
    }

    fn touch(path: &Path) {
        fs::write(path, b"").unwrap_or_else(|error| fail(format!("touch {}: {error}", path.display())));
    }

    fn run_to_file(file: &Path, command: &mut Command, what: &str) {
        let handle = fs::File::create(file)
            .unwrap_or_else(|error| fail(format!("create {}: {error}", file.display())));
        command.stdout(Stdio::from(handle));
        match command.status() {
            Ok(status) if status.success() => {}
            Ok(status) => fail(format!("{what} exited with {status}")),
            Err(error) => fail(format!("failed to run {what}: {error}")),
        }
    }

    fn copy_tree(source: &Path, target: &Path) {
        fs::create_dir_all(target)
            .unwrap_or_else(|error| fail(format!("create {}: {error}", target.display())));
        let entries = fs::read_dir(source)
            .unwrap_or_else(|error| fail(format!("read {}: {error}", source.display())));
        for entry in entries {
            let entry = entry.unwrap_or_else(|error| fail(format!("read entry: {error}")));
            let path = entry.path();
            let destination = target.join(entry.file_name());
            let file_type = entry
                .file_type()
                .unwrap_or_else(|error| fail(format!("stat {}: {error}", path.display())));
            if file_type.is_dir() {
                copy_tree(&path, &destination);
            } else if file_type.is_file() {
                fs::copy(&path, &destination).unwrap_or_else(|error| {
                    fail(format!("copy {} to {}: {error}", path.display(), destination.display()))
                });
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = fs::set_permissions(&destination, fs::Permissions::from_mode(0o644));
                }
            } else if file_type.is_symlink() {
                let link = fs::read_link(&path)
                    .unwrap_or_else(|error| fail(format!("readlink {}: {error}", path.display())));
                std::os::unix::fs::symlink(link, &destination).unwrap_or_else(|error| {
                    fail(format!("symlink {}: {error}", destination.display()))
                });
            }
        }
    }

    fn capture_mode(args: &[String]) {
        let out = PathBuf::from(require("out"));
        let program = args.first().unwrap_or_else(|| fail("capture requires a program"));
        let handle = fs::File::create(&out)
            .unwrap_or_else(|error| fail(format!("create {}: {error}", out.display())));
        let result = Command::new(program).args(&args[1..]).stdout(Stdio::from(handle)).status();
        match result {
            Ok(status) if status.success() => {}
            Ok(status) => {
                if let Ok(text) = fs::read_to_string(&out) {
                    let _ = io::stderr().write_all(text.as_bytes());
                }
                process::exit(status.code().unwrap_or(1));
            }
            Err(error) => fail(format!("failed to run {program}: {error}")),
        }
    }

    fn expect_mode(args: &[String]) {
        let out = PathBuf::from(require("out"));
        let expected = require("GLAZE_EXPECTED");
        let program = args.first().unwrap_or_else(|| fail("expect requires a program"));
        let result = Command::new(program).args(&args[1..]).output();
        let result = match result {
            Ok(result) => result,
            Err(error) => fail(format!("failed to run {program}: {error}")),
        };
        let _ = io::stderr().write_all(&result.stderr);
        if !result.status.success() {
            fail(format!("{program} exited with {}", result.status));
        }
        let actual = String::from_utf8_lossy(&result.stdout);
        if actual.trim_end_matches('\n') == expected {
            touch(&out);
        } else {
            fail(format!("expected {expected:?}, got {actual:?}"));
        }
    }

    fn units_mode(args: &[String]) {
        let units_nix = args.first().unwrap_or_else(|| fail("units requires units.nix"));
        let nix_instantiate = args
            .get(1)
            .unwrap_or_else(|| fail("units requires nix-instantiate"));
        let out = PathBuf::from(require("out"));
        let manifests = PathBuf::from(require("GLAZE_MANIFESTS"));
        let manifest = PathBuf::from(require("GLAZE_MANIFEST"));
        let lock = env::var("GLAZE_LOCK").unwrap_or_default();
        let vendor = env::var("GLAZE_VENDOR").unwrap_or_default();
        let roots = env::var("GLAZE_ROOTS").unwrap_or_default();
        let feature_args: Vec<String> = env::var("GLAZE_FEATURE_ARGS")
            .unwrap_or_default()
            .lines()
            .filter(|line| !line.is_empty())
            .map(str::to_string)
            .collect();
        let build = env::var("TMPDIR")
            .map(PathBuf::from)
            .unwrap_or_else(|_| env::current_dir().unwrap_or_else(|_| PathBuf::from(".")));
        let workspace = build.join("workspace");
        if workspace.exists() {
            fs::remove_dir_all(&workspace)
                .unwrap_or_else(|error| fail(format!("remove {}: {error}", workspace.display())));
        }
        copy_tree(&manifests, &workspace);
        let manifest_target = workspace.join("Cargo.toml");
        fs::copy(&manifest, &manifest_target)
            .unwrap_or_else(|error| fail(format!("copy {}: {error}", manifest.display())));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&manifest_target, fs::Permissions::from_mode(0o644));
        }
        if !lock.is_empty() {
            if vendor.is_empty() {
                fail("GLAZE_VENDOR is required with a Cargo.lock");
            }
            let vendor = PathBuf::from(&vendor);
            fs::copy(vendor.join("Cargo.lock"), workspace.join("Cargo.lock"))
                .unwrap_or_else(|error| fail(format!("copy Cargo.lock: {error}")));
            copy_tree(&vendor.join(".cargo"), &workspace.join(".cargo"));
            std::os::unix::fs::symlink(&vendor, workspace.join("cargo-vendor-dir"))
                .unwrap_or_else(|error| fail(format!("symlink cargo-vendor-dir: {error}")));
        }
        for entry in roots.lines() {
            let entry = entry.trim();
            if entry.is_empty() {
                continue;
            }
            let relative = Path::new(entry);
            if relative.is_absolute()
                || relative.components().any(|part| matches!(part, Component::ParentDir))
                || matches!(
                    relative.file_name().and_then(|name| name.to_str()),
                    Some("Cargo.toml") | Some("Cargo.lock")
                )
            {
                fail(format!("Cargo: invalid workspace entry {entry}"));
            }
            let destination = workspace.join(relative);
            if let Some(parent) = destination.parent() {
                fs::create_dir_all(parent)
                    .unwrap_or_else(|error| fail(format!("create {}: {error}", parent.display())));
            }
            if !destination.exists() {
                fs::File::create(&destination)
                    .unwrap_or_else(|error| fail(format!("touch {}: {error}", destination.display())));
            }
        }
        let cargo_home = build.join("cargo-home");
        fs::create_dir_all(&cargo_home)
            .unwrap_or_else(|error| fail(format!("create {}: {error}", cargo_home.display())));
        let policy = if lock.is_empty() { "offline" } else { "frozen" };
        let metadata = workspace.join("metadata.json");
        let mut command = Command::new("cargo");
        command
            .args(["metadata", &format!("--{policy}"), "--format-version", "1"])
            .args(&feature_args)
            .current_dir(&workspace)
            .env("CARGO_HOME", &cargo_home);
        run_to_file(&metadata, &mut command, "cargo metadata");
        let graph = workspace.join("unit-graph.json");
        let mut command = Command::new("cargo");
        command
            .args([
                "build",
                "--workspace",
                "--release",
                &format!("--{policy}"),
                "-Z",
                "unstable-options",
                "--unit-graph",
            ])
            .args(&feature_args)
            .current_dir(&workspace)
            .env("CARGO_HOME", &cargo_home)
            .env("RUSTC_BOOTSTRAP", "1");
        run_to_file(&graph, &mut command, "cargo unit graph");
        let mut command = Command::new(nix_instantiate);
        command
            .args([
                "--eval",
                "--strict",
                "--json",
                "--option",
                "allow-import-from-derivation",
                "false",
                units_nix,
            ])
            .env("GLAZE_METADATA", &metadata)
            .env("GLAZE_GRAPH", &graph)
            .env("GLAZE_WORKSPACE", &workspace)
            .env("GLAZE_VENDOR", &vendor);
        run_to_file(&out, &mut command, "nix-instantiate units.nix");
    }

    struct Input {
        alias: String,
        kind: String,
        target: String,
        path: String,
    }

    fn inputs() -> Vec<Input> {
        lines("GLAZE_INPUTS")
            .into_iter()
            .map(|line| {
                let mut fields = line.splitn(4, '\t');
                let alias = fields.next().unwrap_or_default().to_string();
                let kind = fields.next().unwrap_or_default().to_string();
                let target = fields.next().unwrap_or_default().to_string();
                let path = fields
                    .next()
                    .unwrap_or_else(|| fail(format!("invalid input line {line:?}")))
                    .to_string();
                Input { alias, kind, target, path }
            })
            .collect()
    }

    fn directives_file() -> PathBuf {
        PathBuf::from(require("out")).join("directives")
    }

    fn write_directives(directives: &[(String, String)]) {
        let mut data = Vec::new();
        for (key, value) in directives {
            data.extend_from_slice(key.as_bytes());
            data.push(0);
            data.extend_from_slice(value.as_bytes());
            data.push(0);
        }
        fs::write(directives_file(), data).unwrap_or_else(|error| fail(format!("write directives: {error}")));
    }

    fn read_directives(path: &Path) -> Vec<(String, String)> {
        let data = fs::read(path.join("directives"))
            .unwrap_or_else(|error| fail(format!("read directives: {error}")));
        let fields: Vec<&[u8]> = data.split(|&byte| byte == 0).collect();
        let mut directives = Vec::new();
        let mut index = 0;
        while index + 1 < fields.len() {
            if fields[index].is_empty() && fields[index + 1].is_empty() {
                break;
            }
            directives.push((
                String::from_utf8_lossy(fields[index]).into_owned(),
                String::from_utf8_lossy(fields[index + 1]).into_owned(),
            ));
            index += 2;
        }
        directives
    }

    fn run_script(out: &Path, host: &str, opt: &str, features: &[String]) {
        let generated = out.join("generated");
        fs::create_dir_all(&generated)
            .unwrap_or_else(|error| fail(format!("create OUT_DIR: {error}")));
        env::set_var("OUT_DIR", &generated);
        env::set_var("HOST", host);
        env::set_var("TARGET", host);
        env::set_var("PROFILE", "release");
        env::set_var("OPT_LEVEL", opt);
        env::set_var("DEBUG", "false");
        env::set_var("RUSTC", "rustc");
        env::set_var("NUM_JOBS", "1");
        env::set_var("CARGO_ENCODED_RUSTFLAGS", "");
        for feature in features {
            env::set_var(format!("CARGO_FEATURE_{}", variable(feature)), "1");
        }
        let cfg = output(Command::new("rustc").args(["--print", "cfg"]), "rustc --print cfg");
        for line in cfg.lines() {
            let (key, value) = match line.split_once('=') {
                Some((key, value)) => (key, value.trim_matches('"')),
                None => (line, ""),
            };
            let env_key = format!("CARGO_CFG_{}", variable(key));
            let joined = match env::var(&env_key).ok().filter(|value| !value.is_empty()) {
                Some(existing) if !value.is_empty() => format!("{existing},{value}"),
                Some(existing) => existing,
                None => value.to_string(),
            };
            env::set_var(env_key, joined);
        }
        let script = inputs()
            .into_iter()
            .find(|input| input.kind == "custom-build")
            .unwrap_or_else(|| fail("run-custom-build has no custom-build input"));
        let executable = Path::new(&script.path).join("bin/build-script");
        let result = Command::new(&executable).output();
        let result = match result {
            Ok(result) => result,
            Err(error) => fail(format!("run build script: {error}")),
        };
        let _ = io::stderr().write_all(&result.stderr);
        if !result.status.success() {
            fail(format!("build script exited with {}", result.status));
        }
        let text = String::from_utf8_lossy(&result.stdout);
        let mut directives = Vec::new();
        for line in text.lines() {
            let Some(rest) = line.strip_prefix("cargo:") else { continue };
            let rest = rest.trim_start_matches(':');
            let (key, value) = rest.split_once('=').unwrap_or((rest, ""));
            if key == "warning" || key == "error" {
                eprintln!("{value}");
                if key == "error" {
                    process::exit(1);
                }
            } else if key.starts_with("rustc-") {
                directives.push((key.to_string(), value.to_string()));
            }
        }
        write_directives(&directives);
    }

    fn script_flags(path: &Path) -> Vec<String> {
        env::set_var("OUT_DIR", path.join("generated"));
        let mut flags = Vec::new();
        for (key, value) in read_directives(path) {
            match key.as_str() {
                "rustc-env" => {
                    let (name, value) = value
                        .split_once('=')
                        .unwrap_or_else(|| fail(format!("invalid rustc-env directive {value:?}")));
                    env::set_var(name, value);
                }
                "rustc-cfg" => flags.extend(["--cfg".to_string(), value]),
                "rustc-check-cfg" => flags.extend(["--check-cfg".to_string(), value]),
                "rustc-link-search" => flags.extend(["-L".to_string(), value]),
                "rustc-link-lib" => flags.extend(["-l".to_string(), value]),
                "rustc-link-arg" => flags.extend(["-C".to_string(), format!("link-arg={value}")]),
                other => fail(format!("unsupported build script directive {other}")),
            }
        }
        flags
    }

    fn compile_mode() {
        let out = PathBuf::from(require("out"));
        let src = require("src");
        env::set_current_dir(&src).unwrap_or_else(|error| fail(format!("chdir {src}: {error}")));
        let action = require("GLAZE_ACTION");
        let edition = require("GLAZE_EDITION");
        let root = require("GLAZE_ROOT");
        if action == "rustfmt" {
            status(
                Command::new("rustfmt").args(["--check", "--edition", &edition, &root]),
                "rustfmt",
            );
            touch(&out);
            return;
        }

        let kind = require("GLAZE_KIND");
        let package = require("GLAZE_PACKAGE");
        let target = require("GLAZE_TARGET");
        let version = require("GLAZE_VERSION");
        let opt = require("GLAZE_OPT");
        let debug = require("GLAZE_DEBUG") == "true";
        let external = require("GLAZE_EXTERNAL") == "true";
        let metadata = require("GLAZE_METADATA");
        let extension = require("GLAZE_EXTENSION");
        let host = require("GLAZE_HOST");
        let declared_features = lines("GLAZE_DECLARED_FEATURES");
        let features = lines("GLAZE_FEATURES");
        let libraries = lines("GLAZE_LIBRARIES");
        let name = target.replace('-', "_");

        let without_build = version.split('+').next().unwrap_or(&version);
        let core = without_build.split('-').next().unwrap_or(without_build);
        let parts: Vec<&str> = core.split('.').collect();
        let major = parts.first().copied().unwrap_or("");
        let minor = parts.get(1).copied().unwrap_or("");
        let patch = parts.get(2).copied().unwrap_or("");
        let pre = without_build.split_once('-').map(|(_, pre)| pre).unwrap_or("");
        env::set_var("CARGO_PKG_NAME", &package);
        env::set_var("CARGO_PKG_VERSION", &version);
        env::set_var("CARGO_MANIFEST_DIR", &src);
        env::set_var("CARGO_PKG_VERSION_MAJOR", major);
        env::set_var("CARGO_PKG_VERSION_MINOR", minor);
        env::set_var("CARGO_PKG_VERSION_PATCH", patch);
        env::set_var("CARGO_PKG_VERSION_PRE", pre);
        env::set_var("CARGO_CRATE_NAME", &name);
        if kind == "bin" {
            env::set_var("CARGO_BIN_NAME", &target);
        }

        if kind == "run-custom-build" {
            run_script(&out, &host, &opt, &features);
            return;
        }

        let crate_type = match kind.as_str() {
            "lib" => "rlib",
            "custom-build" => "bin",
            other => other,
        };
        let artifact = match kind.as_str() {
            "lib" => format!("lib/lib{name}.rlib"),
            "proc-macro" => format!("lib/lib{name}{extension}"),
            "bin" => format!("bin/{name}"),
            "custom-build" => "bin/build-script".to_string(),
            other => fail(format!("unsupported crate kind {other}")),
        };
        let mut args: Vec<String> = vec![
            "--crate-name".into(),
            name.clone(),
            "--crate-type".into(),
            crate_type.into(),
            "--edition".into(),
            edition,
            "-C".into(),
            format!("metadata={metadata}"),
            "-C".into(),
            format!("opt-level={opt}"),
            "-C".into(),
            format!("debug-assertions={}", if debug { "yes" } else { "no" }),
            "--remap-path-prefix".into(),
            format!("{src}=."),
        ];
        if kind == "proc-macro" {
            args.extend(["--extern".into(), "proc_macro".into()]);
        }
        for feature in &features {
            args.extend(["--cfg".into(), format!("feature={}", quote_field(feature))]);
        }
        let deps = inputs();
        for dep in &deps {
            if dep.kind == "run-custom-build" {
                args.extend(script_flags(Path::new(&dep.path)));
            } else {
                let suffix = if dep.kind == "proc-macro" { &extension } else { ".rlib" };
                let lib = dep.target.replace('-', "_");
                args.extend([
                    "--extern".into(),
                    format!("{}={}/lib/lib{lib}{suffix}", dep.alias, dep.path),
                ]);
            }
        }
        if external {
            args.extend(["--cap-lints".into(), "allow".into()]);
        }
        if args.iter().any(|arg| arg == "--check-cfg") {
            let values: Vec<String> = declared_features.iter().map(|f| quote_field(f)).collect();
            args.extend([
                "--check-cfg".into(),
                format!("cfg(feature, values({}))", values.join(",")),
            ]);
        }
        for library in &libraries {
            args.extend(["-L".into(), format!("dependency={library}")]);
        }
        if action == "clippy" {
            let sysroot = output(Command::new("rustc").args(["--print", "sysroot"]), "rustc --print sysroot");
            let check = env::temp_dir().join("check.rmeta");
            status(
                Command::new("clippy-driver")
                    .arg("--sysroot")
                    .arg(sysroot.trim())
                    .args(&args)
                    .args(["-D", "warnings", "--emit=metadata", "-o"])
                    .arg(&check)
                    .arg(&root),
                "clippy-driver",
            );
            touch(&out);
        } else {
            let artifact_path = out.join(&artifact);
            if let Some(parent) = artifact_path.parent() {
                fs::create_dir_all(parent)
                    .unwrap_or_else(|error| fail(format!("create {}: {error}", parent.display())));
            }
            let error = Command::new("rustc")
                .args(&args)
                .arg("-o")
                .arg(&artifact_path)
                .arg(&root)
                .exec();
            fail(format!("failed to run rustc: {error}"));
        }
    }

    fn main() {
        let args: Vec<String> = env::args().collect();
        match args.get(1).map(String::as_str) {
            Some("units") => units_mode(&args[2..]),
            Some("capture") => capture_mode(&args[2..]),
            Some("expect") => expect_mode(&args[2..]),
            Some("compile") | None => compile_mode(),
            Some(other) => fail(format!("unknown driver mode {other}")),
        }
    }
  '';
in derivation {
  name = "glaze-driver";
  system = pkgs.stdenv.buildPlatform.system;
  builder = "${rustc}/bin/rustc";
  args = [ "--edition" "2021" "-O" source "-o" (builtins.placeholder "out") ];
  PATH = "${pkgs.stdenv.cc}/bin:${pkgs.coreutils}/bin";
}

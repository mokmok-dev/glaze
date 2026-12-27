# Glaze

Glaze は Rust のターゲットをそれぞれ独立した Nix derivation としてビルドします。Glaze 自身の flake inputs はゼロです。利用側で nixpkgs と Rust を選び、`flake.lock` をコミットしてください。

## flake-parts で試す

[examples/cargo-workspace](examples/cargo-workspace) では、`crates/hello/src/` に `lib.rs` と `main.rs` が同居します。`hello-bin` は同じパッケージの `hello-lib` を呼び出し、`hello-lib` は別パッケージの `greeting` を使います。

```sh
cd examples/cargo-workspace
nix run . -- Glaze        # Hello, Glaze!
nix build .#hello-lib     # greeting と hello のライブラリをビルド
nix build .#hello-bin     # 上記を再利用して CLI をビルド
nix flake check           # 各クレートの Clippy・rustfmt と CLI の出力を検証
nix develop -c cargo run --locked -p hello -- Glaze
```

## クレートごとのチェック

flake-parts の `perSystem` で `checks = ws.checks;` を公開すると、各ターゲットに `<名前>-clippy` と `<名前>-rustfmt` が生成されます。個別に実行する場合は、例のディレクトリで次のように指定します。

```sh
nix build .#checks.x86_64-linux.hello-lib-clippy
nix build .#checks.x86_64-linux.hello-lib-rustfmt
nix build .#checks.x86_64-linux.hello-bin-clippy
nix build .#checks.x86_64-linux.hello-bin-rustfmt
```

Clippy はビルドと同じ依存ライブラリを使い、警告もエラーとして扱います。rustfmt はクレートルートからモジュールをたどり、整形せずに検査します。依存先だけの変更では rustfmt は再実行されません。

既定のツールは `pkgs.clippy` と `pkgs.rustfmt` です。rust-overlay の場合はバージョンを揃えるため、`clippy` と `rustfmt` を含むツールチェーンを `mkWorkspace` の `rustc`・`clippy`・`rustfmt` にそれぞれ指定してください。

## Cargo ワークスペースを読み込む

```nix
# Cargo.toml と、存在すれば Cargo.lock を自動検出
ws = glaze.lib.mkWorkspace { inherit pkgs; src = ./.; };

# ファイルを明示する場合（パース済みの属性セットも指定可能）
explicit = glaze.lib.mkWorkspace {
  inherit pkgs;
  cargoToml = ./Cargo.toml;
  cargoLock = ./Cargo.lock;
};

# Cargo が解決したターゲットと依存を利用する場合
resolved = glaze.lib.mkWorkspace {
  inherit pkgs;
  src = ./.;
  cargoMetadata = ./metadata.json;
};
```

`cargo metadata --locked --format-version 1 > metadata.json` で JSON を生成し、Git ベースの flake では入力ファイルを `git add` してください。JSON 内の絶対パスは `workspace_root` を基準に `src` へ読み替えます。Nix 評価中の Cargo 実行や IFD は不要です。`cargoMetadata` は `builtins.fromJSON` の結果でも指定できます。マニフェストを属性セットで渡す場合は `src` も指定してください。

- TOML モードでは単一 package、workspace members（`crates/*` 形式を含む）、path 依存、workspace 継承、依存の別名、`src/lib.rs`・`src/main.rs` と明示的なターゲットを読み取ります。`src/bin/` の自動検出や解決済み features が必要なら metadata を指定してください。
- metadata モードでは `resolve.nodes` の通常依存と features を使用します。`--no-deps` の場合は各 package の通常依存宣言を参照します。
- `Cargo.lock` はローカル package の名前・バージョン・通常依存の記載を検査します。dev/build 依存をビルドグラフには追加しません。完全な整合性検証には Cargo の `--locked` を使ってください。
- 現在の対象はローカル Rust クレートです。registry/git 依存の取得、build.rs、proc-macro、プラットフォーム別依存は未対応です。Rust のクレート名では `-` を `_` に置換します。

### 同じパッケージに lib と bin がある場合

`demo` に `src/lib.rs` と `src/main.rs` があると、次の出力が自動生成されます。lib または bin だけの場合は従来どおり接尾辞なしです。

| package | checks | 成果物 |
| --- | --- | --- |
| `demo-lib` | `demo-lib-clippy`, `demo-lib-rustfmt` | `lib/libdemo.rlib` |
| `demo-bin` | `demo-bin-clippy`, `demo-bin-rustfmt` | `bin/demo` |

`demo-bin` と他のクレートは `demo-lib` に依存します。各ターゲットの入力はルートファイルの親ディレクトリから他のエントリーポイントを除いたものです。`main.rs` だけを編集した場合は `demo-bin` とそのチェックだけが変わります。その他の共通ディレクトリ内のファイルは両方の入力に残るため、片方だけで使うモジュールでも両方の再ビルドが発生し得ます。

## ターゲットを手動で指定する例

```nix
{
  inputs = {
    glaze.url = "github:mokmok-dev/glaze";
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };
  outputs = { glaze, nixpkgs, rust-overlay, ... }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; overlays = [ rust-overlay.overlays.default ]; };
      ws = glaze.lib.mkWorkspace {
        inherit pkgs;
        rustc = pkgs.rust-bin.stable.latest.minimal;
        targets = {
          greeting.src = ./greeting/src; # lib.rs
          hello = {
            type = "bin";
            src = ./hello/src; # main.rs から greeting::... を参照
            deps = [ "greeting" ];
          };
        };
      };
    in {
      packages.${system} = ws.packages;
      lib = { inherit (ws) deps rdeps; };
    };
}
```

```sh
nix build .#hello
./result/bin/hello
nix eval --json .#lib.deps --apply 'f: f "hello"'
nix eval --json .#lib.rdeps --apply 'f: f "greeting"'
```

- `rustc` の既定値は `pkgs.rustc`。別 flake の `bin/rustc` を含むツールチェーンも指定できます。
- ターゲット名は Rust のクレート名です。`type` は `lib`（既定）か `bin`。`root` は `src` からの相対パス（既定 `lib.rs` / `main.rs`）、`edition` は既定 `"2021"` です。別 flake のソースも `src` に指定できます。
- `deps` に直接依存するライブラリを列挙します。直接依存だけを `--extern` で公開し、推移依存は `-L dependency` で解決します。`targets` を指定した場合は Cargo ファイルを読みません。
- `glaze.lib.graph targets` だけでも照会できます。`direct` は直接依存の属性セット、`deps` / `rdeps` は起点自身を含む推移閉包を名前順で返す関数です。

## 再ビルドの境界

`src` にはターゲット専用のディレクトリを渡してください。中の未使用ファイルの変更も入力変更になります。ソースだけが変わった場合、ビルドキーが変わるのはそのターゲットと逆依存先です。Nix は要求されたターゲットの依存閉包だけを実体化します。共有依存は同一 derivation になり、出力がストアかバイナリキャッシュに残っている限り再コンパイルは不要です。GC 後のキャッシュミスやツールチェーン変更時は再ビルドされます。

ビルドは rustc の増分キャッシュを共有せず、ソースパスを正規化します。入力の固定だけでは、任意のツールチェーンやコードのバイト単位の再現性は保証できません。`nix build .#hello --rebuild` で既存出力と比較できます。

## 開発時の検証

リポジトリ直下で実行します。テスト用の nixpkgs はローカルの flake registry から渡します。

```sh
nix flake check
bash tests/check.sh
```

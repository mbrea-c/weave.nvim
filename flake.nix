{
  description = "weave — an ACP (Agent Client Protocol) client for Neovim, built on fibrous";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # The UI framework. A pinned flake input like any other: changes in the
    # sibling checkout are invisible until commit + push + `nix flake update
    # fibrous`. For day-to-day development every entry point below honors
    # FIBROUS_PATH (the Makefile defaults it to ../fibrous.nvim), so `make
    # test` / `make demo` always see the working tree.
    fibrous.url = "github:mbrea-c/fibrous.nvim";
  };

  outputs =
    {
      self,
      nixpkgs,
      fibrous,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs { inherit system; }));
    in
    {
      # The plugin itself, packaged the standard nixpkgs way. fibrous is its UI
      # framework — a peer plugin, not vendored — declared as a `dependencies`
      # so any plugin manager that flattens vim-plugin deps (home-manager's
      # neovim module, nixvim, lazy-via-nixpkgs, …) pulls it onto the runtimepath
      # automatically when you add weave. Consumers need only THIS input; they
      # get weave's own pinned fibrous, no version skew.
      packages = forAllSystems (
        pkgs:
        let
          # External binaries weave shells out to at RUNTIME. A vim plugin has
          # no wrapper to put them on PATH, so they cannot be plain
          # buildInputs; they are exposed here for consumers to splice into
          # whatever puts programs in front of Neovim (home-manager's
          # `extraPackages`, nixvim's `extraPackages`, `environment.systemPackages`).
          #
          #   ripgrep     the `grep` / `glob` MCP tools (weave.tools.search).
          #               Absent, grep errors and glob falls back to a slower
          #               vim.fs walk.
          #   bubblewrap  the sandbox backend (weave.sandbox). Absent, every
          #               configured profile degrades to "off" with a warning
          #               and the agent runs unconfined.
          #
          # Both are also resolvable by absolute path from config
          # (`tools.ripgrep_path`), which is what a Nix-wrapped Neovim usually
          # wants: its PATH is not the user's PATH.
          #
          # bubblewrap's meta.platforms is Linux-only, so it is spliced in
          # per-system rather than listed unconditionally: on darwin the
          # derivation refuses to instantiate ("not supported on
          # aarch64-darwin"), which takes down every consumer that splices
          # these into a real package set. macOS gets the same
          # degrade-to-"off" path as a Linux box with no bwrap installed.
          runtimeDeps = [
            pkgs.ripgrep
          ]
          ++ pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.bubblewrap;
        in
        rec {
          default = weave;
          weave = pkgs.lib.makeOverridable (
            { withRustMarkdown ? false }:
            pkgs.vimUtils.buildVimPlugin {
              pname = "weave";
              version = self.shortRev or self.dirtyShortRev or "dev";
              src = self;
              dependencies = [
                (if withRustMarkdown then
                  fibrous.packages.${pkgs.stdenv.hostPlatform.system}.fibrous-rust-markdown
                else fibrous.packages.${pkgs.stdenv.hostPlatform.system}.default)
              ];
              passthru = { inherit runtimeDeps withRustMarkdown; };
              postInstall = ''
                mkdir -p "$out/bin"
                for tool in ${fibrous.packages.${pkgs.stdenv.hostPlatform.system}.typeset-tools}/bin/*; do
                  ln -s "$tool" "$out/bin/"
                done
              '';
              doCheck = false;
            }
          ) { };
          weave-rust-markdown = weave.override { withRustMarkdown = true; };
        }
      );

      # Runnable entry points, all against the flake's own snapshot of the
      # source (commit/stage changes to see them; use `make ...` against the
      # working tree during development):
      #   nix run .#test [-- tests/acp/load_spec.lua]   the suite / one spec
      #   nix run .#bench                               benchmarks (BENCH_N=…)
      #   nix run .#demo                                the UI in a clean nvim
      #   nix run .#demo-constrained [-- BPS]           same, throttled pty
      # `nix run .` (default) opens the demo.
      apps = forAllSystems (
        pkgs:
        let
          appWith = extraInputs: name: text: {
            type = "app";
            program = pkgs.lib.getExe (
              pkgs.writeShellApplication {
                inherit name text;
                # ripgrep and bubblewrap are weave's runtime binaries (see
                # packages.weave.passthru.runtimeDeps): every entry point below
                # gets them, so the search tools and the sandbox behave the
                # same under `nix run` as they do on a dev machine. bubblewrap
                # is Linux-only, hence the same per-system splice as there.
                runtimeInputs = [
                  pkgs.neovim
                  pkgs.ripgrep
                ]
                ++ pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.bubblewrap
                ++ extraInputs;
              }
            );
          };
          app = appWith [ ];
        in
        rec {
          default = demo;
          test = app "weave-test" ''
            export FIBROUS_PATH="''${FIBROUS_PATH:-${fibrous}}"
            cd ${self}
            exec nvim --headless -u NONE -i NONE -l tests/run.lua "$@"
          '';
          bench = app "weave-bench" ''
            export FIBROUS_PATH="''${FIBROUS_PATH:-${fibrous}}"
            cd ${self}
            exec nvim --headless -u NONE -i NONE -l bench/run.lua "$@"
          '';
          # Terminal-draw throughput (bytes to a real pty per frame — the tmux+ssh
          # cost, highlight repaints included) via fibrous's shared harness. Spawns
          # child nvim TUIs; kept separate from the CPU benches.
          bench-term = app "weave-bench-term" ''
            export FIBROUS_PATH="''${FIBROUS_PATH:-${fibrous}}"
            cd ${self}
            exec nvim --headless -u NONE -i NONE -l bench/term.lua "$@"
          '';
          # Realistic full-panel pty draw: the real panel against a scripted async
          # agent, prompts streaming — the composed-screen cost the isolated benches
          # miss. BENCH_TRANSCRIPT seeds a long session to measure per-turn at scale.
          bench-panel-term = app "weave-bench-panel-term" ''
            export FIBROUS_PATH="''${FIBROUS_PATH:-${fibrous}}"
            cd ${self}
            exec nvim --headless -u NONE -i NONE -l bench/panel_term.lua "$@"
          '';
          bench-visibility = appWith [ pkgs.python3 pkgs.gnumake ] "weave-bench-visibility" ''
            export FIBROUS_PATH="''${FIBROUS_PATH:-${fibrous}}"
            export NVIM_BIN=${pkgs.lib.getExe pkgs.neovim}
            cd ${self}
            exec make bench-visibility ARGS="$*"
          '';
          demo = app "weave-demo" ''
            export FIBROUS_PATH="''${FIBROUS_PATH:-${fibrous}}"
            exec nvim --clean -u ${self}/demo/init.lua
          '';
          # The same demo through a bandwidth-throttled pty: nvim runs inside a
          # pty whose output is capped at N bytes/sec (first argument, default
          # 9600, about a shabby ssh-over-cellular link). On a local terminal
          # even a full-screen repaint flushes in microseconds, so
          # per-keystroke redraw storms are invisible; here a few-KB repaint
          # costs a visible fraction of a second while row-local damage stays
          # instant. The throttle is a purpose-built relay (demo/slowpty.py)
          # rather than `script | pv`, so nvim feels real backpressure and lag
          # stays bounded instead of queueing up stale frames; input is never
          # throttled (the slow direction of a remote session is the downlink).
          demo-constrained = appWith [ pkgs.python3 ] "weave-demo-constrained" ''
            export FIBROUS_PATH="''${FIBROUS_PATH:-${fibrous}}"
            exec python3 ${self}/demo/slowpty.py "''${1:-9600}" nvim --clean -u ${self}/demo/init.lua
          '';
        }
      );

      # `nix develop` drops you into a shell with the tools used for development:
      # neovim (the test host + target), make, the Lua language server (LuaCATS
      # type checking), and stylua (formatting).
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.neovim
            pkgs.gnumake
            pkgs.lua-language-server
            pkgs.stylua
          ];
        };
      });

      # `nix flake check` runs the full test suite in the build sandbox, in a
      # fully isolated headless Neovim (no user config, no plugins), against
      # the PINNED fibrous.
      checks = forAllSystems (pkgs: {
        typeset = pkgs.runCommandLocal "weave-typeset-preview" {
          nativeBuildInputs = [ pkgs.neovim (pkgs.python3.withPackages (ps: [ ps.pillow ])) ];
        } ''
          export HOME="$TMPDIR"
          export FIBROUS_PATH=${fibrous}
          export FIBROUS_TYPESET_TOOLS=${fibrous.packages.${pkgs.stdenv.hostPlatform.system}.typeset-tools}
          cd ${self}
          nvim --headless -u NONE -i NONE -l tests/typeset_preview.lua
          touch "$out"
        '';
        tests =
          pkgs.runCommandLocal "weave-tests"
            {
              # ripgrep is here so the search-tool specs run their real-rg
              # integration path rather than skipping it. bubblewrap is NOT:
              # the sandbox specs are argv assertions, and a build sandbox
              # cannot nest bwrap anyway.
              nativeBuildInputs = [
                pkgs.neovim
                pkgs.gnumake
                pkgs.ripgrep
              ];
            }
            ''
              cp -r ${self}/. work && chmod -R +w work && cd work
              export HOME="$TMPDIR"
              export FIBROUS_PATH=${fibrous}
              make test
              touch "$out"
            '';
      });
    };
}

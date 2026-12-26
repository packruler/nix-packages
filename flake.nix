{
  description = "Nix packages shared by packruler's NixOS hosts and container images";

  # Used only for this repo's own checks and `nix build`. Consumers apply
  # overlays.default to their own nixpkgs instead -- see ./overlay.nix.
  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        # claude-code is unfree; orca-ide is MIT.
        config.allowUnfree = true;
        overlays = [ self.overlays.default ];
      };

      # The configuration packruler/containers' orca-runner image uses. Built
      # here too so a change that only breaks the headless variant fails in
      # this repo rather than in the image build.
      orca-ide-headless = pkgs.orca-ide.override {
        electronFlags = [ "--no-sandbox" ];
        extraEnv.LIBGL_ALWAYS_SOFTWARE = "1";
        withOrcaAlias = true;
      };
    in
    {
      overlays.default = import ./overlay.nix;

      packages.${system} = {
        inherit (pkgs) claude-code orca-ide;
        inherit orca-ide-headless;
      };

      checks.${system} = {
        inherit (pkgs) claude-code orca-ide;
        inherit orca-ide-headless;

        # The two properties the headless variant exists for, asserted on the
        # built output: the CLI shim hands app launches to the launcher, and
        # the launcher carries --no-sandbox. Either one missing is a pod that
        # crash-loops on Chromium's sandbox.
        orca-ide-headless-layout = pkgs.runCommand "orca-ide-headless-layout" { } ''
          shim=${orca-ide-headless}/opt/Orca/resources/bin/orca-ide
          launcher=${orca-ide-headless}/libexec/orca-ide/orca-ide
          grep -F 'ORCA_APP_EXECUTABLE="''${ORCA_APP_EXECUTABLE:-${orca-ide-headless}/libexec/orca-ide/orca-ide}"' $shim
          grep -F -- '--no-sandbox' $launcher
          grep -F 'LIBGL_ALWAYS_SOFTWARE' $launcher
          test "$(readlink ${orca-ide-headless}/bin/orca)" = orca-ide
          touch $out
        '';

        # envFiles must source the file at runtime and still start claude-code.
        # The path is fixed at build time, so the test writes to a known
        # sandbox path and traces the front script to see the file get sourced.
        claude-code-env-files =
          let
            envFile = "/tmp/claude-code-env-files-check.env";
            claude-code = pkgs.claude-code.override { envFiles = [ envFile ]; };
          in
          pkgs.runCommand "claude-code-env-files" { } ''
            export HOME=$TMPDIR
            ${claude-code}/bin/claude --version
            echo 'CLAUDE_CODE_ENV_FILES_CHECK=1' > ${envFile}
            ${pkgs.bash}/bin/bash -x ${claude-code}/bin/claude --version 2> trace
            grep -F '. ${envFile}' trace
            touch $out
          '';

        # settingsFile must be passed as `--settings` only while the file is
        # readable: claude refuses to start with a missing `--settings` path,
        # so the first run (no file yet) must still succeed without the flag.
        claude-code-settings-file =
          let
            settingsFile = "/tmp/claude-code-settings-file-check.json";
            claude-code = pkgs.claude-code.override { inherit settingsFile; };
          in
          pkgs.runCommand "claude-code-settings-file" { } ''
            export HOME=$TMPDIR
            rm -f ${settingsFile}
            ${pkgs.bash}/bin/bash -x ${claude-code}/bin/claude --version 2> trace-absent
            if grep -F -- '--settings' trace-absent; then
              echo "passed --settings for a file that does not exist" >&2
              exit 1
            fi
            echo '{}' > ${settingsFile}
            ${pkgs.bash}/bin/bash -x ${claude-code}/bin/claude --version 2> trace-present
            grep -F -- '--settings ${settingsFile} --version' trace-present
            touch $out
          '';

        # claude honours only the last `--settings`, so the wrapper must fold a
        # caller's flag into settingsFile and pass exactly one. The stub prints
        # the arguments claude would get.
        claude-code-settings-merge =
          let
            settingsFile = "/tmp/claude-code-settings-merge-check.json";
            claude-code = pkgs.claude-code.override { inherit settingsFile; };
          in
          pkgs.runCommand "claude-code-settings-merge" { nativeBuildInputs = [ pkgs.jq ]; } ''
            export HOME=$TMPDIR
            printf '#!%s\nprintf "%%s\\n" "$@"\n' ${pkgs.runtimeShell} > stub
            chmod +x stub
            sed "s|${claude-code}/bin/.claude-env-wrapped|$PWD/stub|" ${claude-code}/bin/claude > claude
            chmod +x claude
            grep -F "$PWD/stub" claude

            echo '{"env":{"A":"1","B":"1"},"permissions":{"deny":["x"]},"fastMode":true}' > ${settingsFile}
            caller='{"env":{"B":"2"},"permissions":{"deny":["x","y"]},"fastMode":false}'
            want='{"env":{"A":"1","B":"2"},"permissions":{"deny":["x","y"]},"fastMode":false}'
            echo "$caller" > caller.json

            check() {
              ./claude "$@" > args
              test "$(grep -c -- '^--settings' args)" = 1
              jq -e --argjson want "$want" '. == $want' "$(sed -n 2p args)"
              printf '%s\n' -p 'two words' > want-rest
              tail -n +3 args | diff want-rest -
            }
            check --settings "$caller" -p 'two words'
            check -p --settings="$caller" 'two words'
            check -p 'two words' --settings "$PWD/caller.json"
            check --settings '{"fastMode":true}' -p 'two words' --settings "$caller"

            # After `--` nothing is a flag.
            ./claude -p -- --settings x > args
            printf '%s\n' --settings ${settingsFile} -p -- --settings x | diff - args

            # Unusable caller settings: pass everything on so claude reports it.
            ./claude --settings '{bad' -p > args 2> err
            printf '%s\n' --settings ${settingsFile} --settings '{bad' -p | diff - args
            grep -F 'could not merge' err
            touch $out
          '';

        formatting = pkgs.runCommand "formatting" { nativeBuildInputs = [ pkgs.nixfmt-tree ]; } ''
          cp -r ${self} src
          chmod -R u+w src
          cd src
          HOME=$TMPDIR treefmt --ci
          touch $out
        '';
      };

      formatter.${system} = pkgs.nixfmt-tree;
    };
}

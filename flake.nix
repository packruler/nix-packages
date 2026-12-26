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

        # claude honours only the last `--settings`, so the wrapper must replace a
        # caller's value with one that also holds settingsFile, and leave every
        # other argument where it was. The stub prints the arguments claude gets.
        claude-code-settings-merge =
          let
            settingsFile = "/tmp/claude-code-settings-merge-check/profile.json";
            claude-code = pkgs.claude-code.override { inherit settingsFile; };
          in
          pkgs.runCommand "claude-code-settings-merge" { nativeBuildInputs = [ pkgs.jq ]; } ''
            export HOME=$TMPDIR
            cache=$HOME/.cache/claude-code-wrapper
            printf '#!%s\nprintf "%%s\\n" "$@"\n' ${pkgs.runtimeShell} > stub
            chmod +x stub
            sed "s|${claude-code}/bin/.claude-env-wrapped|$PWD/stub|" ${claude-code}/bin/claude > claude
            chmod +x claude
            grep -F "$PWD/stub" claude

            mkdir -p ${dirOf settingsFile} sub
            cat > ${settingsFile} <<'JSON'
            {"env":{"A":"1","B":"1"},"fastMode":true,"fallbackModel":["p"],
             "permissions":{"deny":["x","Read(/s/**)","Read(//abs)","Bash(/bin/x)"]}}
            JSON
            caller='{"env":{"B":"2"},"fastMode":false,"fallbackModel":["c"],"permissions":{"deny":["x","Edit(/d)"]}}'
            echo "$caller" > sub/caller.json

            # expect <dir the caller's rules anchor to> <args...>: MERGED marks the
            # value the wrapper must replace.
            expect() {
              local dir=$1 merged
              shift
              merged=$(grep -oE "$cache/[0-9a-f]{64}\.json" args)
              test "$(printf '%s\n' "$merged" | wc -l)" = 1
              printf '%s\n' --settings ${settingsFile} "''${@/MERGED/$merged}" | diff - args
              test "$(stat -c %a "$merged")" = 600
              jq -e --arg dir "$dir" '. == {
                env: {A: "1", B: "2"}, fastMode: false, fallbackModel: ["c"],
                permissions: {deny: ["x", "Read(/${dirOf settingsFile}/s/**)", "Read(//abs)", "Bash(/bin/x)", "Edit(/\($dir)/d)"]}
              }' "$merged"
            }
            ./claude --mcp-config m.json --settings "$caller" 'two words' > args
            expect "$PWD" --mcp-config m.json --settings MERGED 'two words'
            ./claude -p --settings="$caller" 'two words' > args
            expect "$PWD" -p --settings=MERGED 'two words'
            CDPATH=$PWD ./claude -p --settings sub/caller.json > args
            expect "$PWD/sub" -p --settings MERGED
            ./claude --settings '{"fastMode":true}' -p --settings "$caller" > args
            expect "$PWD" --settings '{"fastMode":true}' -p --settings MERGED
            PATH=/nonexistent ./claude --settings "$caller" > args
            expect "$PWD" --settings MERGED

            # Nothing to merge: only the profile is added.
            same() {
              timeout 20 ./claude "$@" > args 2> err
              printf '%s\n' --settings ${settingsFile} "$@" | diff - args
            }
            same -p 'two words'
            test ! -s err
            same -p -- --settings x
            test ! -s err
            same -p --settings
            test ! -s err

            # A value that cannot be merged goes through unchanged, so claude
            # reports it, and leaves nothing behind.
            touch empty.json
            for bad in '{bad' '{"a":1} {"b":2}' '[]' empty.json absent.json ""; do
              same --settings "$bad" -p
              grep -F 'could not merge' err
            done
            XDG_CACHE_HOME=$PWD/stub same --settings "$caller" -p
            grep -F 'could not merge' err
            test -z "$(find "$cache" -name '.tmp.*')"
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

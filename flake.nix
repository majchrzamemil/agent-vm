{
  description = "agent-vm: coding-agent sandboxes on nix-vm microVMs (non-NixOS Linux host)";

  inputs = {
    nix-vm.url = "github:majchrzamemil/nix-vm";
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    home-manager.url = "github:nix-community/home-manager/release-26.05";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";
    microvm.url = "github:microvm-nix/microvm.nix";
    microvm.inputs.nixpkgs.follows = "nixpkgs";
    nix-vm.inputs.nixpkgs.follows = "nixpkgs";
    nix-vm.inputs.home-manager.follows = "home-manager";
    nix-vm.inputs.microvm.follows = "microvm";
  };

  outputs =
    inputs@{ nix-vm, ... }:
    {
      # Called from the config flake `agent-vm setup` writes; returns the fleet's packages
      # (`microvm-agent` and the `nix-vm` helper).
      lib.mkAgentVm =
        {
          user,
          # The host's system; the guest runs the same architecture under KVM.
          system ? "x86_64-linux",
          home ? "/home/${user}",
          configDir,
          vcpu ? 4,
          mem ? 8192,
          devShells ? [ ],
          extraModules ? [ ],
          # Extra keyring keys (`service agent-vm key NAME`), injected as env var NAME.
          extraSecrets ? [ ],
        }:
        let
          workspaceMount = "/mnt/workspace";
          # qemu's serial console: the 8250 UART on x86, the PL011 on the aarch64 `virt` machine.
          serialConsole = if system == "aarch64-linux" then "ttyAMA0" else "ttyS0";
          # Per-launch stage the launcher builds on the host (config copies, workspace path, flags).
          stage = "${home}/.agent-vm";
          # Same path as the host's cargo target-dir, so host artifacts stay fresh.
          cargoTarget = "${home}/.cargo/target";
          hostCargoTarget = "/mnt/host-cargo-target";

          # Host target is the read-only lower layer; guest writes land on a per-instance volume and
          # never reach the host, so the guest cannot plant artifacts the host would later execute.
          cargoTargetOverlay =
            { pkgs, ... }:
            {
              microvm.volumes = [
                {
                  image = "cargo-target.img";
                  mountPoint = "/var/lib/cargo-target";
                  size = 65536;
                }
              ];
              environment.variables.CARGO_TARGET_DIR = cargoTarget;
              systemd.services.cargo-target-overlay = {
                wantedBy = [ "multi-user.target" ];
                before = [ "multi-user.target" ];
                unitConfig.RequiresMountsFor = [
                  "/var/lib/cargo-target"
                  hostCargoTarget
                ];
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                };
                path = [ pkgs.util-linux ];
                script = ''
                  install -d -o ${user} -g users /var/lib/cargo-target/upper ${home}/.cargo ${cargoTarget}
                  install -d /var/lib/cargo-target/work
                  mount -t overlay overlay \
                    -o lowerdir=${hostCargoTarget},upperdir=/var/lib/cargo-target/upper,workdir=/var/lib/cargo-target/work \
                    ${cargoTarget}
                '';
              };
            };

          # Claude and opencode run from config copies in the stage, linked to their usual paths.
          # Interactive launches drop `tty`, `termenv` and `winsize` (a serial console carries no TERM or
          # window size) and optionally `cmd`, auto-run once; the VM powers off after.
          agentModule =
            { pkgs, ... }:
            let
              claude-code = pkgs.claude-code.override {
                manifest = builtins.fromJSON (builtins.readFile ./claude-manifest.json);
              };
              # Pinned to the host's opencode release so plugins and models keep working in the VM.
              opencode = pkgs.stdenv.mkDerivation rec {
                pname = "opencode";
                version = "2.5.1";
                src =
                  let
                    arch = if system == "aarch64-linux" then "arm64" else "x64";
                    hashes = {
                      x64 = "sha256-RPufs95hHJjqQqH1tfwBaVIET2mvr9OSuG+Ge2QpHe8=";
                      arm64 = "sha256-avwblTEnOBUYCCYi4ziuxT1PEfSEDZnDEj47iEXyM3I=";
                    };
                  in
                  pkgs.fetchurl {
                    url = "https://github.com/anomalyco/opencode/releases/download/v${version}/opencode-linux-${arch}.tar.gz";
                    hash = hashes.${arch};
                  };
                sourceRoot = ".";
                dontStrip = true; # bun single-file binary: stripping drops the embedded app
                nativeBuildInputs = [
                  pkgs.autoPatchelfHook
                  pkgs.makeWrapper
                ];
                # opencode reads the clipboard natively (dlopened libxcb), so it gets the guest's
                # clipboard X server; DISPLAY stays out of the global env to keep Claude on the xclip shim.
                installPhase = ''
                  install -Dm755 opencode $out/libexec/opencode
                  makeWrapper $out/libexec/opencode $out/bin/opencode \
                    --set DISPLAY :0 --prefix LD_LIBRARY_PATH : ${pkgs.libxcb}/lib
                '';
              };
              # Claude's Ctrl+V runs `xclip ... -o -t TARGETS`, then `-t image/png`. Each read
              # fetches the host clipboard's PNG; text and copying are refused.
              xclip = pkgs.writeShellScriptBin "xclip" ''
                fetch_host_png() {
                  [ -f "${stage}/tty" ] || exit 1
                  # Unlink first: the guest keeps a stale dentry of the request the host already
                  # removed, and writing through it lands in a deleted host file the launcher never sees.
                  rm -f "${stage}/clip" "${stage}/clip-request"
                  : > "${stage}/clip-request"
                  for _ in {1..28}; do
                    [ -e "${stage}/clip" ] && break
                    sleep 0.1
                  done
                  [ -s "${stage}/clip" ]
                }
                case " $* " in *" -o "*) ;; *) exit 1 ;; esac
                case " $* " in
                  *" -t TARGETS "*) fetch_host_png && echo image/png ;;
                  *" -t image/png "*) fetch_host_png && exec cat "${stage}/clip" ;;
                  *) exit 1 ;;
                esac
              '';
              # Owns the guest X CLIPBOARD and answers each read with the host's PNG, fetched
              # through the xclip shim. Large images go out in INCR chunks.
              clipboardOwner = pkgs.writeScript "agent-vm-clipboard-owner" ''
                #!${pkgs.python3.withPackages (ps: [ ps.xlib ])}/bin/python3
                import subprocess, time
                from Xlib import X, Xatom, display
                from Xlib.protocol import event

                d = display.Display()
                w = d.screen().root.create_window(0, 0, 1, 1, 0, X.CopyFromParent)
                CLIPBOARD, TARGETS, PNG, INCR = (d.intern_atom(n) for n in ("CLIPBOARD", "TARGETS", "image/png", "INCR"))
                chunk_size = d.display.info.max_request_length * 4 - 1024
                png, fetched_at = b"", 0.0
                incr = {}


                def host_png():
                    # TARGETS and the image/png read that follows it share one fetch.
                    global png, fetched_at
                    if time.monotonic() - fetched_at > 2:
                        png = subprocess.run(["${xclip}/bin/xclip", "-selection", "clipboard", "-o", "-t", "image/png"],
                                             capture_output=True).stdout
                        fetched_at = time.monotonic()
                    return png


                def answer(e):
                    prop = e.property or e.target
                    if e.target == TARGETS:
                        e.requestor.change_property(prop, Xatom.ATOM, 32, [TARGETS, PNG] if host_png() else [TARGETS])
                    elif e.target == PNG and host_png():
                        if len(png) <= chunk_size:
                            e.requestor.change_property(prop, PNG, 8, png)
                        else:
                            e.requestor.change_attributes(event_mask=X.PropertyChangeMask)
                            e.requestor.change_property(prop, INCR, 32, [len(png)])
                            incr[(e.requestor.id, prop)] = (e.requestor, png)
                    else:
                        prop = X.NONE
                    e.requestor.send_event(event.SelectionNotify(
                        time=e.time, requestor=e.requestor, selection=e.selection, target=e.target, property=prop))


                def send_next_chunk(e):
                    requestor, rest = incr.pop((e.window.id, e.atom))
                    requestor.change_property(e.atom, PNG, 8, rest[:chunk_size])
                    if rest:
                        incr[(e.window.id, e.atom)] = (requestor, rest[chunk_size:])


                w.set_selection_owner(CLIPBOARD, X.CurrentTime)
                d.flush()
                while True:
                    e = d.next_event()
                    if e.type == X.SelectionRequest:
                        answer(e)
                    elif e.type == X.PropertyNotify and e.state == X.PropertyDelete and (e.window.id, e.atom) in incr:
                        send_next_chunk(e)
                    elif e.type == X.SelectionClear:
                        # A guest copy took the selection; take it back so the next paste still reaches the host.
                        w.set_selection_owner(CLIPBOARD, X.CurrentTime)
                    d.flush()
              '';
            in
            {
              systemd.tmpfiles.rules = [
                "d ${home}/.config 0755 ${user} users -"
                "d ${home}/.local 0755 ${user} users -"
                "d ${home}/.local/share 0755 ${user} users -"
                "L+ ${home}/.claude - - - - ${stage}/claude"
                "L+ ${home}/.config/opencode - - - - ${stage}/opencode/config"
                "L+ ${home}/.local/share/opencode - - - - ${stage}/opencode/data"
                "d ${home}/.local/state 0755 ${user} users -"
                "L+ ${home}/.local/state/opencode - - - - ${stage}/opencode/state"
              ];
              environment.variables.OPENCODE_DISABLE_AUTOUPDATE = "1";
              # The launcher copies the host's models.json here so the guest sees the same models.
              environment.variables.OPENCODE_MODELS_PATH = "${stage}/opencode/models.json";
              # The host's TERM (tmux, ghostty, kitty, ...) is passed through to the console.
              environment.enableAllTerminfo = true;
              # Applies the host terminal size the launcher mirrors into the stage; setting it makes
              # the kernel send SIGWINCH to the console's foreground job, so TUIs redraw.
              systemd.services.agent-vm-winsize = {
                wantedBy = [ "multi-user.target" ];
                unitConfig.RequiresMountsFor = [ stage ];
                unitConfig.ConditionPathExists = "${stage}/tty";
                script = ''
                  while sleep 1; do
                    want=$(cat ${stage}/winsize 2>/dev/null) || continue
                    [ "$(stty -F /dev/${serialConsole} size)" = "$want" ] && continue
                    stty -F /dev/${serialConsole} rows "''${want% *}" cols "''${want#* }"
                  done
                '';
              };
              # The clipboard X server opencode's wrapper points at; interactive sessions only.
              systemd.services.agent-vm-clipboard = {
                wantedBy = [ "multi-user.target" ];
                unitConfig.RequiresMountsFor = [ stage ];
                unitConfig.ConditionPathExists = "${stage}/tty";
                serviceConfig.User = user;
                serviceConfig.Restart = "on-failure";
                script = ''
                  ${pkgs.xvfb}/bin/Xvfb :0 -nolisten tcp -screen 0 64x64x24 &
                  while [ ! -S /tmp/.X11-unix/X0 ]; do sleep 0.1; done
                  DISPLAY=:0 exec ${clipboardOwner}
                '';
              };
              # Its Include points into the host-shared /nix/store, whose squashed owner ssh rejects.
              programs.ssh.systemd-ssh-proxy.enable = false;
              # The bridge and its 25 s readiness wait run only when the launcher granted the agent key.
              systemd.services.ssh-agent-bridge.unitConfig = {
                RequiresMountsFor = [ stage ];
                ConditionPathExists = "${stage}/ssh-agent";
              };
              systemd.services.ssh-agent-bridge-ready.unitConfig = {
                RequiresMountsFor = [ stage ];
                ConditionPathExists = "${stage}/ssh-agent";
              };
              environment.systemPackages = [
                claude-code
                opencode
                xclip
                pkgs.curl
                pkgs.gh
                pkgs.jq
                pkgs.ripgrep
                pkgs.just
                pkgs.nodejs
                pkgs.python3
                # For Claude's rust-analyzer LSP plugin, which needs cargo and rustc to load a
                # workspace. A `nix develop` toolchain still wins: it goes first on PATH.
                pkgs.rust-analyzer
                pkgs.cargo
                pkgs.rustc
              ];
              environment.variables.CLAUDE_CONFIG_DIR = "${home}/.claude";
              programs.git = {
                enable = true;
                config = {
                  # Identity comes from the host's git config, written by the launcher.
                  include.path = "${stage}/gitconfig";
                  safe.directory = "*";
                  credential."https://github.com".helper = "!gh auth git-credential";
                  url."https://github.com/".insteadOf = [
                    "git@github.com:"
                    "ssh://git@github.com/"
                  ];
                };
              };
              environment.loginShellInit = ''
                # Only for a human at the console; `vm run` logs in on the console too, but without the `tty` marker.
                if [ "$(tty)" = /dev/${serialConsole} ] && [ -f ${stage}/tty ]; then
                  . ${stage}/termenv
                  if [ -f ${stage}/cmd ] && [ -z "''${AGENT_VM_STARTED:-}" ]; then
                    export AGENT_VM_STARTED=1
                    agent_vm_cmd=$(cat ${stage}/cmd)
                    rm -f ${stage}/cmd
                    # Poweroff lives in the child: a signal to the agent's process group can abort
                    # this profile, but the trapping bash survives it and still powers off.
                    # Ignored signals (unlike trapped ones) survive exec, so Ctrl-C hammered while the
                    # agent exits can't kill sudo.
                    trap : INT
                    bash -c "trap : INT TERM HUP; $agent_vm_cmd; trap \"\" INT TERM HUP; sudo poweroff"
                  fi
                fi
              '';
            };

          # The workspace arrives at a fixed guest path; bind it to the host's absolute path (written
          # by the launcher into the stage) so paths, git worktrees and Claude memory keys match.
          # Ordered before the console login, which cds into it.
          workspaceBind =
            { pkgs, ... }:
            {
              systemd.services.agent-vm-workspace = {
                wantedBy = [ "multi-user.target" ];
                before = [
                  "multi-user.target"
                  "getty.target"
                  "serial-getty@${serialConsole}.service"
                ];
                unitConfig.RequiresMountsFor = [
                  stage
                  workspaceMount
                ];
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                };
                path = [ pkgs.util-linux ];
                script = ''
                  ws=$(cat ${stage}/ws 2>/dev/null) || exit 0
                  case "$ws" in
                    ${home}/*) runuser -u ${user} -- mkdir -p "$ws" ;;
                    /*) mkdir -p "$ws" ;;
                    *) echo "bad workspace path: $ws" >&2; exit 1 ;;
                  esac
                  mount --bind ${workspaceMount} "$ws"
                '';
              };
            };

          # Guest nix only trusts its own closure; bake the dev shells in so `nix develop` serves
          # them from the store image instead of refetching.
          devShellClosure = {
            system.extraDependencies = map (s: s.inputDerivation) devShells;
          };

          # A headless host has no unlocked keyring, so a 0600 file in the secrets dir wins over it.
          keyringSecret = name: {
            command = "f=\"$HOME/.config/agent-vm/secrets/${name}\"; if [ -r \"$f\" ]; then cat \"$f\"; else secret-tool lookup service agent-vm key ${name}; fi";
            target.envName = name;
          };

          host = nix-vm.lib.mkStandaloneHost {
            inherit inputs system;
            modules = [
              {
                custom.username = user;
                # path: so nix sees the config flake even inside a git checkout that ignores it.
                custom.flakeDir = "path:${configDir}";
                custom.microvms.agent = {
                  hypervisor = "qemu";
                  inherit vcpu mem;
                  # Bridged only to the launcher's dedicated agent, never the host's own.
                  forwardSshAgent = true;
                  launchMountPoint = workspaceMount; # source = the launcher's --mount
                  trust.default = [
                    "shares"
                    "secrets"
                  ];
                  allowUnfree = true; # claude-code
                  secrets = map keyringSecret (
                    [
                      "CLAUDE_CODE_OAUTH_TOKEN"
                      "GH_TOKEN"
                    ]
                    ++ extraSecrets
                  );
                  # The launcher exports AGENT_VM_STAGE; without it the share is empty.
                  hostPreLaunch = ''
                    if [ -n "''${AGENT_VM_STAGE:-}" ]; then ln -sfn "$AGENT_VM_STAGE" agent; fi
                  '';
                  # A host-store virtiofs share pins one host fd per guest-cached inode; unprivileged
                  # virtiofsd can't use file handles, so store-heavy guests hit ENFILE.
                  storeBacking = "image";
                  storeOverlayBacking = "disk";
                  storeSize = 32768;
                  extraShares = [
                    {
                      source = "agent";
                      mountPoint = stage;
                      tag = "agent";
                    }
                    {
                      source = cargoTarget;
                      mountPoint = hostCargoTarget;
                      tag = "host-cargo-target";
                      readOnly = true;
                    }
                  ];
                  extraModules = [
                    cargoTargetOverlay
                    agentModule
                    workspaceBind
                    devShellClosure
                  ]
                  ++ extraModules;
                };
              }
            ];
          };
        in
        (nix-vm.lib.mkMicrovmFleet {
          inherit inputs;
          hosts.host = {
            inherit system;
            class = "nixos";
          };
          builtHosts.host = host;
          includeBuilder = false;
        }).packages;
    };
}

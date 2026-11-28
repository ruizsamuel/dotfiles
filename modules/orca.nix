# Orca headless runtime server, so a desktop or mobile Orca client can attach
# to this machine. See https://www.onorca.dev/docs/remote-servers
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.local.orca;

  orca = pkgs.callPackage ../pkgs/orca.nix { };

  # The address advertised when `pairingAddress` is unset. The tailnet address
  # comes first: it is stable across networks and reboots — on WSL the LAN one
  # changes on every boot unless the NAT subnet is pinned — and reachable from
  # every device on the tailnet. `tailscale` comes from the host distribution,
  # not Nix, hence the lookup; with it absent or logged out, this falls back to
  # the outbound source address of the default route, which is the LAN
  # interface (ignoring docker0 and, on WSL, the internal loopback).
  detectIp = pkgs.writeShellScript "orca-detect-ip" ''
    if command -v tailscale >/dev/null 2>&1; then
      ip=$(tailscale ip -4 2>/dev/null | ${pkgs.coreutils}/bin/head -n1) || ip=
      if [ -n "$ip" ]; then
        echo "$ip"
        exit 0
      fi
    fi
    ${pkgs.iproute2}/bin/ip -4 route get 1.1.1.1 | ${pkgs.gawk}/bin/awk '{print $7; exit}'
  '';

  serveStart = pkgs.writeShellScript "orca-serve-start" ''
    set -eu

    # Chromium's SUID sandbox helper has to be root-owned and mode 4755, which
    # is impossible inside the read-only Nix store, so it falls back to the
    # namespace sandbox. Where unprivileged user namespaces are disabled —
    # common hardening on Debian and Ubuntu servers — Electron aborts with
    # "SUID sandbox helper binary ... is not configured correctly" rather than
    # run unsandboxed. Probe for them the same way the vendor's AppRun does and
    # ask Orca to pass --no-sandbox only when they are unavailable.
    if ! ${pkgs.util-linux}/bin/unshare -Ur true 2>/dev/null; then
      export ORCA_APPIMAGE_NO_SANDBOX=1
    fi

    addr='${toString cfg.pairingAddress}'
    if [ -z "$addr" ]; then
      addr=$(${detectIp})
    fi
    if [ -z "$addr" ]; then
      echo "orca-serve: could not determine this machine's IP address" >&2
      exit 1
    fi
    # --refuse-public: only localhost, LAN and Tailscale clients get in. Without
    # it Orca also accepts public addresses whenever the advertised address is
    # a hostname — as on `server` — or once any device has connected from one.
    # xvfb-run's default screen is 640x480, and the browser pages this host
    # renders for phones and the web client are confined to it.
    exec ${pkgs.xvfb-run}/bin/xvfb-run -a -s "-screen 0 1920x1080x24" \
      ${orca}/bin/orca serve --port ${toString cfg.port} --pairing-address "$addr" \
        --refuse-public
  '';

  # Orca keeps its whole state — repos, worktrees, sessions — in one mutable
  # orca-data.json per profile, so the file cannot be a Nix store symlink. The
  # next best thing is to re-assert the settings we care about on every start,
  # while the runtime is down and cannot race us. Writing through `cat` instead
  # of renaming the temp file keeps the original inode and mode.
  settingsPatch = pkgs.writeShellScript "orca-settings-patch" ''
    set -eu

    file="$HOME/.config/orca/profiles/local-default/orca-data.json"
    # Absent before Orca's first run; it will start from its own defaults and
    # the next restart applies these.
    [ -f "$file" ] || exit 0

    tmp=$(${pkgs.coreutils}/bin/mktemp)
    ${pkgs.jq}/bin/jq --argjson patch ${lib.escapeShellArg (builtins.toJSON cfg.settings)} \
      '.settings = (.settings // {}) * $patch' "$file" >"$tmp"
    ${pkgs.coreutils}/bin/cat "$tmp" >"$file"
    ${pkgs.coreutils}/bin/rm -f "$tmp"
  '';

  # The one pairing command, for every kind of client: `orca-pairing` prints an
  # access link for another Orca (desktop app or browser) and
  # `orca-pairing --mobile` a QR code and link for Orca Mobile. Any other flag
  # (--rotate, --json, --relay...) goes straight to `orca pair`, after our own
  # --address, so `orca-pairing --address <host>` overrides it for one link:
  # `orca pair` keeps the last --address it is given.
  #
  # `orca pair` asks the running service for an offer, so nothing restarts and
  # paired clients stay connected. It does NOT reuse the service's
  # --pairing-address: left alone it picks its own default address, so the
  # address is always passed explicitly, resolved the same way the service
  # resolves it.
  pairing = pkgs.writeShellScriptBin "orca-pairing" ''
    set -eu

    if ! systemctl --user is-active --quiet orca-serve; then
      echo "orca-serve is not running; starting it..." >&2
      systemctl --user start orca-serve
      # The runtime takes a few seconds to accept requests.
      for _ in $(${pkgs.coreutils}/bin/seq 60); do
        ${orca}/bin/orca status --json 2>/dev/null \
          | ${pkgs.jq}/bin/jq -e '.result.runtime.reachable' >/dev/null && break
        sleep 1
      done
    fi

    addr='${toString cfg.pairingAddress}'
    if [ -z "$addr" ]; then
      addr=$(${detectIp})
    fi
    if [ -z "$addr" ]; then
      echo "orca-pairing: could not determine this machine's IP address" >&2
      exit 1
    fi

    exec ${orca}/bin/orca pair --address "$addr" "$@"
  '';
in
{
  options.local.orca = {
    port = lib.mkOption {
      type = lib.types.port;
      default = 6768;
      description = "Port the headless runtime listens on.";
    };
    settings = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        branchPrefix = "none";
      };
      description = ''
        Entries merged into the runtime's `settings` object every time the
        service starts, overriding whatever the UI last saved. The client app
        edits its OWN profile, so a preference toggled on the desktop never
        reaches the machine that actually creates the worktrees — this is where
        that machine's preferences belong.
      '';
    };

    pairingAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Address advertised to clients. "localhost" does NOT work: the client
        reads a loopback endpoint as its own runtime and refuses to pair.
        Null detects this machine's IP: its Tailscale address when it is on a
        tailnet, its LAN address otherwise. `orca-pairing --address <host>`
        overrides it for a single link.
      '';
    };
  };

  config = {
    # `git-username` is Orca's default, which prefixes every worktree branch
    # with the git user name. Branches here are already namespaced by the task.
    local.orca.settings.branchPrefix = lib.mkDefault "none";

    home.packages = [
      orca
      pairing
    ];

    programs.zsh.initContent = lib.mkBefore ''
      # Orca prepends its own `orca` shim to PATH
      # (~/.config/orca/linux-orca-cli-shim), and that shim does NOT clear
      # LD_LIBRARY_PATH. Since the claude-code wrapper exports one containing
      # nix's alsa-lib, the shim blows up Orca's Electron with
      # "GLIBC_ABI_GNU2_TLS not found" as soon as an agent uses the CLI.
      # Ours does clear it, so it has to win.
      export PATH="$HOME/.nix-profile/bin:$PATH"
    '';

    # Electron needs an X server even headless: with no DISPLAY it exits with
    # "The platform failed to initialize", and under WSLg's display it dies with
    # SIGTRAP. Xvfb is an in-memory display that needs no graphical session.
    systemd.user.services.orca-serve = {
      Unit = {
        Description = "Orca headless runtime server";
        Documentation = "https://www.onorca.dev/docs/remote-servers";
        After = [ "network.target" ];
      };
      Service = {
        Type = "simple";
        Environment = [
          "PATH=%h/.nix-profile/bin:%h/.local/bin:/usr/local/bin:/usr/bin:/bin"
          # Without this Orca opens bash (the shell in /etc/passwd), which execs
          # into zsh from ~/.bashrc. That exec mid-startup swallows the bash
          # wrapper's "shell ready" signal, so the command Orca injects
          # (`claude`, ...) arrives too early and fails. Pointing at zsh makes
          # it use the zsh wrapper directly.
          "SHELL=%h/.nix-profile/bin/zsh"
          # Since 1.4.281 `orca serve` defaults to orcad, a Node server with no
          # Chromium: it can only show a browser that a connected Orca desktop
          # renders and shares with it, so phones and the web client get an
          # error on the browser pane. Electron renders pages here itself.
          "ORCA_SERVE_RUNTIME=electron"
        ];
        ExecStart = "${serveStart}";
        # The pairing URL is printed on startup:
        #   journalctl --user -t orca-serve -e
        SyslogIdentifier = "orca-serve";
        Restart = "on-failure";
        RestartSec = 5;
        TimeoutStopSec = 30;
        # The real runtime is an Electron process that registers its own systemd
        # scope (app-orca-<pid>.scope), which means it LEAVES the service's
        # cgroup: stopping the service does not kill it, and the orphan keeps
        # serving the CLI with the previous generation's environment. The scopes
        # have to be swept by hand on stop and before start.
        ExecStartPre = [
          "-${pkgs.systemd}/bin/systemctl --user stop app-orca-*.scope"
        ]
        ++ lib.optional (cfg.settings != { }) "${settingsPatch}";
        ExecStopPost = "-${pkgs.systemd}/bin/systemctl --user stop app-orca-*.scope";
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}

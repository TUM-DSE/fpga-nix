# Wrappers that run Xilinx tools from a site installation inside its
# xilinx-shell, plus a JTAG programming command.
#
# The installation path is site policy and must be passed in. The tool
# version is chosen at run time through FPGA_NIX_XILINX_VERSION, which the
# site's dev shell or stage derivation sets for the selected board.
{
  pkgs,
  xilinxShareRoot,
  platforms ? pkgs.lib.platforms.linux,
  # Optional immutable vendor tool-data root, applied to every wrapper in this
  # instance: { version = "YYYY.N"; root = <context-bearing store path>; }.
  toolDataOverlay ? null,
}:
let
  inherit (pkgs) lib;

  # Keep the store context on the root so the wrappers depend on it.
  overlay =
    if toolDataOverlay == null then
      null
    else
      let
        version = toolDataOverlay.version or (throw "mkXilinxTools: toolDataOverlay.version is required");
        root = toString (toolDataOverlay.root or (throw "mkXilinxTools: toolDataOverlay.root is required"));
      in
      if builtins.match "[0-9]{4}\\.[0-9]+" version == null then
        throw "mkXilinxTools: toolDataOverlay.version must be a vendor release (YYYY.N)"
      else if
        builtins.match "/nix/store/[a-z0-9]{32}-[A-Za-z0-9+._?=-]+" root == null
        || !builtins.hasContext root
      then
        throw "mkXilinxTools: toolDataOverlay.root must be a context-bearing immutable Nix store path"
      else
        { inherit version root; };

  # Runs in the outer shell inside the version prelude, after the selected
  # release's settings, so no settings file can supersede the declaration.
  overlayExports = ''
    # Declared tool data: reapplied after the selected release's settings.
    if [ "$version" != ${lib.escapeShellArg overlay.version} ]; then
      echo "declared tool data overlay requires Xilinx ${overlay.version}; selected $version" >&2
      return 1
    fi
    if [ ! -d ${lib.escapeShellArg "${overlay.root}/data"} ]; then
      echo "declared tool data overlay must contain a data directory" >&2
      return 1
    fi
    out="$out export XILINX_PATH=${lib.escapeShellArg overlay.root};"
  '';

  toolDataOverlayManifest = pkgs.writeText "xilinx-tool-data-overlay.json" (
    builtins.toJSON { toolDataOverlay = overlay; }
  );

  # Without a declaration the wrapper text is the unmodified script, so the
  # derivations of every existing consumer stay identical. A declaration adds
  # the export to the version prelude and makes a failed prelude stop the exec.
  # Both anchors must match exactly, so a changed script fails the build.
  wrapperScript =
    let
      source = builtins.readFile ../tools/xilinx/wrapper-lib.sh;
      replaceOnce =
        old: new: text:
        assert lib.assertMsg (lib.hasInfix old text) "mkXilinxTools: wrapper-lib.sh no longer matches the tool-data overlay anchors";
        builtins.replaceStrings [ old ] [ new ] text;
      preludeEnd = "  printf '%s\\n' \"$out\"\n}\n\nfpga_nix_resolve_xilinx_shell() {";
      execOld = "  version_prelude=\"$(fpga_nix_xilinx_version_prelude \"$version\")\"\n  exec \"$shell\"";
      execNew = "  version_prelude=\"$(fpga_nix_xilinx_version_prelude \"$version\")\" || return $?\n  exec \"$shell\"";
    in
    if overlay == null then
      source
    else
      replaceOnce execOld execNew (replaceOnce preludeEnd (overlayExports + preludeEnd) source);

  wrapperLib = pkgs.writeText "fpga-nix-xilinx-wrapper-lib.sh" (
    builtins.readFile ../tools/common.sh
    + "\n"
    +
      builtins.replaceStrings
        [ "@NCURSES6_LIB@" "@XILINX_SHARE_ROOT@" ]
        [ "${pkgs.ncurses6}/lib/libtinfo.so.6" (toString xilinxShareRoot) ]
        wrapperScript
  );

  mkWrapper =
    {
      name,
      script,
      description,
      runtimeInputs ? [ ],
    }:
    pkgs.writeShellApplication {
      inherit name;
      # Wrappers re-exec into xilinx-shell, which needs the caller's PATH.
      inheritPath = true;
      # fpga-nix lints its scripts in its own shellcheck check. Consumers
      # only syntax-check them, so a different shellcheck version in their
      # nixpkgs cannot break the build.
      checkPhase = "${pkgs.stdenv.shellDryRun} \"$target\"";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.gawk
      ]
      ++ runtimeInputs;
      text = ''
        # shellcheck source=/dev/null
        source ${wrapperLib}
      ''
      + builtins.readFile script;
      meta = {
        inherit description platforms;
        mainProgram = name;
      };
    };

  # One wrapper script serves several tools; it dispatches on its own name.
  mkMultiWrapper =
    {
      name,
      tools,
      script,
      description,
    }:
    pkgs.symlinkJoin {
      inherit name;
      paths = map (
        tool:
        mkWrapper {
          name = tool;
          inherit script;
          description = "Run ${tool} from the selected Xilinx installation.";
        }
      ) tools;
      meta = {
        inherit description platforms;
        mainProgram = builtins.head tools;
      };
    };
in
rec {
  inherit wrapperLib toolDataOverlayManifest;

  vivado = mkMultiWrapper {
    name = "vivado";
    tools = [
      "vivado"
      "xsc"
      "xvlog"
      "xvhdl"
      "xelab"
      "xsim"
    ];
    script = ../tools/xilinx/vivado.sh;
    description = "Vivado and its simulation tools from the selected installation.";
  };

  hw_server = mkWrapper {
    name = "hw_server";
    script = ../tools/xilinx/hw_server.sh;
    description = "Run hw_server from the selected Vivado installation.";
  };

  vitis_hls = mkWrapper {
    name = "vitis_hls";
    script = ../tools/xilinx/vitis_hls.sh;
    description = "Run Vitis HLS from the selected installation.";
  };

  embedded = mkMultiWrapper {
    name = "xilinx-embedded-tools";
    tools = [
      "bootgen"
      "xsdb"
    ]
    ++ map (tool: "armr5-none-eabi-${tool}") [
      "addr2line"
      "ar"
      "as"
      "c++filt"
      "gcc"
      "gcc-ar"
      "gcc-nm"
      "gcc-ranlib"
      "ld"
      "nm"
      "objcopy"
      "objdump"
      "ranlib"
      "readelf"
      "size"
      "strings"
      "strip"
    ];
    script = ../tools/xilinx/embedded.sh;
    description = "Bootgen, XSDB and the Arm R5 toolchain from the selected Vitis.";
  };

  program-fpga = pkgs.writeShellApplication {
    name = "program-fpga";
    runtimeInputs = [
      vivado
      hw_server
      pkgs.coreutils
      pkgs.gnused
      pkgs.git
      pkgs.procps
      pkgs.util-linux
    ];
    # vivado and hw_server re-exec into xilinx-shell, which needs PATH.
    inheritPath = true;
    checkPhase = "${pkgs.stdenv.shellDryRun} \"$target\"";
    text = ''
      # shellcheck source=/dev/null
      source ${wrapperLib}
    ''
    + builtins.replaceStrings [ "@PROGRAM_TCL@" ] [ "${../tools/xilinx/program.tcl}" ] (
      builtins.readFile ../tools/xilinx/program-fpga.sh
    );
    meta = {
      description = "Program a Xilinx FPGA image over JTAG with Vivado.";
      mainProgram = "program-fpga";
      inherit platforms;
    };
  };

  all = [
    vivado
    hw_server
    vitis_hls
    embedded
    program-fpga
  ];

  # Dev shell hook that warns when the installation root is not mounted.
  shellHook = ''
    if [ ! -d ${lib.escapeShellArg (toString xilinxShareRoot)} ]; then
      echo "warning: Xilinx installation ${toString xilinxShareRoot} is not available" >&2
    fi
  '';
}

{
  description = "windowmancer - task-oriented tiling window manager";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      zig = pkgs.zig_0_17;

      nativeBuildInputs = [
        zig
        pkgs.pkg-config
        pkgs.wayland-scanner
        pkgs.scdoc
      ];

      buildInputs = with pkgs; [
        wayland
        wayland-protocols
        wayland-scanner
        libxkbcommon
        libevdev
        pixman
        fcft
      ];
    in
    {
      devShells.${system}.default = pkgs.mkShell {
        inherit nativeBuildInputs buildInputs;
        packages = [ pkgs.zls ];
      };

      packages.${system}.default = pkgs.stdenv.mkDerivation (finalAttrs: {
        pname = "windowmancer";
        version = "0.1.0-dev";
        src = ./.;

        __structuredAttrs = true;
        strictDeps = true;

        outputs = [
          "out"
          "man"
        ];

        inherit nativeBuildInputs buildInputs;

        # Regenerate after a build.zig.zon change:
        #   1. set `hash = lib.fakeHash;`
        #   2. run `nix build` to get the actual hash
        #   3. set `hash = <actual hash>;`
        zigDeps = zig.fetchDeps {
          inherit (finalAttrs) src pname version;
          fetchAll = true;
          hash = "sha256-HR5NGFfatW3JXUfSlcRcKkjfPSOxfYvnKv0zBS25Pk0=";
        };

        postConfigure = ''
          ln -s ${finalAttrs.zigDeps} "$ZIG_GLOBAL_CACHE_DIR/p"
        '';

        zigBuildFlags = [ "-Dman-pages" ];

        doInstallCheck = true;
        nativeInstallCheckInputs = [ pkgs.versionCheckHook ];
        versionCheckProgramArg = "--version";

        meta = {
          description = "windowmancer - task-oriented tiling window manager";
          homepage = "https://github.com/ubermanu/windowmancer";
          license = lib.licenses.gpl3Only;
          mainProgram = "wmcr";
          platforms = lib.platforms.linux;
        };
      });
    };
}

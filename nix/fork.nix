# Builds a program's flake package against this checkout of swayblur instead
# of the commit its build.zig.zon pins: `zig build --fork=../swayblur`, for
# `nix build`. From the program's directory, e.g. sysdeck's:
#
#   nix build --impure -f ../swayblur/nix/fork.nix
#
# The sandbox cannot see ../swayblur, so the checkout, uncommitted changes
# included, is copied into the store and that path is handed to --fork;
# `--impure` lets the copy and the program's directory be read.
{
  # The program's flake, the directory nix runs in unless given.
  flake ? builtins.getEnv "PWD",
  system ? builtins.currentSystem,
}:
let
  swayblur = builtins.path {
    name = "swayblur";
    path = ../.;
    filter =
      path: _:
      !builtins.elem (baseNameOf path) [
        ".git"
        ".zig-cache"
        "zig-out"
        "zig-pkg"
        "result"
      ];
  };
  # A git checkout is read the way `nix build` reads it there: tracked files only.
  ref = if builtins.pathExists "${toString flake}/.git" then "git+file://${toString flake}" else toString flake;
  package = (builtins.getFlake ref).packages.${system}.default;
in
package.overrideAttrs (old: {
  # The zig hook passes these to both `zig build` and `zig build install`.
  zigBuildFlags = (old.zigBuildFlags or [ ]) ++ [ "--fork=${swayblur}" ];
})

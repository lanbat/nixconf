# tests/xiaomi-clock-sync.nix
#
# The thermometer clock sync (pkgs/xiaomi-clock-sync): see
# tests/xiaomi-clock-sync.py. tests/pkgs-build.nix builds the package.
{ pkgs }:

pkgs.runCommand "xiaomi-clock-sync-check" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python3 ${./xiaomi-clock-sync.py} ${../pkgs/xiaomi-clock-sync}
  touch $out
''

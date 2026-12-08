# tests/ha-bluetooth-watchdog.nix
#
# The Home Assistant Bluetooth watchdog (pkgs/ha-bluetooth-watchdog): see
# tests/ha-bluetooth-watchdog.py. The package is built too.
{ pkgs }:

let
  service = pkgs.callPackage ../pkgs/ha-bluetooth-watchdog { };
in
pkgs.runCommand "ha-bluetooth-watchdog-check" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python3 ${./ha-bluetooth-watchdog.py} ${../pkgs/ha-bluetooth-watchdog}
  test -x ${service}/bin/ha-bluetooth-watchdog
  touch $out
''

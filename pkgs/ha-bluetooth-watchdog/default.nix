# pkgs/ha-bluetooth-watchdog/default.nix
{
  python3Packages,
}:

python3Packages.buildPythonApplication {
  pname = "ha-bluetooth-watchdog";
  version = "1.0";
  format = "other";
  src = ./.;
  dontBuild = true;
  installPhase = ''
    install -Dm755 watchdog.py $out/bin/ha-bluetooth-watchdog
  '';
  doCheck = false;
  meta = {
    description = "Restart Home Assistant when its Bluetooth adapter changes name";
    mainProgram = "ha-bluetooth-watchdog";
  };
}

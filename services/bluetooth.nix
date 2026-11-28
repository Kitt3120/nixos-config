{ pkgs, ... }:

{
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;

    # fixes newer Xbox controllers connected via Bluetooth
    settings.General = {
      ControllerMode = "dual";
      Privacy = "device";
      JustWorksRepairing = "confirm";
    };

    # even more fixes for Xbox controllers via Bluetooth
    LE = {
      MinConnectionInterval = 7;
      MaxConnectionInterval = 9;
      ConnectionLatency = 0;
      ConnectionSupervisionTimeout = 200;
    };

  };

  environment.systemPackages = with pkgs; [ bluez-tools ];
}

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

  };

  environment.systemPackages = with pkgs; [ bluez-tools ];
}

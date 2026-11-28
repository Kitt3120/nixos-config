{ ... }:

{
  imports = [
    ../../system/bootloader/grub.nix
    ../../system/inputmodule.nix
    ../../system/kernel/modules/xone.nix
    ../../system/kernel/modules/xpadneo.nix
    ../../system/kernel/zen.nix
  ];
}

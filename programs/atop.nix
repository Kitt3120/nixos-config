{ ... }:

{
  programs.atop = {
    enable = true;
    netatop.enable = false; # TODO: Re-enable once the kernel crash issue is resolved - 04.12.2026
  };
}

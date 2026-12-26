{ pkgs, ... }:

{
  # Disable MangoHud for mpv to fix crashes
  environment.systemPackages = [
    (pkgs.mpv.override {
      extraMakeWrapperArgs = [
        "--set"
        "DISABLE_MANGOHUD"
        "1"
        "--set"
        "MANGOHUD"
        "0"
      ];
    })
  ];

  environment.etc."mpv/mpv.conf".text = ''
    sub-auto=fuzzy
    profile=high-quality
    video-sync=display-resample
    interpolation
    hwdec=auto
  '';
}

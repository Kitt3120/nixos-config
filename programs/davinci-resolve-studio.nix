{
  config,
  pkgs,
  inputs,
  lib,
  ...
}:

let
  resolve = pkgs.davinci-resolve-studio;
  davinci = resolve.passthru.davinci;

  davinci-fix-audio = pkgs.writeShellApplication {
    name = "davinci-fix-audio";

    runtimeInputs = with pkgs; [
      bash
      ffmpeg
      coreutils
      findutils
    ];

    text = builtins.readFile ../assets/scripts/davinci-fix-audio.sh;
  };

  mcp-python = pkgs.python312.withPackages (
    ps:
    let
      mcp-v1 = ps.buildPythonPackage {
        pname = "mcp";
        version = "1.30.0";
        format = "wheel";

        src = pkgs.fetchurl {
          url = "https://files.pythonhosted.org/packages/f5/f4/e58bc33317c92a0203664daaf00bf6f41166cc0149e5d6870a03f7cd004a/mcp-1.30.0-py3-none-any.whl";
          hash = "sha256-Zm7bUAlQPhBHydYDRqdW+UsmHwXMJiXyPUHHKP/EhNA=";
        };

        dependencies = with ps; [
          anyio
          httpx
          httpx-sse
          jsonschema
          pydantic
          pydantic-settings
          pyjwt
          cryptography
          python-multipart
          sse-starlette
          starlette
          typing-extensions
          typing-inspection
          uvicorn
          typer
          python-dotenv
        ];

        doCheck = false;
        pythonImportsCheck = [ "mcp.server.fastmcp" ];
      };
    in
    [
      mcp-v1
      ps.pyaaf2
    ]
  );

  davinci-mcp = pkgs.writeShellApplication {
    name = "davinci-resolve-mcp";

    runtimeInputs = with pkgs; [
      coreutils
      ffmpeg
      procps
    ];

    text = ''
      cp -R --no-preserve=mode,ownership \
        ${inputs.davinci-resolve-mcp}/. "$RUNTIME_DIRECTORY/"

      chmod -R u+w "$RUNTIME_DIRECTORY"

      export RESOLVE_SCRIPT_API="${davinci}/Developer/Scripting"
      export PYTHONPATH="$RESOLVE_SCRIPT_API/Modules"

      if [ -f "${davinci}/libs/Fusion/fusionscript.so" ]; then
        export RESOLVE_SCRIPT_LIB="${davinci}/libs/Fusion/fusionscript.so"
      else
        export RESOLVE_SCRIPT_LIB="${davinci}/libs/fusionscript.so"
      fi

      export SSL_CERT_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      export RESOLVE_MCP_LOG_FILE="$STATE_DIRECTORY/server.log"

      cd "$RUNTIME_DIRECTORY"

      exec ${lib.getExe resolve} \
        ${mcp-python}/bin/python \
        src/server.py \
        --transport streamable-http \
        --host 0.0.0.0 \
        --port 21734
    '';
  };

in
lib.mkMerge [
  {
    environment.systemPackages = [
      resolve
      davinci-fix-audio
    ];
  }

  (lib.mkIf (config.networking.hostName == "modulosaurus") {
    networking.firewall.allowedTCPPorts = [ 21734 ];

    sops.secrets."davinci-resolve-mcp/token" = {
      sopsFile = config.settings.sops.device-secrets;
    };

    sops.templates."davinci-resolve-mcp.env" = {
      owner = "torben";
      mode = "0400";

      content = ''
        DAVINCI_MCP_TOKEN=${config.sops.placeholder."davinci-resolve-mcp/token"}
      '';
    };

    systemd.user.services.davinci-resolve-mcp = {
      description = "DaVinci Resolve MCP Server";

      wantedBy = [ "default.target" ];

      unitConfig.ConditionUser = "torben";

      serviceConfig = {
        ExecStart = lib.getExe davinci-mcp;

        EnvironmentFile = config.sops.templates."davinci-resolve-mcp.env".path;

        RuntimeDirectory = "davinci-resolve-mcp";
        RuntimeDirectoryMode = "0700";

        StateDirectory = "davinci-resolve-mcp";
        StateDirectoryMode = "0700";

        UMask = "0077";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
  })
]

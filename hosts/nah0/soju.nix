{ config, pkgs, ... }:
let
  gamjaRoot = pkgs.symlinkJoin {
    name = "gamja-webroot";
    paths = [
      pkgs.gamja
      (pkgs.writeTextDir "config.json" (builtins.toJSON {
        server = {
          url = "/socket";
          auth = "mandatory";
        };
      }))
    ];
  };
in
{
  services.soju = {
    enable = true;
    hostName = "velvet.${config.networking.domain}";
    listen = [
      "ws+insecure://127.0.0.1:6680"
      "irc+insecure://127.0.0.1:6667"
    ];
    messageStoreDriver = "db";
    httpOrigins = [
      "https://velvet.${config.networking.domain}"
    ];
    acceptProxyIP = [ "localhost" ];
    extraConfig = ''
      db sqlite3 /var/lib/soju/main.db
      message-expiry 365d
    '';
  };

  systemd.services.soju.serviceConfig = {
    MemoryHigh = "128M";
    MemoryMax = "256M";
  };

  systemd.services.gamja = {
    description = "gamja static web UI for soju";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      DynamicUser = true;
      Restart = "always";
      ExecStart = "${pkgs.darkhttpd}/bin/darkhttpd ${gamjaRoot} --addr 127.0.0.1 --port 6681 --no-listing --no-server-id";
      MemoryHigh = "16M";
      MemoryMax = "32M";
    };
  };
}

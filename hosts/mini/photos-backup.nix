# Photos library -> readynas's restic REST server (hosts/readynas), as judy
# does; backup's nightly NAS -> planb run then carries the repo offsite.
#
# The library lives on the external, encrypted `Photos` SSD (it outgrew the
# internal disk), which unlocks from the login keychain. If it is unplugged or
# still locked after a reboot, the run fails and healthchecks goes down.
#
# Secrets (root-only, NOT in the store / git; escrow both in 1Password):
#   /var/root/restic/mini.repo  rest:http://mini:<password>@readynas:8000/mini/
#                               (the `mini` entry in readynas's /data/restic/.htpasswd)
#   /var/root/restic/mini.pass  repo ENCRYPTION key. Lose it = lose the backup.
#   /var/root/healthchecks/restic-photos.url  healthchecks.io ping URL (optional).
#
# macOS hides the library from everything without Full Disk Access, so grant it
# to /usr/local/libexec/photos-backup (System Settings > Privacy & Security >
# Full Disk Access). Without it restic exits 3 and healthchecks goes down.
{ pkgs, ... }:

let
  library = "/Volumes/Photos/Photos Library.photoslibrary";
  wrapper = pkgs.runCommandCC "photos-backup" { } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Werror -o $out/bin/photos-backup ${./photos-backup.c}
  '';
  # Copied out of the store so the Full Disk Access grant survives rebuilds
  # that don't change the binary.
  installed = "/usr/local/libexec/photos-backup";
in
{
  environment.systemPackages = [ pkgs.restic ];

  system.activationScripts.postActivation.text = ''
    if ! cmp -s ${wrapper}/bin/photos-backup ${installed}; then
      echo "photos-backup changed: re-grant it Full Disk Access" >&2
      mkdir -p /usr/local/libexec
      install -m 755 -o root -g wheel ${wrapper}/bin/photos-backup ${installed}
    fi
  '';

  launchd.daemons.restic-photos.serviceConfig = {
    ProgramArguments = [
      installed
      "backup"
      "--repository-file=/var/root/restic/mini.repo"
      "--password-file=/var/root/restic/mini.pass"
      "--host=mini"
      "--tag=photos"
      "--exclude-caches"
      library
    ];
    EnvironmentVariables = {
      HC_URL_FILE = "/var/root/healthchecks/restic-photos.url";
      RESTIC_CACHE_DIR = "/var/root/Library/Caches/restic";
    };
    # An hour before backup's 02:00 NAS -> planb run, so a night's photos go
    # offsite the same night. launchd runs a missed slot on wake.
    StartCalendarInterval = [
      {
        Hour = 1;
        Minute = 0;
      }
    ];
    ProcessType = "Background";
    LowPriorityIO = true;
    StandardOutPath = "/var/log/restic-photos.log";
    StandardErrorPath = "/var/log/restic-photos.log";
  };
}

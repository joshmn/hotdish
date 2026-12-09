module Hotdish
  module VMs
    module GuestScripts
      module NetworkMigration
        BACKUP = <<-'SH'
          set -e
          rm -rf "$1.hotdish-backup"
          cp -a "$1" "$1.hotdish-backup"
          find "$1" -maxdepth 1 -type f ! -name "$2" -delete
          SH

        RESTORE = <<-'SH'
          set -e
          rm -rf "$1"
          cp -a "$1.hotdish-backup" "$1"
          SH

        DISABLE_CLOUD_INIT = <<-'SH'
          if [ -d /etc/cloud/cloud.cfg.d ]; then printf 'network: {config: disabled}\n' > /etc/cloud/cloud.cfg.d/99-hotdish-network.cfg; fi
          SH
      end
    end
  end
end

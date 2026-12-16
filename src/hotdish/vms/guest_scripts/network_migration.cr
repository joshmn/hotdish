module Hotdish
  module VMs
    module GuestScripts
      module NetworkMigration
        BACKUP = <<-'SH'
          set -e
          if [ ! -e "$1.hotdish-backup" ]; then
            rm -rf "$1.hotdish-backup.new"
            cp -a "$1" "$1.hotdish-backup.new"
            mv "$1.hotdish-backup.new" "$1.hotdish-backup"
          fi
          find "$1" -maxdepth 1 -type f ! -name "$2" ! -name '*hotdish-private*' -delete
          SH

        RESTORE = <<-'SH'
          set -e
          rm -rf "$1"
          mv "$1.hotdish-backup" "$1"
          SH

        PUT_BACK = <<-'SH'
          set -e
          if [ -e "$1.hotdish-backup" ]; then
            rm -rf "$1"
            mv "$1.hotdish-backup" "$1"
            rm -f /etc/cloud/cloud.cfg.d/99-hotdish-network.cfg
            echo restored
          fi
          SH

        DISABLE_CLOUD_INIT = <<-'SH'
          if [ -d /etc/cloud/cloud.cfg.d ]; then printf 'network: {config: disabled}\n' > /etc/cloud/cloud.cfg.d/99-hotdish-network.cfg; fi
          SH
      end
    end
  end
end

require "../../jobs/runner"

module Hotdish
  module Web
    module Presenters
      module JobText
        LABELS = {
          "vm.create"              => "Creating VM",
          "vm.delete"              => "Deleting VM",
          "vm.cleanup"             => "Cleaning up VM",
          "vm.reinstall"           => "Reinstalling VM",
          "vm.change_ip"           => "Changing IP address",
          "vm.add_ip"              => "Adding IP address",
          "vm.remove_ip"           => "Removing IP address",
          "vm.move"                => "Moving VM",
          "vm.import"              => "Bringing in VMs",
          "vm.take_network"        => "Taking over network settings",
          "panel.move"             => "Moving the panel",
          "snapshot.create"        => "Taking snapshot",
          "snapshot.delete"        => "Deleting snapshot",
          "snapshot.revert"        => "Rolling back snapshot",
          "private_network.join"   => "Joining private network",
          "private_network.leave"  => "Leaving private network",
          "private_network.delete" => "Deleting private network",
          "host.harden"            => "Hardening host",
          "host.unharden"          => "Undoing hardening",
          "host.agent_upgrade"     => "Upgrading agent",
          "vm.resize"              => "Resizing VM",
          "vm.restart"             => "Restarting VM",
          "vm.run_scripts"         => "Running scripts",
          "vm.integration_install" => "Installing integration",
          "vm.integration_remove"  => "Removing integration",
          "backup"                 => "Backup",
          "db_backup"              => "Database backup",
          "restore"                => "Restore",
          "backup_delete"          => "Deleting backup",
          "drill"                  => "Restore drill",
          "drift.refresh"          => "Checking for drift",
          "host.upgrade"           => "Upgrading host",
          "image.refresh"          => "Refreshing image",
          "image.download"         => "Downloading image",
          "iso.download"           => "Downloading ISO",
          "vm.firewall"            => "Updating firewall",
          "firewall.apply"         => "Applying firewall",
          "vm.rescue"              => "Entering rescue mode",
          "vm.rescue_boot"         => "Rebooting into rescue mode",
          "vm.rescue_leave"        => "Leaving rescue mode",
        }

        CANCELLABLE = ["vm.create", "vm.run_scripts", "vm.move", "backup", "restore", "drill", "image.refresh"]

        def self.label(kind : String) : String
          LABELS[kind]? || kind.tr("._", "  ").capitalize
        end

        def self.line(place : Hotdish::Jobs::Slots::Place?) : String?
          place.try { |found| "#{Hotdish::Jobs::Slots.ordinal(found.position)} in line on #{found.host_name}" }
        end

        def self.cancellable?(job : Hotdish::Jobs::Job) : Bool
          !job.finished? && (job.waiting? || CANCELLABLE.includes?(job.kind))
        end
      end
    end
  end
end

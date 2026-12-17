require "./move_staging"
require "./move_source"
require "./move_send"
require "./move_receive"
require "./move_place"
require "./move_info"
require "./move_discard"
require "json"
require "./local_host"
require "./move_wire"
require "../backups/domain_xml"
require "../backups/disk"
require "../guest_net/keyfile"
require "../os_profiles"
require "../disk_owner"
require "./snapshots"
require "./move_snapshot_xml"

module Hotdish
  class LocalHost < Host
    MOVE_STAGED       = ".moving"
    MOVE_NETPLAN_PATH = "/etc/netplan/50-hotdish.yaml"
    MOVE_NETWORK_FIX  = "if [ -f /etc/netplan/50-cloud-init.yaml ]; then mv -f /etc/netplan/50-cloud-init.yaml /etc/netplan/50-cloud-init.yaml.hotdish-old; fi; rm -f /etc/netplan/60-hotdish-private-*.yaml"
    MOVE_SPARE        = 1024_i64 * 1024 * 1024
    MOVE_SKIP_LINKS   = {"lo", "tailscale", "virbr", "docker", "br-", "veth", "hdp", "hdrill", "hdbr", "hdvlan", "vnet", "cni", "flannel", "lxc", "lxd"}

    property customize_timeout : Time::Span = 15.minutes

    def move_info : HostTypes::MoveInfo
      MoveInfo.new.move_info
    end

    def move_source(name : String) : HostTypes::MoveSource
      MoveSource.new(self).move_source(name)
    end

    def move_receive(request : HostTypes::MoveReceive, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
      MoveReceive.new(self).move_receive(request, reporter)
    end

    def move_send(request : HostTypes::MoveSend, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
      MoveSend.new(self).move_send(request, reporter)
    end

    def move_place(request : HostTypes::MovePlace) : String
      MovePlace.new(self).move_place(request)
    end

    def move_discard(name : String, domain : Bool, files : Array(String)? = nil) : Nil
      MoveDiscard.new(self).move_discard(name, domain, files)
    end
  end
end

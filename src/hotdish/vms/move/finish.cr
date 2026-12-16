require "../move"
require "../limits"
require "../service/config"
require "../../firewalls"

module Hotdish
  module VMs
    module Move
      class Finish
        def self.resume(vm : VM, move : Moving::Row, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
          source = Hosts.get?(move.source_host_id)
          files = source && Move.online?(source) ? Move.file_names(source, vm.name) : nil
          params = Hash(String, String).from_json(job.params)
          old_addresses = params["old_addresses"]?.to_s.split(",").reject(&.empty?)
          details = {
            "from"    => Move.host_name(move.source_host_id) || "host #{move.source_host_id}",
            "to"      => Move.host_name(move.target_host_id) || "host #{move.target_host_id}",
            "address" => IpPool.address_for(vm.id).try(&.address) || "none",
          }
          new(move, vm, job.audit_actor, reporter, details, old_addresses, files).call
        end

        def initialize(@move : Moving::Row, @vm : VM, @actor : Audit::Actor, @reporter : Jobs::Reporter, @details : Hash(String, String), @old_addresses : Array(String), @files : Array(String)?)
        end

        def call : Nil
          Backups::ChainReset.mark(@vm.id, "moved")
          attempt("put #{name}'s settings back on its new host") { reapply_settings }
          attempt("bring #{name}'s firewall up to date") { catch_up_firewall }
          attempt("tell the hosts about the move") { Move.hosts_changed.call(@move.source_host_id) }
          attempt("tell the hosts about the move") { Move.hosts_changed.call(@move.target_host_id) }
          Vlans.cleanup_unused(@move.source_host_id, @actor)
          attempt("remove the old copy of #{name}") { remove_old_copy }
          attempt("forget #{name}'s old addresses") { forget_old_addresses }
          Moving.finish(@move.id, "done")
          attempt("record the move") { announce }
        end

        private def name : String
          @vm.name
        end

        private def reapply_settings : Nil
          target = Hosts.get?(@move.target_host_id) || raise Error.new("it isn't connected")
          Limits.reapply(target, @vm.id, @reporter) unless Limits.for(@vm.id).none?
          Service.reapply_autostart(target, @vm.id, @reporter)
        end

        private def catch_up_firewall : Nil
          return unless Firewalls::Service.status(@vm.id)[0].pending?
          @reporter.phase("applying the firewall changes made during the move")
          current = Repo.find?(@vm.id) || return
          Firewalls::Service.apply(current, @reporter, force: true)
        end

        private def remove_old_copy : Nil
          source = Hosts.get?(@move.source_host_id)
          unless source && Move.online?(source)
            @reporter.log(Move.leftover_message(name, Move.host_name(@move.source_host_id) || "the old host", "it's offline"))
            return
          end
          @reporter.phase("removing the old copy from #{source.name}")
          begin
            source.move_discard(name, true, @files)
            @reporter.log("removed the old copy of #{name} and its #{(@files.try(&.size) || 1) > 1 ? "disk files" : "disk"} from #{source.name}")
          rescue error : Host::Error
            @reporter.log(Move.leftover_message(name, source.name, error.message))
          end
        end

        private def forget_old_addresses : Nil
          path = Keys.known_hosts_path
          return unless File.exists?(path)
          @old_addresses.each { |entry| Shell.run("ssh-keygen", ["-R", entry, "-f", path]) }
          File.delete?("#{path}.old")
        end

        private def announce : Nil
          Audit.record("vm.moved", @actor, name, @details)
          Repo.publish_state(@vm.id)
          Events.publish("vm:#{name}", "moved", {host_id: @move.target_host_id, host: @details["to"], address: @details["address"], ipv6: @details["ipv6"]?})
        end

        private def attempt(what : String, & : -> _) : Nil
          yield
        rescue error
          Log.warn(exception: error) { "couldn't #{what}: #{error.message}" }
          @reporter.log("#{name} has moved, but Hot Dish couldn't #{what}: #{error.message}")
        end
      end
    end
  end
end

module Hotdish
  class LocalHost < Host
    class RescueDisk
      def prepare_rescue_disk(dir : String, base : String, reporter : Jobs::Reporter) : Nil
        copy = File.join(dir, RescueState::BASE_FILE)
        overlay = File.join(dir, RescueState::OVERLAY_FILE)
        File.delete?(overlay)
        unless File.exists?(copy)
          reporter.log("copying #{File.basename(base)} for the rescue system")
          partial = "#{copy}.partial"
          File.delete?(partial)
          Shell.run!("cp", ["--reflink=auto", base, partial], timeout: 30.minutes)
          File.rename(partial, copy)
        end
        format = Parsers::ImageInfo.format(Shell.run!("qemu-img", ["info", "--force-share", "--output=json", copy], timeout: Virsh::QUICK).stdout)
        Shell.run!("qemu-img", ["create", "-f", "qcow2", "-F", format, "-b", copy, overlay, RESCUE_DISK_SIZE], timeout: 2.minutes)
      end

      def write_rescue_seed(name : String, spec : HostTypes::RescueSpec, dir : String) : String
        nonce = Random::Secure.hex(6)
        rendered = RescueSeed.render(name, spec, nonce)
        user_data = File.join(dir, "user-data")
        meta_data = File.join(dir, "meta-data")
        network_config = File.join(dir, "network-config")
        iso = File.join(dir, RescueState::SEED_FILE)
        begin
          File.write(user_data, rendered[:user_data], perm: 0o600)
          File.write(meta_data, rendered[:meta_data], perm: 0o600)
          args = [] of String
          unless rendered[:network_config].empty?
            File.write(network_config, rendered[:network_config], perm: 0o600)
            args << "--network-config=#{network_config}"
          end
          File.delete?(iso)
          Shell.run!("cloud-localds", args + [iso, user_data, meta_data], timeout: 2.minutes)
          File.chmod(iso, 0o600)
        ensure
          File.delete?(user_data)
          File.delete?(meta_data)
          File.delete?(network_config)
        end
        nonce
      end

      def attach_rescue_disk(name : String, original : String, reporter : Jobs::Reporter) : Nil
        device = RescueXml.disk_device(original, RESCUE_TARGET, Paths.disk(name))
        Virsh.run!(["attach-device", name, "/dev/stdin", "--live"], input: device, timeout: Virsh::DEFAULT_TIMEOUT)
        reporter.log("attached #{name}'s own disk to the rescue system as /dev/#{RESCUE_TARGET}")
      end

      def rescue_disk_attached?(name : String, original : String) : Bool
        source = RescueXml.primary_source(original, Paths.disk(name)) || return false
        rows = Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
        rows.any? { |row| row.source == source }
      end
    end
  end
end

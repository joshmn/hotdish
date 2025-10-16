require "baked_file_system"
require "file_utils"

module Hotdish
  module Remote
    class Installer
      class Files
        extend BakedFileSystem

        bake_folder "../../../../deploy"

        MODES = {
          "install.sh"      => 0o755,
          "hotdish-helper"  => 0o755,
          "sudoers"         => 0o644,
          "hotdish.service" => 0o644,
          "libvirt-guests"  => 0o644,
          "config.yml"      => 0o644,
          "uninstall.sh"    => 0o755,
        }

        def self.names : Array(String)
          MODES.keys
        end

        def self.read(name : String) : String
          get("/#{name}").gets_to_end
        end

        def self.write_to(dir : String) : Nil
          Dir.mkdir_p(dir)
          MODES.each do |name, mode|
            path = File.join(dir, name)
            File.write(path, read(name))
            File.chmod(path, mode)
          end
        end
      end
    end
  end
end

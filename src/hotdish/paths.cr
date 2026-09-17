module Hotdish
  module Paths
    class_property root : String = ENV.fetch("HOTDISH_ROOT", "/var/lib/hotdish")
    class_property etc : String = ENV.fetch("HOTDISH_ETC", "/etc/hotdish")

    def self.controller : String
      File.join(root, "controller")
    end

    def self.host : String
      File.join(root, "host")
    end

    def self.database : String
      File.join(controller, "hotdish.db")
    end

    def self.database_backups : String
      File.join(controller, "backups")
    end

    def self.recordings : String
      File.join(controller, "recordings")
    end

    def self.keys : String
      File.join(controller, "keys")
    end

    def self.agent_database : String
      File.join(host, "agent.db")
    end

    def self.disks : String
      File.join(host, "disks")
    end

    def self.images : String
      File.join(host, "images")
    end

    def self.seeds : String
      File.join(host, "seeds")
    end

    def self.scratch : String
      File.join(host, "scratch")
    end

    def self.console_logs : String
      File.join(host, "console")
    end

    def self.rescues : String
      File.join(host, "rescue")
    end

    def self.agent_keys : String
      File.join(host, "keys")
    end

    def self.disk(vm_name : String) : String
      File.join(disks, "#{vm_name}.qcow2")
    end

    def self.data_disk(vm_name : String, disk_name : String) : String
      File.join(disks, "#{vm_name}_#{disk_name}.qcow2")
    end

    def self.console_log(vm_name : String) : String
      File.join(console_logs, "#{vm_name}.log")
    end

    def self.config_file : String
      File.join(etc, "config.yml")
    end

    def self.secret_key : String
      File.join(etc, "secret.key")
    end

    def self.helper : String
      ENV.fetch("HOTDISH_HELPER", "/usr/local/lib/hotdish/hotdish-helper")
    end

    def self.controller_dirs : Array(String)
      [controller, database_backups, recordings, keys]
    end

    def self.host_dirs : Array(String)
      [host, disks, images, seeds, scratch, console_logs, agent_keys]
    end
  end
end

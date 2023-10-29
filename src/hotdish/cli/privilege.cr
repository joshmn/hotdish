require "./errors"

lib LibPrivilege
  fun getuid : UInt32
end

module Hotdish
  module CLI
    module Privilege
      class_property reexec : Proc(String, Array(String), Nil) = ->(command : String, argv : Array(String)) do
        executable = Process.executable_path || "hotdish"
        Process.exec("runuser", ["-u", "hotdish", "--", executable, command] + argv)
      end

      def self.root? : Bool
        LibPrivilege.getuid == 0
      end

      def self.hotdish_user? : Bool
        File.read_lines("/etc/passwd").any?(&.starts_with?("hotdish:"))
      rescue File::Error
        false
      end

      def self.run_as_hotdish(command : String, argv : Array(String)) : Nil
        return unless root? && hotdish_user?
        reexec.call(command, argv)
      end

      def self.refuse_root(command : String) : Nil
        return unless root? && hotdish_user?
        raise Failure.new("don't run #{command} as root, it would leave root-owned files in hotdish's folders. start the service with systemctl start hotdish, or run: sudo -u hotdish hotdish #{command}")
      end
    end
  end
end

module Hotdish
  class FakeHost < Host
    class GuestShell
      def initialize(@fake : State)
      end

      def canned(name : String, command : String, input : String? = nil) : HostTypes::ExecResult
        domain = @fake.fetch(name)
        text = command.strip
        case text
        when "uname -a"
          ok("Linux #{name} 6.8.0-45-generic #45-Ubuntu SMP PREEMPT_DYNAMIC Fri Aug 30 12:02:04 UTC 2024 aarch64 aarch64 aarch64 GNU/Linux\n")
        when "uname -r"
          ok("6.8.0-45-generic\n")
        when "hostname", "hostname -s"
          ok("#{name}\n")
        when "whoami", "id -un"
          ok("root\n")
        when "id"
          ok("uid=0(root) gid=0(root) groups=0(root)\n")
        when "pwd"
          ok("/root\n")
        when "date"
          ok("#{Time.utc.to_s("%a %b %e %H:%M:%S UTC %Y")}\n")
        when "uptime"
          ok(" #{Time.utc.to_s("%H:%M:%S")} up 3 days,  4:12,  1 user,  load average: 0.08, 0.04, 0.01\n")
        when "cat /etc/os-release"
          ok("PRETTY_NAME=\"Ubuntu 24.04.1 LTS\"\nNAME=\"Ubuntu\"\nVERSION_ID=\"24.04\"\nVERSION=\"24.04.1 LTS (Noble Numbat)\"\nID=ubuntu\nID_LIKE=debian\n")
        when "cloud-init status --wait"
          ok("status: done\n")
        when "true", "netplan apply", GuestNet::Scripts::NM_ACTIVATE.strip
          ok("")
        when "false"
          HostTypes::ExecResult.new(1, "", "")
        when /\Aecho (.*)\z/
          ok("#{$1.strip("'\"")}\n")
        when "cat"
          ok(input || "")
        when /\Acat (\S+)\z/
          if file = domain.files[$1]?
            ok(file[0])
          else
            HostTypes::ExecResult.new(1, "", "cat: #{$1}: No such file or directory\n")
          end
        else
          HostTypes::ExecResult.new(127, "", "bash: line 1: #{text.split.first? || text}: command not found\n")
        end
      end

      private def ok(stdout : String) : HostTypes::ExecResult
        HostTypes::ExecResult.new(0, stdout, "")
      end

      def command_line(argv : Array(String)) : String
        if argv.size >= 3 && {"/bin/bash", "bash", "/bin/sh", "sh"}.includes?(argv[0]) && {"-c", "-lc", "-ic"}.includes?(argv[1])
          argv[2]
        else
          argv.join(" ")
        end
      end
    end
  end
end

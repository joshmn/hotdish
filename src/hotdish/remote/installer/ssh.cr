require "file_utils"
require "random/secure"
require "./request"

module Hotdish
  module Remote
    class Installer
      class Ssh
        CONNECT_TIMEOUT = 15

        getter request : Request
        getter dir : String
        getter known_hosts : String
        getter key_path : String?

        def self.open(request : Request, & : Ssh -> T) : T forall T
          dir = File.join(Dir.tempdir, "hotdish-ssh-#{Random::Secure.hex(8)}")
          Dir.mkdir(dir, 0o700)
          ssh = new(request, dir)
          begin
            ssh.prepare
            yield ssh
          ensure
            ssh.cleanup
          end
        end

        def initialize(@request : Request, @dir : String)
          @known_hosts = File.join(@dir, "known_hosts")
          @key_path = nil
        end

        def prepare : Nil
          File.open(@known_hosts, "w", perm: 0o600) { }
          if key = request.private_key
            path = File.join(dir, "key")
            File.open(path, "w", perm: 0o600) { |file| file << key }
            @key_path = path
          end
        end

        def cleanup : Nil
          close_master
          FileUtils.rm_rf(dir)
        end

        def control_path : String
          File.join(dir, "cm-%C")
        end

        def close_master : Nil
          Shell.run("ssh", ["-F", "/dev/null", "-p", request.port.to_s, "-o", "ControlPath=#{control_path}", "-O", "exit", target], timeout: 10.seconds)
        rescue
          nil
        end

        def env : Hash(String, String)?
          password = request.password
          password ? {"SSHPASS" => password} : nil
        end

        def secrets : Array(String)
          [request.password, request.private_key].compact
        end

        def options : Array(String)
          list = [
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "UserKnownHostsFile=#{known_hosts}",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "ConnectTimeout=#{CONNECT_TIMEOUT}",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=6",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "LogLevel=ERROR",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=#{control_path}",
            "-o", "ControlPersist=120",
          ]
          if path = key_path
            list.concat(["-i", path, "-o", "IdentitiesOnly=yes", "-o", "PasswordAuthentication=no", "-o", "BatchMode=yes"])
          else
            list.concat(["-o", "PreferredAuthentications=password,keyboard-interactive", "-o", "PubkeyAuthentication=no", "-o", "NumberOfPasswordPrompts=1"])
          end
          list
        end

        def target : String
          "#{request.username}@#{request.address}"
        end

        def scp_target(path : String) : String
          host = request.address.includes?(':') ? "[#{request.address}]" : request.address
          "#{request.username}@#{host}:#{path}"
        end

        def wrap(command : String, args : Array(String)) : {String, Array(String)}
          request.password? ? {"sshpass", ["-e", command] + args} : {command, args}
        end

        def ssh_command(remote : String) : {String, Array(String)}
          wrap("ssh", ["-F", "/dev/null", "-p", request.port.to_s, "-T"] + options + [target, remote])
        end

        def scp_command(sources : Array(String), destination : String, recursive : Bool = false) : {String, Array(String)}
          args = ["-F", "/dev/null", "-P", request.port.to_s, "-q"]
          args << "-r" if recursive
          wrap("scp", args + options + sources + [scp_target(destination)])
        end

        def exec(remote : String, input : String? = nil, timeout : Time::Span = 90.seconds, redact : Array(String) = [] of String) : Shell::Result
          command, args = ssh_command(remote)
          Shell.run(command, args, input: input, env: env, redact: secrets + redact, timeout: timeout)
        end

        def exec!(remote : String, input : String? = nil, timeout : Time::Span = 90.seconds, redact : Array(String) = [] of String) : Shell::Result
          result = exec(remote, input, timeout, redact)
          raise Failure.new(Ssh.explain(result.stderr, request, result.exit_code)) unless result.success?
          result
        end

        def copy(sources : Array(String), destination : String, recursive : Bool = false, timeout : Time::Span = 10.minutes) : Nil
          command, args = scp_command(sources, destination, recursive)
          result = Shell.run(command, args, env: env, redact: secrets, timeout: timeout)
          raise Failure.new("couldn't copy files to the host: #{Ssh.explain(result.stderr, request, result.exit_code)}") unless result.success?
        end

        def fingerprint : String?
          result = Shell.run("ssh-keygen", ["-l", "-f", known_hosts], timeout: 10.seconds)
          return nil unless result.success?
          result.stdout.lines.first?.try(&.strip.presence)
        end

        def stream(remote : String, redact : Array(String) = [] of String, & : String -> Nil) : Int32
          command, args = ssh_command(remote)
          reader, writer = IO.pipe
          process = begin
            Process.new(command, args, env: env, input: Process::Redirect::Close, output: writer, error: writer)
          rescue error : File::NotFoundError | IO::Error
            writer.close
            reader.close
            raise Failure.new("couldn't start #{command}: #{error.message}")
          end
          writer.close
          known = secrets + redact
          begin
            reader.each_line do |line|
              yield Shell.redact(line.chomp, known)
            end
          ensure
            reader.close
            process.terminate rescue nil unless process.terminated?
          end
          status = process.wait
          status.normal_exit? ? status.exit_code : 128 + (status.exit_signal?.try(&.value) || 0)
        end

        def self.explain(stderr : String, request : Request, exit_code : Int32 = 255) : String
          text = stderr.strip
          case
          when text.includes?("Permission denied"), exit_code == 5
            request.password? ? "the host refused that username and password" : "the host refused that username and key"
          when text.includes?("Connection refused")
            "nothing is answering SSH on port #{request.port} at #{request.address}. Check the address and that SSH is running"
          when text.includes?("Could not resolve hostname")
            "couldn't find a host called #{request.address}"
          when text.includes?("timed out"), text.includes?("No route to host"), text.includes?("Network is unreachable"), exit_code == 124
            "couldn't reach #{request.address} on port #{request.port}. Check the address, and that this panel can get to it"
          when text.includes?("REMOTE HOST IDENTIFICATION HAS CHANGED")
            "the host's SSH key changed partway through, so Hot Dish stopped"
          when text.empty?
            "ssh failed with exit code #{exit_code}"
          else
            "ssh said: #{Shell.redact(text.lines.last(3).join(" "), [request.password, request.private_key].compact)}"
          end
        end
      end
    end
  end
end

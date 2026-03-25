require "../config"
require "../paths"
require "../shell"
require "./errors"
require "./args"
require "./privilege"

module Hotdish
  module CLI
    module Repoint
      WRONG_PANEL = "wrong panel"

      class_property probe : Proc(String, String?) = ->(url : String) { Repoint.check(url) }
      class_property restart : Proc(Bool) = -> { Shell.run("systemctl", ["restart", "hotdish"], timeout: 1.minute).success? }
      class_property root : Proc(Bool) = -> { Privilege.root? }

      def self.run(options : Args::Repoint, config_path : String = Paths.config_file) : Int32
        files = Remote::Agent::Files
        link = files.load_link
        raise Failure.new("this machine isn't a host that was added to a panel, so there's nothing to repoint") unless link && files.enrolled?
        url = begin
          Remote.public_url_for(options.url)
        rescue error : Remote::Error
          raise Failure.new(error.message || "that isn't a usable address")
        end
        as_root = root.call
        raise Failure.new("this needs root, run: sudo hotdish agent repoint #{url}") unless as_root || File::Info.writable?(files.link)
        problem = probe.call(url)
        if problem == WRONG_PANEL
          raise Failure.new("something answers at #{url}, but it isn't the panel this host belongs to, so nothing changed. check the address, or add this host to the new panel again")
        end
        config = Config.load(config_path) rescue Config.new
        updated = link.repoint(url, link.dial_urls(config.panel_url).first?)
        files.save_link(updated)
        Shell.run("chown", ["hotdish:hotdish", files.link]) if as_root && Privilege.hotdish_user?
        update_config(config_path, url) if as_root
        puts problem ? "couldn't reach the panel at #{url} right now (#{problem}), but saved it anyway and the agent keeps trying" : "the panel answered at #{url}"
        fallback = updated.fallback_urls.empty? ? "" : ", with #{updated.fallback_urls.join(", ")} as backup if that doesn't answer"
        puts "this host dials #{url} from now on#{fallback}"
        if options.restart && as_root
          puts restart.call ? "restarted hotdish" : "couldn't restart hotdish, run: sudo systemctl restart hotdish"
        else
          puts "restart hotdish to switch over now: sudo systemctl restart hotdish"
        end
        0
      end

      def self.update_config(path : String, url : String) : Nil
        return unless File.file?(path)
        text = File.read(path)
        return unless text.matches?(/^panel_url:/m)
        File.write(path, text.gsub(/^panel_url:[^\n]*/m, "panel_url: #{url}"))
      end

      def self.check(url : String) : String?
        files = Remote::Agent::Files
        host, port = Remote::TLS.parse_url(url)
        context = Remote::TLS.pinned_client(files.controller, files.certificate, files.key, partial_chain: true)
        Remote::TLS.socket(host, port, context).close
        nil
      rescue error : OpenSSL::SSL::Error
        error.message.to_s.includes?("certificate verify failed") ? WRONG_PANEL : error.message
      rescue error
        error.message || error.class.name
      end
    end
  end
end

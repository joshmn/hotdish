require "../host/panel_types"

module Hotdish
  class LocalHost < Host
    PANEL_INSTALL_TIMEOUT = 8.minutes

    def panel_inbox : PanelInbox
      PanelInbox.new(File.join(Paths.host, "panel-move"))
    end

    def start_panel_bundle(upload_id : String, size_bytes : Int64) : Int64
      panel_rule { panel_inbox.start(upload_id, size_bytes) }
    end

    def panel_bundle_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
      panel_rule { panel_inbox.chunk(upload_id, offset, data) }
    end

    def install_panel(upload_id : String, sha256 : String, passphrase : String, agent_port : Int32) : PanelInstalled
      inbox = panel_inbox
      bundle = panel_rule { inbox.finish(upload_id, sha256) }
      command, args = privileged(["panel-install", bundle, agent_port.to_s])
      result = Shell.run(command, args, input: "#{passphrase}\n", timeout: PANEL_INSTALL_TIMEOUT)
      File.delete?(bundle)
      output = [result.stdout.strip, result.stderr.strip].reject(&.empty?).join("\n")
      raise Error.new("the panel didn't install on #{@name}: #{output.lines.last? || "exit #{result.exit_code}"}") unless result.success?
      PanelInstalled.new(output.lines.last? || "the panel is running on #{@name}", output)
    end

    def abort_panel_bundle(upload_id : String) : Nil
      panel_rule { panel_inbox.abort(upload_id) }
    end

    def remove_panel : Nil
      command, args = privileged(["panel-remove"])
      result = Shell.run(command, args, timeout: 2.minutes)
      raise Error.new("couldn't take the panel back off #{@name}: #{result.stderr.strip.presence || result.stdout.strip.presence || "exit #{result.exit_code}"}") unless result.success?
    end

    def takes_panel? : Bool
      true
    end

    private def panel_rule(&)
      yield
    rescue error : PanelInbox::Error
      raise Error.new(error.message || "the panel bundle was refused")
    end
  end
end

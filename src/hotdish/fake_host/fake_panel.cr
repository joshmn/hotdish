require "../host"
require "../host/panel_types"

module Hotdish
  class FakeHost < Host
    property panel_install_error : String? = nil
    property panel_install_lost = false
    property panel_installs = [] of String
    property panel_removed = 0

    def panel_inbox : PanelInbox
      @panel_inbox ||= PanelInbox.new(File.join(Dir.tempdir, "hotdish-fake-panel-#{Process.pid}-#{@id}-#{object_id}"))
    end

    @panel_inbox : PanelInbox? = nil

    def start_panel_bundle(upload_id : String, size_bytes : Int64) : Int64
      fake_panel_rule { panel_inbox.start(upload_id, size_bytes) }
    end

    def panel_bundle_chunk(upload_id : String, offset : Int64, data : Bytes) : Int64
      fake_panel_rule { panel_inbox.chunk(upload_id, offset, data) }
    end

    def install_panel(upload_id : String, sha256 : String, passphrase : String, agent_port : Int32) : PanelInstalled
      bundle = fake_panel_rule { panel_inbox.finish(upload_id, sha256) }
      File.delete?(bundle)
      if problem = @panel_install_error
        raise Error.new("the panel didn't install on #{@name}: #{problem}")
      end
      @panel_installs << upload_id
      raise AgentUnavailable.new("#{@name} didn't answer install_panel before it timed out") if @panel_install_lost
      PanelInstalled.new("the panel is running on #{@name}", "imported the panel\nstarted hotdish-panel\nthe panel answers on 127.0.0.1:8040")
    end

    def abort_panel_bundle(upload_id : String) : Nil
      fake_panel_rule { panel_inbox.abort(upload_id) }
    end

    def remove_panel : Nil
      @panel_removed += 1
    end

    def takes_panel? : Bool
      true
    end

    private def fake_panel_rule(&)
      yield
    rescue error : PanelInbox::Error
      raise Error.new(error.message || "the panel bundle was refused")
    end
  end
end

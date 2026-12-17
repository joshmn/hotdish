require "./panel_move/readiness"
require "./panel_move/start"
require "./panel_move/transfer"
require "./panel_move/answer"
require "./panel_move/adoption"

require "digest/sha256"
require "file_utils"
require "./remote"
require "./move"
require "./export"
require "./tls"
require "./pki"
require "../jobs/runner"

module Hotdish
  module Remote
    module PanelMove
      Log = ::Log.for("panel-move")

      KIND          = "panel.move"
      JOB           = "panel.move.job"
      INCOMING      = "panel.move.incoming_job"
      FORGET_LOCAL  = "panel.move.forget_local"
      TARGET        = "panel.move.host_id"
      MOVED_TO      = "panel.moved_to"
      MOVED_URL     = "panel.moved_url"
      CHUNK         = 1024 * 1024
      ANSWER_WAIT   = 90.seconds
      ANSWER_PAUSE  = 3.seconds
      HANDOFF_DELAY = 2.seconds

      alias Exporter = Proc(String, String, Nil)
      alias AnswerCheck = Proc(String, Bool)
      alias Handoff = Proc(Nil)

      class_property exporter : Exporter = ->(path : String, passphrase : String) { Export.write(path, passphrase); nil }
      class_property answer_check : AnswerCheck = ->(url : String) { answers?(url) }
      class_property handoff : Handoff = -> { hand_off_default; nil }
      class_property answer_wait : Time::Span = ANSWER_WAIT
      class_property answer_pause : Time::Span = ANSWER_PAUSE

      record Target, id : Int64, name : String, address : String

      def self.moved_to : String?
        Settings.string(MOVED_TO).presence
      end

      def self.moved_url : String?
        Settings.string(MOVED_URL).presence
      end

      def self.moving_job : Int64?
        id = Settings.string(JOB).to_i64?
        return unless id
        job = Jobs.find(id)
        job && job.status.in?("queued", "running", "waiting") ? id : nil
      end

      def self.moving? : Bool
        !moving_job.nil?
      end

      def self.target(host_id : Int64) : Target?
        Readiness.new.target(host_id)
      end

      def self.default_address(target : Target) : String
        Readiness.new.default_address(target)
      end

      def self.local_vm_count : Int64
        Readiness.new.local_vm_count
      end

      def self.refusal(host_id : Int64, registry : SessionRegistry = Controller.registry, running : Int32 = Jobs.running_count) : String?
        Readiness.new.refusal(host_id, registry, running)
      end

      def self.start(host_id : Int64, address : String, actor : Audit::Actor, registry : SessionRegistry = Controller.registry) : Int64
        Start.new(host_id, address, actor, registry).call
      end

      def self.run(reporter : Jobs::Reporter, target : Target, address : String, url : String, actor : Audit::Actor, registry : SessionRegistry) : Nil
        Transfer.new.run(reporter, target, address, url, actor, registry)
      end

      def self.send_bundle(reporter : Jobs::Reporter, remote : Host, upload_id : String, path : String, size : Int64) : String
        Transfer.new.send_bundle(reporter, remote, upload_id, path, size)
      end

      def self.size_text(bytes : Int64) : String
        Transfer.new.size_text(bytes)
      end

      def self.wait_for_answer(url : String) : Bool
        Answer.new.wait_for_answer(url)
      end

      def self.answers?(url : String) : Bool
        Answer.new.answers?(url)
      end

      def self.hand_off_default : Nil
        Log.info { "the panel moved to #{moved_to}, letting go of the hosts and restarting to show the moved page" }
        Controller.stop
        Controller.registry.sessions.values.each do |session|
          session.close rescue nil
        end
        sleep 1.second
        exit 3
      end

      def self.adopt_on_boot : Nil
        Adoption.new.adopt_on_boot
      end
    end
  end
end

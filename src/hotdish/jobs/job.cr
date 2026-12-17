module Hotdish
  module Jobs
    record Job,
      id : Int64,
      host_id : Int64,
      vm_id : Int64?,
      vm_name : String?,
      kind : String,
      status : String,
      phase : String?,
      percent : Float64?,
      bytes_done : Int64?,
      bytes_total : Int64?,
      rate : Int64?,
      eta_seconds : Int64?,
      params : String,
      error : String?,
      legacy_log : String,
      actor : String,
      created_at : Int64,
      started_at : Int64?,
      finished_at : Int64?,
      source_ip : String? = nil,
      token_name : String? = nil,
      subject_type : String? = nil,
      subject_id : Int64? = nil,
      subject_label : String? = nil do
      COLUMNS = "id, host_id, vm_id, vm_name, kind, status, phase, percent, bytes_done, bytes_total, rate, eta_seconds, params, error, log, actor, created_at, started_at, finished_at, source_ip, token_name, subject_type, subject_id, subject_label"

      def self.from_rs(rs : DB::ResultSet) : Job
        new(rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(String?), rs.read(String), rs.read(String),
          rs.read(String?), rs.read(Float64?), rs.read(Int64?), rs.read(Int64?), rs.read(Int64?), rs.read(Int64?),
          rs.read(String), rs.read(String?), rs.read(String), rs.read(String), rs.read(Int64), rs.read(Int64?), rs.read(Int64?),
          rs.read(String?), rs.read(String?), rs.read(String?), rs.read(Int64?), rs.read(String?))
      end

      def log : String
        Lines.text(id, legacy_log, created_at)
      end

      def lines : Array(Line)
        Lines.for(id)
      end

      def subject : Subject
        type = subject_type
        label = subject_label
        return Subject.new(type, subject_id, label || "#{type.tr("_", " ")} #{subject_id}") if type
        if id = vm_id
          return Subject.vm(id, vm_name || "vm #{id}")
        end
        return Subject.vm(nil, vm_name.as(String)) if vm_name
        Subject.new(Subject::HOST, host_id, "host #{host_id}")
      end

      def text_params : Hash(String, String)
        parsed = JSON.parse(params).as_h? || return {} of String => String
        parsed.compact_map { |key, value| value.as_s?.try { |text| {key, text} } }.to_h
      rescue JSON::ParseException
        {} of String => String
      end

      def audit_actor : Audit::Actor
        Audit::Actor.new(actor, source_ip, token_name)
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "id", id
          json.field "host_id", host_id
          json.field "vm_id", vm_id
          json.field "vm_name", vm_name
          json.field "kind", kind
          json.field "status", status
          json.field "phase", phase
          json.field "percent", percent
          json.field "bytes_done", bytes_done
          json.field "bytes_total", bytes_total
          json.field "rate", rate
          json.field "eta_seconds", eta_seconds
          json.field "params", params
          json.field "error", error
          json.field "log", log
          json.field "actor", actor
          json.field "source_ip", source_ip
          json.field "token_name", token_name
          json.field "subject", subject
          json.field "created_at", created_at
          json.field "started_at", started_at
          json.field "finished_at", finished_at
        end
      end

      def finished? : Bool
        status.in?("succeeded", "failed", "cancelled")
      end

      def waiting? : Bool
        status == "waiting"
      end
    end
  end
end

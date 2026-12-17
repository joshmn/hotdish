module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record Item, backup : BK::Backup?, job : ::Hotdish::Jobs::Job?, chain : ChainInfo? = nil do
          def full : Bool
            backup.try(&.full?) || false
          end

          def bytes : Int64
            backup.try(&.total_bytes) || 0_i64
          end

          def running? : Bool
            if stored = backup
              return stored.running?
            end
            job.try { |active| !active.finished? } || false
          end

          def taken_at : Int64
            backup.try(&.started_at) || job.try { |active| active.started_at || active.created_at } || 0_i64
          end

          def how : String
            kind = backup.try(&.kind) || job.try { |active| BackupsPresenter.job_kind(active) } || "scheduled"
            kind == "manual" ? "Manual" : "Scheduled"
          end

          def status : String
            return "running" if running?
            backup.try(&.status) || "running"
          end

          def percent : Float64?
            job.try(&.percent)
          end

          def phase : String
            job.try(&.phase) || "starting"
          end

          def restorable? : Bool
            return false unless backup.try(&.restorable?)
            !chain.try(&.broken)
          end

          def deletable? : Bool
            (chain.try(&.dependents) || 0) == 0
          end

          def manifest? : Bool
            !backup.try(&.manifest).nil?
          end
        end
      end
    end
  end
end

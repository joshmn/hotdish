module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record RestorePoint, position : Int32, at : Int64, backup : Item?, snapshot : SnapshotsPresenter::Row? do
          def backup? : Bool
            !backup.nil?
          end

          def kind : String
            backup? ? "backup" : "snapshot"
          end

          def kind_label : String
            backup? ? "Backup" : "Snapshot"
          end

          def backup_id : Int64?
            backup.try(&.backup).try(&.id)
          end

          def dom_id : String
            if id = backup_id
              "restore_point_backup_#{id}"
            elsif row = snapshot
              "restore_point_snapshot_#{row.name}"
            else
              "restore_point_#{position}"
            end
          end
        end
      end
    end
  end
end

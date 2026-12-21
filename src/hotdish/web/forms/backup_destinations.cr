module Hotdish
  module Web
    module Forms
      module BackupDestinations
        def self.ids(form : HTTP::Params) : Array(Int64)
          form.fetch_all("destinations[]").map { |text| text.to_i64? || raise Backups::ValidationError.new("Choose a destination from the list.") }.uniq!
        end

        def self.apply(form : HTTP::Params, actor : Audit::Actor) : String
          case form["operation"]?
          when "defaults"
            Backups::Destinations.select(ids(form), actor)
            "Saved the default destinations."
          when "tune"
            options = HostTypes::TransferOptions.new(number(form, "concurrency"), number(form, "part_mib"), number(form, "upload_kib"), number(form, "download_kib"))
            Backups::Destinations.tune(id(form), options, actor)
            "Saved the transfer settings. They apply to the next job."
          when "test"
            Backups::Destinations.test(id(form), actor)
            "Wrote, read and deleted a test file."
          when "speed_test"
            Hotdish.application.speed_tests.start(id(form), number(form, "size_mib"), actor)
            "Started a speed test from the panel."
          when "cancel_speed_test"
            Hotdish.application.speed_tests.cancel(id(form), value(form, "token"))
            "Stopping the speed test."
          when "remove"
            Backups::Destinations.remove(id(form), value(form, "confirm"), actor)
            "Removed the destination."
          when "rotate"
            Backups::Destinations.rotate(id(form), value(form, "access_key"), value(form, "secret"), value(form, "host_key"), actor)
            "Updated the credentials."
          when "add"
            kind = value(form, "kind")
            prefix = value(form, "prefix").rstrip('/')
            secret = value(form, "secret").gsub("\r\n", "\n")
            config = if kind == "s3"
                       HostTypes::S3Target.new(value(form, "endpoint"), value(form, "region").presence || S3::DEFAULT_REGION, value(form, "bucket"), S3.normalize_prefix(prefix), value(form, "access_key"), secret, form["path_style"]? == "on")
                     else
                       HostTypes::SftpTarget.new(value(form, "host").downcase, value(form, "port").to_i? || 0, value(form, "user"), prefix, secret, value(form, "host_key"))
                     end
            Backups::Destinations.add(value(form, "name"), kind, config, actor)
            "Added the destination. Test it before running a backup."
          else
            raise Backups::ValidationError.new("Choose a destination action.")
          end
        end

        private def self.number(form : HTTP::Params, key : String) : Int32
          value(form, key).to_i? || raise Backups::ValidationError.new("Enter whole numbers for the transfer settings.")
        end

        private def self.id(form : HTTP::Params) : Int64
          value(form, "id").to_i64? || raise Backups::ValidationError.new("Choose a destination.")
        end

        private def self.value(form : HTTP::Params, key : String) : String
          form[key]?.to_s.strip
        end
      end
    end
  end
end

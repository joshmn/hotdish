require "json"
require "../host"
require "../hosts"
require "../audit"
require "../events"
require "../jobs/runner"
require "./errors"
require "./images"
require "./systems"
require "./rescue"
require "./cached_images"

module Hotdish
  module VMs
    class ImageInUseError < Error
    end

    module HostImages
      record Row,
        file : String,
        image_id : Int64?,
        os_id : String?,
        label : String,
        arch : String,
        state : String,
        size_bytes : Int64?,
        downloaded_at : Int64?,
        published : String?,
        sha256 : String?,
        source_url : String?,
        used_by : Array(String),
        rescue_for : Array(String),
        custom : Bool,
        enabled : Bool do
        include JSON::Serializable

        def downloaded? : Bool
          state != "missing"
        end

        def missing? : Bool
          state == "missing"
        end

        def in_use? : Bool
          !used_by.empty? || !rescue_for.empty?
        end
      end

      record Listing, host_id : Int64, host_name : String, arch : String, rows : Array(Row), error : String?

      def self.listing(host : Host) : Listing
        arch = Images.arch_for(host)
        files = [] of HostTypes::ImageFile
        error = nil
        begin
          raise Host::Error.new(host.images_refusal) unless host.supports?("images")
          files = host.list_images
        rescue failure : Host::Error
          error = failure.message || "couldn't list the images on #{host.name}"
        end
        Listing.new(host.id, host.name, arch, rows(host, arch, files, error.nil?), error)
      end

      def self.rows(host : Host, arch : String, files : Array(HostTypes::ImageFile), listed : Bool) : Array(Row)
        on_disk = files.to_h { |file| {file.file, file} }
        vms = Repo.for_host(host.id)
        rows = [] of Row
        claimed = Set(String).new
        images = Images.all.select { |image| !image.iso? && image.arch == arch }
        images.each do |image|
          file_name = image.file_name
          found = on_disk[file_name]?
          used = vms.select { |vm| vm.image_id == image.id }.map(&.name).sort
          rescue_for = rescue_users(host, image, vms)
          next unless image.enabled? || found || !used.empty?
          claimed << file_name
          state = found ? "downloaded" : (listed ? "missing" : "unknown")
          rows << build(file_name, image, state, found, used, rescue_for)
        end
        files.each do |file|
          next if claimed.includes?(file.file)
          owner = images.find { |image| image.custom? && file.file.starts_with?("#{image.name}-") }
          label = owner ? "Older copy of #{Images.label_for(owner)}" : file.file
          rows << Row.new(file.file, nil, owner.try(&.name), label, arch, owner ? "old" : "unused", file.size_bytes, file.downloaded_at || file.modified_at,
            file.published, file.sha256, file.source_url, [] of String, [] of String, owner.try(&.custom?) || false, false)
        end
        rows
      end

      def self.build(file_name : String, image : Image, state : String, found : HostTypes::ImageFile?, used : Array(String), rescue_for : Array(String)) : Row
        Row.new(file_name, image.id, Images.os_id_for(image), Images.label_for(image), image.arch, state,
          found.try(&.size_bytes), found.try { |file| file.downloaded_at || file.modified_at }, found.try(&.published),
          found.try(&.sha256), found.try(&.source_url) || image.source_url, used, rescue_for, image.custom?, image.enabled?)
      end

      def self.rescue_users(host : Host, image : Image, vms : Array(VM)) : Array(String)
        vms.compact_map do |vm|
          next if vm.image_id == image.id
          begin
            Rescue.rescue_image(vm, host).id == image.id ? vm.name : nil
          rescue Error
            nil
          end
        end.sort
      end

      def self.image_for(host : Host, os_id : String) : Image
        choice = Systems.find?(os_id) || raise ValidationError.new("there's no operating system called #{os_id.strip}. See the list at GET /api/v1/os")
        arch = Images.arch_for(host)
        Images.for_os_any?(choice.id, arch) || raise ValidationError.new("#{choice.label} isn't available for #{arch} hosts like #{host.name}")
      end

      def self.fetch(host : Host, image : Image, refresh : Bool, actor : Audit::Actor) : Int64
        kind = refresh ? "image.refresh" : "image.download"
        label = Images.label_for(image)
        raise ValidationError.new("#{label} is built for #{image.arch}, and #{host.name} is #{Images.arch_for(host)}") unless image.arch == Images.arch_for(host)
        raise ValidationError.new("that image can't be downloaded to a host") if image.iso? || image.source_url.empty?
        unless host.supports?("images")
          Audit.record(kind, actor, image.name, {"host" => host.name, "error" => host.images_refusal}, Audit::Result::Failed)
          raise Error.new(host.images_refusal)
        end
        details = {"host" => host.name, "label" => label, "url" => image.source_url}
        job_id = Jobs.enqueue(kind, host_id: host.id, actor: actor, params: {"image" => image.name, "host" => host.name}, subject: Jobs::Subject.image(image.id, label), slots: [host.id]) do |reporter|
          run_fetch(host, image, refresh, actor, reporter)
        end
        Audit.record(kind, actor, image.name, details.merge({"job_id" => job_id.to_s}))
        job_id
      end

      def self.run_fetch(host : Host, image : Image, refresh : Bool, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        label = Images.label_for(image)
        details = {"host" => host.name, "label" => label, "url" => image.source_url}
        reporter.check_cancelled!
        reporter.phase("#{refresh ? "refreshing" : "downloading"} #{label} on #{host.name}")
        file = host.fetch_image(Images.to_spec(image), reporter)
        unless image.custom?
          Hotdish.db.writer.exec("UPDATE images SET sha256 = ?, refreshed_at = unixepoch() WHERE id = ?", file.sha256, image.id) if file.sha256
        end
        Audit.record("image.downloaded", actor, image.name, details.merge({"sha256" => file.sha256 || "", "size_bytes" => file.size_bytes.to_s}))
        CachedImages.note(host.id, image)
      rescue error : Jobs::Cancelled
        raise error
      rescue error
        Audit.record("image.downloaded", actor, image.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed) if details
        raise error
      ensure
        Events.publish("images:#{host.id}", "changed", {image: image.name})
      end

      def self.install_waiting : Nil
        {"image.refresh", "image.download"}.each do |kind|
          Jobs::Slots.register(kind) do |job|
            params = Hash(String, String).from_json(job.params)
            name = params["image"]? || raise Error.new("job #{job.id} doesn't say which image to fetch")
            image = Images.all.find { |entry| entry.name == name } || raise Error.new("the image #{name} has been deleted")
            host = Hosts.get?(job.host_id) || raise Error.new("the host for job #{job.id} isn't connected")
            actor = job.audit_actor
            if params.has_key?("host")
              refresh = job.kind == "image.refresh"
              ->(reporter : Jobs::DatabaseReporter) { run_fetch(host, image, refresh, actor, reporter) }
            else
              ->(reporter : Jobs::DatabaseReporter) { ImageRefresher.run(image, host, actor, reporter) }
            end
          end
        end
      end

      def self.delete(host : Host, file : String, actor : Audit::Actor) : Nil
        name = file.strip
        raise ValidationError.new("give the name of the image file to delete") if name.empty?
        unless host.supports?("images")
          Audit.record("image.delete", actor, name, {"host" => host.name, "error" => host.images_refusal}, Audit::Result::Failed)
          raise Error.new(host.images_refusal)
        end
        arch = Images.arch_for(host)
        image = Images.all.find { |entry| !entry.iso? && entry.arch == arch && entry.file_name == name }
        details = {"host" => host.name}
        if image
          details["image"] = image.name
          vms = Repo.for_host(host.id)
          used = vms.select { |vm| vm.image_id == image.id }.map(&.name).sort
          rescue_for = rescue_users(host, image, vms)
          unless used.empty? && rescue_for.empty?
            message = refusal(host, Images.label_for(image), used, rescue_for)
            Audit.record("image.delete", actor, name, details.merge({"error" => message}), Audit::Result::Failed)
            raise ImageInUseError.new(message)
          end
        end
        begin
          host.delete_image(name)
        rescue error : Host::Error
          Audit.record("image.delete", actor, name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
          raise error
        end
        Audit.record("image.delete", actor, name, details)
        Events.publish("images:#{host.id}", "changed", {file: name})
      end

      def self.refusal(host : Host, label : String, used : Array(String), rescue_for : Array(String)) : String
        reasons = [] of String
        unless used.empty?
          reasons << "#{names(used)} #{used.size == 1 ? "was" : "were"} made from it and #{used.size == 1 ? "needs" : "need"} it to reinstall"
        end
        unless rescue_for.empty?
          reasons << "#{names(rescue_for)} #{rescue_for.size == 1 ? "boots" : "boot"} it for rescue mode"
        end
        "#{host.name} still needs #{label}: #{reasons.join(", and ")}"
      end

      def self.names(list : Array(String)) : String
        return list.first? || "" if list.size < 2
        "#{list[0..-2].join(", ")} and #{list.last}"
      end
    end
  end
end

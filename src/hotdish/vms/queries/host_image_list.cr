module Hotdish
  module VMs
    module Queries
      class HostImageList
        def listing(host : Host) : HostImages::Listing
          arch = Images.arch_for(host)
          files = [] of HostTypes::ImageFile
          error = nil
          begin
            raise Host::Error.new(host.images_refusal) unless host.supports?("images")
            files = host.list_images
          rescue failure : Host::Error
            error = failure.message || "couldn't list the images on #{host.name}"
          end
          HostImages::Listing.new(host.id, host.name, arch, rows(host, arch, files, error.nil?), error)
        end

        def rows(host : Host, arch : String, files : Array(HostTypes::ImageFile), listed : Bool) : Array(HostImages::Row)
          on_disk = files.to_h { |file| {file.file, file} }
          vms = Repo.for_host(host.id)
          rows = [] of HostImages::Row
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
            rows << HostImages::Row.new(file.file, nil, owner.try(&.name), label, arch, owner ? "old" : "unused", file.size_bytes, file.downloaded_at || file.modified_at,
              file.published, file.sha256, file.source_url, [] of String, [] of String, owner.try(&.custom?) || false, false)
          end
          rows
        end

        def build(file_name : String, image : Image, state : String, found : HostTypes::ImageFile?, used : Array(String), rescue_for : Array(String)) : HostImages::Row
          HostImages::Row.new(file_name, image.id, Images.os_id_for(image), Images.label_for(image), image.arch, state,
            found.try(&.size_bytes), found.try { |file| file.downloaded_at || file.modified_at }, found.try(&.published),
            found.try(&.sha256), found.try(&.source_url) || image.source_url, used, rescue_for, image.custom?, image.enabled?)
        end

        def rescue_users(host : Host, image : Image, vms : Array(VM)) : Array(String)
          vms.compact_map do |vm|
            next if vm.image_id == image.id
            begin
              Rescue.rescue_image(vm, host).id == image.id ? vm.name : nil
            rescue Error
              nil
            end
          end.sort
        end

        def image_for(host : Host, os_id : String) : Image
          choice = Systems.find?(os_id) || raise ValidationError.new("there's no operating system called #{os_id.strip}. See the list at GET /api/v1/os")
          arch = Images.arch_for(host)
          Images.for_os_any?(choice.id, arch) || raise ValidationError.new("#{choice.label} isn't available for #{arch} hosts like #{host.name}")
        end
      end
    end
  end
end

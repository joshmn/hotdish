module Hotdish
  module Isos
    class FolderSync
      def initialize(@host_id : Int64, @found : HostTypes::IsoFolder)
      end

      def call : Nil
        on_disk = @found.files.to_h { |file| {file.name, file} }
        known = Repo.for_host(@host_id).to_h { |iso| {iso.name, iso} }
        known.each_value do |iso|
          next unless iso.ready?
          next if on_disk.has_key?(iso.name)
          if Repo.users(iso.id).empty?
            Repo.delete(iso.id)
          else
            Repo.set_failed(iso.id, "#{iso.name} is no longer in #{@found.folder}")
          end
        end
        on_disk.each do |name, file|
          iso = known[name]?
          if iso.nil?
            Repo.found(@host_id, name, file.size_bytes)
          elsif iso.status == "failed" && iso.error.to_s.includes?("no longer in")
            Repo.rediscovered(iso.id, file.size_bytes)
          end
        end
      end
    end
  end
end

module Hotdish
  module Isos
    module Commands
      class RefreshListing
        def initialize(@host : Host)
        end

        def call : Listing
          folder = Folder.folder_for(@host.id)
          Repo.settle_stale(@host.id)
          unless @host.supports?("isos")
            return Listing.new(Repo.for_host(@host.id), folder, nil, nil, @host.iso_refusal)
          end
          found = @host.iso_folder(folder)
          FolderSync.new(@host.id, found).call
          Listing.new(Repo.for_host(@host.id), folder, found.free_bytes, found.total_bytes, nil)
        rescue error : Host::Error
          Listing.new(Repo.for_host(@host.id), Folder.folder_for(@host.id), nil, nil, error.message)
        end
      end
    end
  end
end

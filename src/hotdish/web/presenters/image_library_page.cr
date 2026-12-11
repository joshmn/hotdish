module Hotdish
  module Web
    module Presenters
      class ImageLibraryPage
        record HostImage, row : Hotdish::VMs::HostImages::Row, published : String?

        record Custom,
          image : Hotdish::VMs::Image,
          label : String,
          family : String,
          username : String,
          default : Bool,
          checksum_kind : String,
          checksum_value : String,
          users : Array(String)

        getter customs : Array(Custom)
        getter host_images : Array(HostImage)
        getter label_limit : Int32
        getter listing_error : String?

        def initialize(images : Array(Hotdish::VMs::Image), systems : Array(Hotdish::VMs::Systems::Choice), users : Hash(Int64, Array(String)), listing : Hotdish::VMs::HostImages::Listing?)
          choices = systems.to_h { |choice| {choice.id, choice} }
          @customs = images.map do |image|
            choice = choices[image.name]?
            algorithm, _, checksum = image.checksum.partition(':')
            Custom.new(image, Hotdish::VMs::Images.label_for(image), Hotdish::VMs::Systems.like_label(image.behaves_like), choice.try(&.username) || image.default_username, choice.try(&.default?) || false, algorithm, checksum, users.fetch(image.id, [] of String))
          end
          @host_images = listing ? listing.rows.map { |row| HostImage.new(row, row.published.try { |text| HTTP.parse_time(text) }.try(&.to_s("%b %-d, %Y"))) } : [] of HostImage
          @label_limit = Hotdish::VMs::CustomImages::LABEL_LIMIT
          @listing_error = listing.try(&.error).try { |error| VMPresenter.sentence(error) }
        end
      end
    end
  end
end

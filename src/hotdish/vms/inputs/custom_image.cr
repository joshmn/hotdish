module Hotdish
  module VMs
    module Inputs
      class CustomImage
        def slug_for(label : String) : String
          slug = label.downcase.gsub(/[^a-z0-9]+/, "-").strip('-')
          slug = slug[0, CustomImages::SLUG_LIMIT].rstrip('-')
          slug = slug.rchop(OsProfiles::ARM_SUFFIX).rstrip('-')
          raise ValidationError.new("give the image a name with at least one letter or number") if slug.empty?
          "#{CustomImages::PREFIX}#{slug}"
        end

        def file_for(id : String, url : String, checksum : String) : String
          "images/#{id}-#{Digest::SHA256.hexdigest("#{url}\n#{checksum}")[0, 12]}.img"
        end

        def check_label!(raw : String?) : String
          label = raw.to_s.strip
          raise ValidationError.new("give the image a name") if label.empty?
          raise ValidationError.new("image names can be at most #{CustomImages::LABEL_LIMIT} characters") if label.size > CustomImages::LABEL_LIMIT
          raise ValidationError.new("image names can't contain control characters") if label.each_char.any?(&.control?)
          label
        end

        def check_url!(raw : String?) : String
          link = raw.to_s.strip
          raise ValidationError.new("give the https link to the image file") if link.empty?
          uri = begin
            URI.parse(link)
          rescue URI::Error
            raise ValidationError.new("#{link} isn't a valid link")
          end
          raise ValidationError.new("image links have to start with https://") unless uri.scheme == "https" && uri.host.presence
          raise ValidationError.new("image links can't include a user name or password") if uri.user || uri.password
          file = File.basename(uri.path)
          raise ValidationError.new("that link has to point at a file") if file.empty? || file == "/"
          raise ValidationError.new("image links can be at most 2000 characters") if link.size > 2000
          link
        end

        def check_checksum!(raw : String?) : String
          raise ValidationError.new("give the SHA-256 or SHA-512 checksum from the download page. Hot Dish checks each download against it") if raw.to_s.strip.empty?
          sha256, sha512 = Isos.parse_checksum(raw)
          sha256 ? "sha256:#{sha256}" : "sha512:#{sha512}"
        end

        def check_like!(raw : String?) : String
          like = raw.to_s.strip.downcase
          return like if Systems::LIKES.has_key?(like)
          raise ValidationError.new("pick the family the image behaves like: ubuntu, debian or rhel")
        end

        def check_arch!(raw : String?) : String
          arch = raw.to_s.strip.downcase
          arch = "amd64" if arch == "x86_64"
          arch = "arm64" if arch == "aarch64"
          return arch if CustomImages::ARCHES.includes?(arch)
          raise ValidationError.new("pick the image's architecture: amd64 or arm64")
        end
      end
    end
  end
end

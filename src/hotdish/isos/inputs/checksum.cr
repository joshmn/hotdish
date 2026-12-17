module Hotdish
  module Isos
    module Inputs
      class Checksum
        def initialize(@raw : String?)
        end

        def call : {String?, String?}
          text = @raw.to_s.strip.downcase
          return {nil, nil} if text.empty?
          text = text.lchop("sha256:").lchop("sha512:").strip if text.starts_with?("sha256:") || text.starts_with?("sha512:")
          return {text, nil} if text.matches?(/\A[0-9a-f]{64}\z/)
          return {nil, text} if text.matches?(/\A[0-9a-f]{128}\z/)
          raise Error.new("a checksum is 64 hex characters for SHA-256 or 128 for SHA-512")
        end
      end
    end
  end
end

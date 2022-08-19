module Hotdish
  def self.delete_file?(path : Path | String) : Bool
    File.delete(path)
    true
  rescue File::NotFoundError
    false
  end
end

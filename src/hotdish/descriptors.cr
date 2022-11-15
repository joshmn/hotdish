module Hotdish
  def self.set_blocking(fd : Int32, blocking : Bool) : Nil
    flags = LibC.fcntl(fd, LibC::F_GETFL, 0)
    raise IO::Error.new("couldn't read descriptor flags: #{Errno.value.message}") if flags < 0
    flags = blocking ? flags & ~LibC::O_NONBLOCK : flags | LibC::O_NONBLOCK
    raise IO::Error.new("couldn't set descriptor flags: #{Errno.value.message}") if LibC.fcntl(fd, LibC::F_SETFL, flags) < 0
  end
end

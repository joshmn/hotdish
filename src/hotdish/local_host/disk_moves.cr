require "./disk_settler"
require "../host"
require "../paths"
require "../shell"
require "../disk_owner"
require "../disk_places"
require "../backups/checkpoints"
require "../backups/domain_xml"
require "./virsh"
require "./parsers"
require "./import_xml"

module Hotdish
  class LocalHost < Host
    DISK_MOVE_TIMEOUT = 60.seconds
  end
end

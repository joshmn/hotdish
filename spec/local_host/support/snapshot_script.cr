require "./harness"

module SpecSupport
  FIRST_SNAPSHOT  = "hd-20261201T120000Z"
  SECOND_SNAPSHOT = "hd-20261201T130000Z"

  class SnapshotScript
    getter runner : ScriptedRunner
    getter names : Array(String)
    getter defined = [] of String
    getter commits = [] of Array(String)
    property state : String = "running"
    property active : String
    property job_replies : Array(String) = [] of String
    property stale_overlay : String? = nil
    property pivot_error : String? = nil
    property pivot_failures : Int32 = -1
    property create_failures : Array(String) = [] of String
    property define_failure : String? = nil
    property qemu_img_create_failure : String? = nil
    property stored_chain : Array(String) = [] of String

    def initialize(@runner : ScriptedRunner, @names : Array(String) = [] of String)
      @active = SnapshotScript.base
    end

    def self.base : String
      Hotdish::Paths.disk("web01")
    end

    def self.overlay(snapshot : String) : String
      "#{base}.#{snapshot}"
    end

    def self.template(name : String) : String
      SpecSupport.fixture("local_host/#{name}").gsub("@DISK@", base)
    end

    def lay_out(sizes : Hash(String, Int32) = {} of String => Int32) : Nil
      Dir.mkdir_p(Hotdish::Paths.disks)
      File.write(SnapshotScript.base, "base")
      @names.each { |name| File.write(SnapshotScript.overlay(name), "x" * (sizes[name]? || 4096)) }
      @active = @names.empty? ? SnapshotScript.base : SnapshotScript.overlay(@names.last)
    end

    def virsh_calls(verb : String) : Array(ScriptedRunner::Call)
      runner.calls.select { |call| call.command == "virsh" && call.args[2]? == verb }
    end

    def install : Nil
      runner.handle do |command, args, input|
        next unless command == "virsh" && args[0]? == "-c"
        case args[2]?
        when "snapshot-list"
          ScriptedRunner.result(@names.join("\n") + "\n\n")
        when "snapshot-dumpxml"
          dumpxml_for(args[4])
        when "domstate"
          ScriptedRunner.result("#{@state}\n")
        when "domblklist"
          ScriptedRunner.result(SpecSupport.fixture("local_host/domblklist_web01.txt").gsub("@SOURCE@", @active))
        when "dumpxml"
          next ScriptedRunner.result(inactive_xml) if args.includes?("--inactive")
          ScriptedRunner.result(live_xml)
        when "define"
          failure = @define_failure
          next ScriptedRunner.result("", failure, 1) if failure
          xml = input.not_nil!
          @defined << xml
          @active = xml.match(/<source file=["']([^"']+)["']\/>/).not_nil![1]
          @stored_chain = [] of String unless xml.includes?("backingStore")
          ScriptedRunner.result("Domain 'web01' defined from /dev/stdin\n")
        when "destroy"
          @state = "shut off"
          ScriptedRunner.result("Domain 'web01' destroyed\n")
        when "start"
          @state = "running"
          ScriptedRunner.result("Domain 'web01' started\n")
        when "snapshot-delete"
          @names.delete(args[4])
          ScriptedRunner.result("Domain snapshot #{args[4]} deleted\n")
        when "snapshot-create-as"
          failure = @create_failures.shift?
          next ScriptedRunner.result("", failure, 1) if failure
          name = args[args.index("--name").not_nil! + 1]
          @names << name
          File.write(args.find(&.includes?("file=")).not_nil!.match(/file=([^,]+)/).not_nil![1], "")
          ScriptedRunner.result("Domain snapshot #{name} created\n")
        when "blockcommit"
          @commits << args
          ScriptedRunner.result("Block Commit started\n")
        when "blockjob"
          blockjob(args)
        end
      end
      runner.handle do |command, args, _|
        next unless command == "qemu-img"
        case args[0]?
        when "info"
          ScriptedRunner.result(SnapshotScript.template("qemu_img_info_qcow2.json"))
        when "create"
          failure = @qemu_img_create_failure
          next ScriptedRunner.result("", failure, 1) if failure
          File.write(args.last, "")
          ScriptedRunner.result("Formatting '#{args.last}', fmt=qcow2\n")
        end
      end
    end

    private def live_xml : String
      below = [stale_overlay].compact
      below << SnapshotScript.base unless @active == SnapshotScript.base
      with_chain(below, " index='3'")
    end

    private def inactive_xml : String
      with_chain(stored_chain, "")
    end

    private def with_chain(below : Array(String), extra : String) : String
      backing = below.reverse.reduce("<backingStore/>") do |inner, file|
        "<backingStore type='file'><format type='qcow2'/><source file='#{file}'/>#{inner}</backingStore>"
      end
      backing = "" if below.empty? && extra.empty?
      SpecSupport.fixture("local_host/dumpxml_web01_inactive.xml").sub("<source file='@SOURCE@'/>", "<source file='#{@active}'#{extra}/>#{backing}")
    end

    private def dumpxml_for(snapshot : String) : Hotdish::Shell::Result
      template = if snapshot == FIRST_SNAPSHOT && @state == "shut off" && @names.size == 1
                   "snapshot_dumpxml_shutoff.xml"
                 elsif snapshot == FIRST_SNAPSHOT
                   "snapshot_dumpxml_first.xml"
                 else
                   "snapshot_dumpxml_second.xml"
                 end
      ScriptedRunner.result(SnapshotScript.template(template))
    end

    private def blockjob(args : Array(String)) : Hotdish::Shell::Result
      if args.includes?("--info")
        reply = @job_replies.shift? || SpecSupport.fixture("local_host/blockjob_info_none.txt")
        ScriptedRunner.result(reply)
      elsif args.includes?("--pivot")
        error = @pivot_error
        if error && @pivot_failures != 0
          @pivot_failures -= 1
          return ScriptedRunner.result("", error, 1)
        end
        base = @commits.last[@commits.last.index("--base").not_nil! + 1]
        @active = base
        ScriptedRunner.result("")
      else
        ScriptedRunner.result("")
      end
    end
  end
end

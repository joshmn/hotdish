require "../spec_helper"

describe "hotdish-helper drive reports" do
  it "keeps a SMART failure and omits devices without a SMART result" do
    helper = File.read(File.expand_path("../../deploy/hotdish-helper", __DIR__))
    function = helper.match!(/^smart_report\(\) \{\n.*?^\}\n/m)[0]
    script = <<-'SH'
      need_tool() { return 0; }
      smartctl() {
        case "$1" in
          --scan) printf '/dev/a\n/dev/b\n/dev/c\n' ;;
          -H)
            case "$3" in
              /dev/a) echo '{"smart_status":{"passed":true}}' ;;
              /dev/b) echo '{"smart_status":{"passed":false}}'; return 8 ;;
              /dev/c) echo '{}' ;;
            esac ;;
        esac
      }
      SH
    file = File.join(SpecSupport.tmpdir, "smart.sh")
    File.write(file, "#{script}\n#{function}\nsmart_report\n")
    output = IO::Memory.new
    Process.run("bash", [file], output: output).success?.should be_true
    reports = Array(Hotdish::HostTypes::SmartReport).from_json(output.to_s)
    reports.map(&.device).should eq(["/dev/a", "/dev/b"])
    reports.map(&.healthy).should eq([true, false])
  end
end

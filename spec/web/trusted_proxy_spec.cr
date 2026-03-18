require "./support/http"

describe "Hotdish::Web.in_range?" do
  it "matches addresses inside a cidr and refuses the rest" do
    Hotdish::Web.in_range?("172.17.0.1", "172.16.0.0/12").should be_true
    Hotdish::Web.in_range?("::ffff:172.17.0.1", "172.16.0.0/12").should be_true
    Hotdish::Web.in_range?("192.168.1.5", "172.16.0.0/12").should be_false
    Hotdish::Web.in_range?("10.0.0.7", "10.0.0.7").should be_true
    Hotdish::Web.in_range?("10.0.0.8", "10.0.0.7").should be_false
    Hotdish::Web.in_range?("10.0.0.8", "10.0.0.0/99").should be_false
    Hotdish::Web.in_range?("fd00::1", "fd00::1").should be_true
  end
end
